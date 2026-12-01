import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_kit/generated/libmpv/bindings.dart';
import 'package:media_kit/media_kit.dart';

import '../../sources/infrastructure/remote_playback_bridge.dart';
import '../domain/playback_resource.dart';
import 'android_media_documents.dart';

/// 单独打开一个暂停、无声音的 libmpv 实例，用于实际定位取帧。
class TimelinePreviewDecoder {
  TimelinePreviewDecoder(this._resource);

  static const _documents = AndroidMediaDocuments();
  static const _frameTimeout = Duration(seconds: 6);

  final PlaybackResource _resource;
  PlaybackResource? _lease;
  int? _descriptor;
  NativePlayer? _player;
  Pointer<mpv_handle> _events = nullptr;
  Future<Uint8List?>? _work;
  Duration? _position;
  bool _closed = false;

  /// 调用方串行提交目标；先完成当次定位，再判断目标在 UI 中是否仍有效。
  Future<Uint8List?> frameAt(
    Duration position, {
    required bool Function() isCurrent,
  }) => _work = _decode(position, isCurrent);

  Future<Uint8List?> _decode(
    Duration position,
    bool Function() isCurrent,
  ) async {
    if (_closed) return null;
    try {
      final player = _player ?? await _open(position, isCurrent);
      if (_closed || player == null || !isCurrent()) return null;
      if (position != _position) {
        _clearEvents(player);
        await player.command(['seek', _seconds(position), 'absolute+exact']);
        _position = null;
        if (!await _waitForFrame(player, afterSeek: true)) {
          _closed = true;
          await _release();
          return null;
        }
        _position = position;
      }
      if (_closed || !isCurrent()) return null;
      // media_kit 的默认锁跨实例共享，预览由自己的队列串行。
      return await player.screenshot(synchronized: false);
    } catch (_) {
      // 探测、文档访问和解码失败时保留时间提示。
      _closed = true;
      await _release();
      return null;
    }
  }

  Future<NativePlayer?> _open(
    Duration position,
    bool Function() isCurrent,
  ) async {
    if (_resource.supportsRanges == false) {
      _closed = true;
      return null;
    }
    final prepare = _resource.prepare;
    if (prepare != null) {
      _lease ??= await prepare();
    } else if (_resource.uri.isScheme('http') ||
        _resource.uri.isScheme('https')) {
      // 临时直链同样走独立的范围探测及逐请求分段校验。
      _lease ??= await RemotePlaybackBridge().open(
        displayName: _resource.fileName,
        resolve: ({required bool refresh, cancelToken}) async =>
            RemotePlaybackTarget(
              uri: _resource.uri,
              headers: _resource.httpHeaders,
            ),
      );
    }
    if (_closed || !isCurrent()) return null;
    final media = _lease ?? _resource;
    final uri = media.uri;
    final String target;
    if (uri.isScheme('file')) {
      final file = File.fromUri(uri);
      if (!await file.exists()) return null;
      target = file.path;
    } else if (uri.isScheme('content') && Platform.isAndroid) {
      _descriptor ??= await _documents.channel.invokeMethod<int>(
        'openPreviewRead',
        {'uri': uri.toString()},
      );
      if (_descriptor == null) {
        _closed = true;
        return null;
      }
      target = 'fd://$_descriptor';
    } else if ((uri.isScheme('http') || uri.isScheme('https')) &&
        media.supportsRanges == true &&
        _lease != null) {
      target = uri.toString();
    } else {
      _closed = true;
      await _releaseLease();
      return null;
    }
    if (_closed || !isCurrent()) return null;
    final player = NativePlayer(
      configuration: const PlayerConfiguration(vo: 'null', bufferSize: 4 << 20),
    );
    _player = player;
    const options = {
      'vid': 'auto',
      'aid': 'no',
      'sid': 'no',
      'hwdec': 'no',
      'vd-lavc-threads': '2',
      'autoload-files': 'no',
      'access-references': 'no',
      'ytdl': 'no',
      'network-timeout': '4',
      'cache': 'no',
      'cache-on-disk': 'no',
      'demuxer-readahead-secs': '0',
      'screenshot-sw': 'yes',
      'vf': 'lavfi=[scale=192:108:force_original_aspect_ratio=decrease:flags=fast_bilinear]',
    };
    await player.handle;
    for (final entry in options.entries) {
      await player.setProperty(entry.key, entry.value);
    }
    _events = player.mpv.mpv_create_weak_client(player.ctx, nullptr);
    if (_events == nullptr) throw StateError('无法订阅预览解码事件');
    if (_closed) return null;
    await player.setProperty('start', _seconds(position));
    await player.command(['loadfile', target, 'replace']);
    if (!await _waitForFrame(player, afterSeek: false) ||
        await player.getProperty('seekable') != 'yes') {
      _closed = true;
      // 此处不能等待 frameAt 自身完成。
      await _release();
      return null;
    }
    _position = position;
    return player;
  }

  Future<bool> _waitForFrame(
    NativePlayer player, {
    required bool afterSeek,
  }) async {
    final watch = Stopwatch()..start();
    var sawSeek = !afterSeek;
    while (!_closed && watch.elapsed < _frameTimeout) {
      final event = player.mpv.mpv_wait_event(_events, 0).ref.event_id;
      switch (event) {
        case mpv_event_id.MPV_EVENT_SEEK:
          sawSeek = true;
        case mpv_event_id.MPV_EVENT_PLAYBACK_RESTART:
          if (sawSeek) return true;
        case mpv_event_id.MPV_EVENT_END_FILE:
        case mpv_event_id.MPV_EVENT_SHUTDOWN:
          return false;
        case mpv_event_id.MPV_EVENT_NONE:
          await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    return false;
  }

  void _clearEvents(NativePlayer player) {
    while (player.mpv.mpv_wait_event(_events, 0).ref.event_id !=
        mpv_event_id.MPV_EVENT_NONE) {}
  }

  static String _seconds(Duration duration) =>
      (duration.inMilliseconds / 1000).toStringAsFixed(3);

  Future<void> close() async {
    _closed = true;
    // 先断开本实例持有的 HTTP 流，取消阻塞的打开或定位。
    final disconnect = _releaseLease();
    await _work;
    await _release();
    await disconnect;
  }

  Future<void> _release() async {
    final player = _player;
    _player = null;
    if (_events != nullptr && player != null) {
      player.mpv.mpv_destroy(_events);
      _events = nullptr;
    }
    try {
      await player?.dispose(synchronized: false);
    } catch (_) {
      // 原生播放器已经停止，仍要释放独立描述符和网络租约。
    }
    final descriptor = _descriptor;
    _descriptor = null;
    try {
      if (descriptor != null) await _documents.close(descriptor);
    } catch (_) {
      // Activity 在销毁时也会回收自己打开的描述符。
    }
    await _releaseLease();
  }

  Future<void> _releaseLease() async {
    final lease = _lease;
    _lease = null;
    try {
      await lease?.release?.call();
    } catch (_) {
      // 释放仅影响预览；正片继续持有自己的资源。
    }
  }
}
