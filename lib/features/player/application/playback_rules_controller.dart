import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/logging/app_logger.dart';
import '../domain/playback_chapter.dart';
import '../domain/playback_resource.dart';
import '../domain/playback_rules.dart';
import '../domain/playback_snapshot.dart';
import '../domain/playback_track_rule.dart';
import '../infrastructure/playback_rules_store.dart';

/// 按当前资源及播放代次应用规则，退出会话时解除订阅。
class PlaybackRulesController extends ChangeNotifier {
  PlaybackRulesController({
    required this._store,
    required this.snapshot,
    required this._readSelectedTrack,
    required this._resetTrack,
    required this._seekPastRange,
  }) {
    _store.addListener(_storeChanged);
  }

  final PlaybackRulesStore _store;
  final PlaybackSnapshot Function() snapshot;
  final Future<PlaybackTrack?> Function(bool audio) _readSelectedTrack;
  final Future<void> Function(bool audio, Future<void> persisted) _resetTrack;
  final Future<void> Function(
    PlaybackSkipRange range, {
    required bool finish,
    required bool automatic,
  })
  _seekPastRange;
  PlaybackResource? _resource;
  PlaybackRuleIdentity? _identity;
  int _epoch = 0;
  int? _nativeBytes;
  String? _versionKey;
  bool _disposed = false;
  bool _editing = false;
  bool _abLoopActive = false;
  bool _identityReady = false;
  bool _chaptersReady = false;
  List<PlaybackChapter> _chapters = const [];
  Duration _duration = Duration.zero;
  Duration _lastPosition = Duration.zero;
  final _ranges = <PlaybackSkipKind, PlaybackSkipRange>{};
  final _auto = <PlaybackSkipKind>{};
  final _consumed = <PlaybackSkipKind>{};

  bool supportsSeasonFor(PlaybackResource? resource) =>
      !_disposed && _identity != null && identical(_resource, resource);

  bool supportsVersionFor(PlaybackResource resource) =>
      supportsSeasonFor(resource) && _chaptersReady && _versionKey != null;

  void open(PlaybackResource? resource) {
    final epoch = ++_epoch;
    _resource = resource;
    _identity = null;
    _nativeBytes = null;
    _versionKey = null;
    _editing = false;
    _abLoopActive = false;
    _identityReady = resource?.libraryFileId == null;
    _chaptersReady = false;
    _chapters = const [];
    _duration = Duration.zero;
    _lastPosition = Duration.zero;
    _ranges.clear();
    _auto.clear();
    _consumed.clear();
    notifyListeners();
    final fileId = resource?.libraryFileId;
    if (fileId != null) unawaited(_loadIdentity(fileId, epoch));
  }

  Future<void> _loadIdentity(int fileId, int epoch) async {
    try {
      final identity = await _store.loadIdentity(fileId);
      if (identity == null) return;
      await _store.load();
      if (_disposed || _epoch != epoch) return;
      _identity = identity;
    } catch (error, stack) {
      AppLogger.instance.error('读取本季播放规则失败', error: error, stackTrace: stack);
    } finally {
      if (!_disposed && _epoch == epoch) {
        _identityReady = true;
        _storeChanged();
      }
    }
  }

  void setMediaMetadataReady(int? bytes) {
    final positiveBytes = bytes != null && bytes > 0 ? bytes : _nativeBytes;
    if (_chaptersReady && positiveBytes == _nativeBytes) return;
    _chaptersReady = true;
    _nativeBytes = positiveBytes;
    _storeChanged();
  }

  void _storeChanged() {
    final current = snapshot();
    _refreshRanges(current);
    notifyListeners();
    observeSnapshot(current);
  }

  String _trackKey(bool audio) =>
      '${_identity!.seasonKey}:${audio ? 'audio' : 'subtitle'}';

  PlaybackTrackRule? trackRule(bool audio) {
    if (_identity == null) return null;
    final value = _store.value(_trackKey(audio));
    return value == null
        ? null
        : PlaybackTrackRule.fromJson(value, audio: audio);
  }

  Future<void> rememberTrack(
    PlaybackResource resource, {
    required bool audio,
  }) async {
    if (!supportsSeasonFor(resource)) return;
    final epoch = _epoch;
    final track = await _readSelectedTrack(audio);
    if (_disposed || epoch != _epoch) return;
    final rule = track == null
        ? null
        : PlaybackTrackRule.fromTrack(
            track,
            audio: audio,
            fileName: resource.fileName,
          );
    if (rule == null) {
      throw const PlaybackResourceException('当前轨道缺少可用于本季匹配的语言或标题');
    }
    await _store.write(_trackKey(audio), rule.toJson());
  }

  Future<void> restoreTrack(
    PlaybackResource resource, {
    required bool audio,
  }) async {
    if (!supportsSeasonFor(resource)) return;
    await _resetTrack(audio, _store.write(_trackKey(audio), null));
  }

  PlaybackSkipRange? savedRange(
    PlaybackSkipKind kind, {
    required bool forVersion,
  }) {
    final scope = forVersion ? _versionKey : _identity?.seasonKey;
    if (scope == null) return null;
    final value = _store.value('$scope:${kind.name}:range');
    return value == null ? null : PlaybackSkipRange.fromJson(value);
  }

  Future<void> saveRange(
    PlaybackResource resource,
    PlaybackSkipKind kind,
    PlaybackSkipRange? range, {
    required bool forVersion,
  }) async {
    if (!supportsSeasonFor(resource)) return;
    final scope = forVersion ? _versionKey : _identity!.seasonKey;
    if (scope == null) return;
    if (range != null &&
        (range.start < Duration.zero ||
            range.end.inMilliseconds <= range.start.inMilliseconds ||
            range.end > snapshot().duration)) {
      throw const PlaybackResourceException('结束位置须晚于起点且位于视频时长内');
    }
    await _store.write('$scope:${kind.name}:range', range?.toJson());
  }

  bool isAutomatic(PlaybackSkipKind kind) => _auto.contains(kind);

  bool canSeekPast(PlaybackSkipRange range, {required bool automatic}) =>
      !_editing &&
      !_abLoopActive &&
      _ranges.entries.any(
        (entry) =>
            entry.value == range && (!automatic || _auto.contains(entry.key)),
      );

  void setAbLoopActive(bool active) {
    if (_abLoopActive == active) return;
    _abLoopActive = active;
    notifyListeners();
  }

  Future<void> setAutomatic(
    PlaybackResource resource,
    PlaybackSkipKind kind,
    bool enabled,
  ) async {
    if (!supportsSeasonFor(resource)) return;
    final key = '${_identity!.seasonKey}:${kind.name}:auto';
    await _store.write(key, enabled ? {'enabled': true} : null);
  }

  void setEditing(PlaybackResource resource, bool editing) {
    if (!supportsSeasonFor(resource)) return;
    _editing = editing;
    notifyListeners();
  }

  void _refreshRanges(PlaybackSnapshot current) {
    _duration = current.duration;
    _chapters = current.chapters;
    _versionKey = _duration > Duration.zero
        ? _identity?.versionKey(_duration, _nativeBytes)
        : null;
    _ranges.clear();
    _auto.clear();
    for (final kind in PlaybackSkipKind.values) {
      if (_store.value(
            '${_identity?.seasonKey}:${kind.name}:auto',
          )?['enabled'] ==
          true) {
        _auto.add(kind);
      }
      // 已失效的区间不能阻断下一级规则，例如同一季的某集时长更短。
      final range =
          _withinMedia(kind, savedRange(kind, forVersion: true)) ??
          _withinMedia(kind, chapterSkipRange(_chapters, kind)) ??
          _withinMedia(kind, savedRange(kind, forVersion: false));
      if (range != null) _ranges[kind] = range;
    }
  }

  PlaybackSkipRange? _withinMedia(
    PlaybackSkipKind kind,
    PlaybackSkipRange? range,
  ) {
    if (range == null || range.start >= _duration) return null;
    var end = range.end < _duration ? range.end : _duration;
    if (kind == PlaybackSkipKind.credits) {
      for (final chapter in _chapters) {
        // 紧随片尾的彩蛋即使被手动区间覆盖也必须保留。
        if (chapter.end > range.start &&
            chapter.start < end &&
            isPostCreditsChapter(chapter)) {
          end = chapter.start;
          break;
        }
      }
    }
    return end > range.start ? PlaybackSkipRange(range.start, end) : null;
  }

  PlaybackSkipKind? promptFor(
    PlaybackResource? resource,
    PlaybackSnapshot current,
  ) {
    if (_disposed ||
        _editing ||
        _abLoopActive ||
        !_identityReady ||
        !_chaptersReady ||
        resource == null ||
        !identical(_resource, resource) ||
        !(current.isPlaying || current.status == PlaybackStatus.paused)) {
      return null;
    }
    return PlaybackSkipKind.values
        .where(
          (kind) =>
              !_consumed.contains(kind) &&
              !_auto.contains(kind) &&
              _ranges[kind]?.contains(current.position) == true,
        )
        .firstOrNull;
  }

  void noteSeek(Duration target) {
    final from = snapshot().position;
    for (final entry in _ranges.entries) {
      final range = entry.value;
      if ((target < from && range.contains(target)) ||
          (range.contains(from) && !range.contains(target))) {
        _consumed.add(entry.key);
      }
    }
  }

  void observeSnapshot(PlaybackSnapshot current) {
    if (_duration != current.duration ||
        !identical(_chapters, current.chapters)) {
      _refreshRanges(current);
      notifyListeners();
    }
    final back =
        _lastPosition - current.position > const Duration(milliseconds: 750);
    _lastPosition = current.position;
    if (_editing ||
        _abLoopActive ||
        !_identityReady ||
        !_chaptersReady ||
        current.status != PlaybackStatus.playing) {
      return;
    }
    for (final kind in PlaybackSkipKind.values) {
      final range = _ranges[kind];
      if (range == null || !range.contains(current.position)) continue;
      if (back) {
        _consumed.add(kind);
      } else if (_auto.contains(kind) && !_consumed.contains(kind)) {
        unawaited(
          _skip(kind, range, automatic: true).catchError((
            Object error,
            StackTrace stack,
          ) {
            AppLogger.instance.error(
              '自动跳过${kind.label}失败',
              error: error,
              stackTrace: stack,
            );
          }),
        );
        break;
      }
    }
  }

  Future<void> skip(PlaybackResource resource, PlaybackSkipKind kind) async {
    if (promptFor(resource, snapshot()) != kind) return;
    await _skip(kind, _ranges[kind]!, automatic: false);
  }

  Future<void> _skip(
    PlaybackSkipKind kind,
    PlaybackSkipRange range, {
    required bool automatic,
  }) async {
    _consumed.add(kind);
    notifyListeners();
    final epoch = _epoch;
    try {
      await _seekPastRange(
        range,
        finish: kind == PlaybackSkipKind.credits && range.end == _duration,
        automatic: automatic,
      );
    } catch (_) {
      if (!automatic && !_disposed && epoch == _epoch) {
        _consumed.remove(kind);
        notifyListeners();
      }
      rethrow;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _store.removeListener(_storeChanged);
    super.dispose();
  }
}
