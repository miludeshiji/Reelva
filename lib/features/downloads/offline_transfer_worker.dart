import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dart_smb2/dart_smb2.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../core/database/app_database.dart';
import '../../core/database/tables.dart';
import '../../core/logging/app_logger.dart';
import '../library/infrastructure/media_library_repository.dart';
import '../player/domain/strm_file.dart';
import '../sources/domain/media_source_adapter.dart';
import '../sources/domain/source_models.dart';
import '../sources/infrastructure/openlist_source_adapter.dart';
import '../sources/infrastructure/remote_http_client.dart';
import '../sources/infrastructure/remote_playback_bridge.dart';
import '../sources/infrastructure/smb_source_adapter.dart';
import '../sources/infrastructure/webdav_source_adapter.dart';
import 'offline_download_store.dart';

typedef OfflineTransferUpdate = void Function(
  OfflineDownload? item,
  int bytes,
  int? total,
);

class OfflineTransferWorker {
  OfflineTransferWorker({
    required this.store,
    required this.library,
    required this.adapters,
    required this.http,
    required this.onUpdate,
  });

  final OfflineDownloadStore store;
  final MediaLibraryRepository library;
  final Map<String, MediaSourceAdapter> adapters;
  final RemoteHttpClient http;
  final OfflineTransferUpdate onUpdate;

  Future<void>? _run;
  OfflineDownload? _active;
  CancelToken? _cancel;
  bool _stopping = false;

  bool get running => _run != null;

  Future<void> run() => _run ??= _drain().whenComplete(() => _run = null);

  Future<void> wake() async {
    final item = _active;
    final token = _cancel;
    if (item != null &&
        (await store.get(item.id))?.state != OfflineDownloadState.running) {
      token?.cancel();
    }
  }

  Future<void> stop() async {
    _stopping = true;
    _cancel?.cancel();
    await _run;
  }

  Future<void> _drain() async {
    if (!await store.hasWork(includeInterrupted: true)) return;
    final directory = await (await store.directory).create(recursive: true);
    final lock = await File(p.join(directory.path, 'worker.lock'))
        .open(mode: FileMode.append);
    try {
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        // Windows 的另一个应用进程已在消费此设备的队列。
        return;
      }
      await store.recoverInterrupted();
      while (!_stopping) {
        await store.deletePending();
        final item = await store.claimNext();
        if (item == null) {
          if (await store.hasWork()) continue;
          break;
        }
        final token = CancelToken();
        _active = item;
        _cancel = token;
        if (_stopping) token.cancel();
        onUpdate(item, item.downloadedBytes, item.totalBytes);
        try {
          await wake();
          _ensureRunning(token);
          await _transfer(item, token);
        } catch (error, stack) {
          if (!token.isCancelled && error is! _TransferInterrupted) {
            final message = switch (error) {
              MediaSourceException() => error.message,
              FileSystemException(:final osError)
                  when _diskFull(osError?.errorCode) =>
                '本机空间不足，清理空间后可重试',
              FileSystemException() => '无法写入本机文件，请检查存储后重试',
              _ => '传输中断，请检查网络连接后重试',
            };
            AppLogger.instance.warning(
              '离线下载失败：${error.runtimeType}',
              module: '离线下载',
            );
            if (error is! MediaSourceException &&
                error is! FileSystemException) {
              AppLogger.instance.error(
                '离线传输异常',
                error: error.runtimeType,
                stackTrace: stack,
              );
            }
            await store.fail(item.id, message);
          }
        } finally {
          token.cancel();
          await store.finishPause(item.id);
          _active = null;
          _cancel = null;
          onUpdate(null, 0, null);
        }
      }
    } finally {
      await lock.close();
    }
  }

  Future<void> _transfer(OfflineDownload job, CancelToken token) async {
    var item = job;
    final parent = job.parentId == null ? job : await store.get(job.parentId!);
    if (parent != null && isStrmFile(parent.name)) {
      throw const MediaSourceException('STRM 文件仅支持在线播放');
    }
    final partial = await store.file(item, partial: true);
    final finalFile = await store.file(item);
    _ensureRunning(token);
    final alreadyPublished = await finalFile.exists();
    if (alreadyPublished) {
      // 名称切换之后、写入已完成状态之前进程可能被系统中断。
      if (item.totalBytes == item.downloadedBytes &&
          item.downloadedBytes > 0 &&
          await finalFile.length() == item.downloadedBytes) {
        await store.complete(item.id);
        return;
      }
      await finalFile.delete();
    }
    final entry = await store.libraryEntry(item.fileId);
    if (parent == null ||
        entry == null ||
        parent.sourceId != entry.sourceId ||
        parent.locator != entry.externalEntryId ||
        entry.isDirectory) {
      throw const MediaSourceException('媒体库文件位置已变化，请从详情下载当前版本');
    }
    if (item.parentId == null && !store.isCurrentVersion(item, entry)) {
      final latest = await store.restartForVersion(item, entry);
      if (latest == null) {
        throw const MediaSourceException('媒体库中已有该版本的下载任务');
      }
      item = latest;
      if (await partial.exists()) await partial.delete();
    }
    final source = await library.getSource(item.sourceId);
    if (!source.enabled) throw const MediaSourceException('该媒体源已停用');
    final output = _TransferFile(store, item, partial, token, onUpdate);
    final offset = await partial.exists()
        ? min(await partial.length(), item.downloadedBytes)
        : 0;

    final adapter = adapters[source.kind];
    final int bytes;
    switch (adapter) {
      case SmbSourceAdapter():
        bytes = await _smb(adapter, source, item, output, offset);
      case WebDavSourceAdapter():
        bytes = await _http(
          source,
          item,
          output,
          offset,
          adapter.resolveHttpTarget,
        );
      case OpenListSourceAdapter():
        bytes = await _http(
          source,
          item,
          output,
          offset,
          adapter.resolveHttpTarget,
        );
      default:
        throw const MediaSourceException('这个媒体源不支持离线下载');
    }
    _ensureRunning(token);
    if (bytes <= 0 || await partial.length() != bytes) {
      throw const MediaSourceException('下载未得到完整的文件，请重试');
    }
    if (!await store.progress(
      item.id,
      bytes: bytes,
      total: bytes,
      identity: output.identity,
    )) {
      throw const _TransferInterrupted();
    }
    _ensureRunning(token);
    await partial.rename(finalFile.path);
    await store.complete(item.id);
  }

  Future<int> _http(
    MediaSourceConfig source,
    OfflineDownload item,
    _TransferFile output,
    int savedOffset,
    Future<RemotePlaybackTarget> Function(
      MediaSourceConfig,
      String, {
      CancelToken? cancelToken,
    })
    resolve,
  ) async {
    var offset =
        item.contentIdentity == null ||
            item.totalBytes == null ||
            savedOffset > item.totalBytes!
        ? 0
        : min(savedOffset, max(0, item.totalBytes! - 1));
    var identity = item.contentIdentity;
    int? total = item.totalBytes;
    var target = await resolve(source, item.locator, cancelToken: output.token);
    var restarts = 0;
    while (true) {
      _ensureRunning(output.token);
      final response = await _request(
        source,
        target,
        output.token,
        offset,
        () async {
          return target = await resolve(
            source,
            item.locator,
            cancelToken: output.token,
          );
        },
      );
      final body = response.data as ResponseBody;
      final length = int.tryParse(
        response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
      );
      final tag = response.headers.value(HttpHeaders.etagHeader)?.trim();
      final uri = response.realUri;
      final receivedIdentity = tag != null && RegExp(r'^"[^"]*"$').hasMatch(tag)
          ? _identity([uri.scheme, uri.host, uri.port, uri.path, tag])
          : null;

      if (response.statusCode == HttpStatus.ok) {
        if (offset > 0) {
          // 全量响应回落后重新发起不带 Range 的请求。
          await body.stream.listen(null).cancel();
          offset = 0;
          restarts++;
          continue;
        }
        if (response.headers.value(HttpHeaders.contentRangeHeader) != null) {
          await body.stream.listen(null).cancel();
          throw const MediaSourceException('服务器返回的下载范围不完整，请重试');
        }
        final framing = response.headers
            .value(HttpHeaders.transferEncodingHeader)
            ?.toLowerCase()
            .split(',')
            .map((part) => part.trim());
        final chunked = framing?.contains('chunked') ?? false;
        final expected = length ?? (chunked ? null : item.catalogSize);
        if (expected == null && !chunked) {
          await body.stream.listen(null).cancel();
          throw const MediaSourceException('无法确认下载响应的文件长度');
        }
        return output.write(
          body.stream,
          from: 0,
          total: expected,
          end: expected,
          identity: receivedIdentity,
        );
      }

      final range = response.statusCode == HttpStatus.partialContent
          ? _parseRange(response.headers.value(HttpHeaders.contentRangeHeader))
          : null;
      if (range == null ||
          range.start != offset ||
          (length != null && length != range.end - range.start) ||
          (offset > 0 &&
              (receivedIdentity == null ||
                  receivedIdentity != identity ||
                  range.total != total))) {
        await body.stream.listen(null).cancel();
        if (offset > 0 && restarts++ == 0) {
          offset = 0;
          continue;
        }
        throw const MediaSourceException('服务器返回的下载范围不完整，请重试');
      }
      total = range.total;
      identity = receivedIdentity;
      offset = await output.write(
        body.stream,
        from: offset,
        total: total,
        end: range.end,
        identity: identity,
      );
      if (offset == total) return offset;
      if (identity == null) {
        throw const MediaSourceException('服务器未提供可确认的文件版本，无法继续读取分段');
      }
    }
  }

  Future<Response<dynamic>> _request(
    MediaSourceConfig source,
    RemotePlaybackTarget target,
    CancelToken token,
    int offset,
    Future<RemotePlaybackTarget> Function() refresh,
  ) async {
    final cloud = source.kind == 'openlist';
    for (var attempt = 0; ; attempt++) {
      try {
        final response = await http.request(
          target.uri,
          headers: {
            for (final entry in target.headers.entries)
              if (!const {
                'range',
                'if-range',
                'accept-encoding',
              }.contains(entry.key.toLowerCase()))
                entry.key: entry.value,
            HttpHeaders.acceptEncodingHeader: 'identity',
            if (offset > 0) HttpHeaders.rangeHeader: 'bytes=$offset-',
          },
          cancelToken: token,
          responseType: ResponseType.stream,
          allowedStatusCodes: {
            HttpStatus.requestedRangeNotSatisfiable,
            HttpStatus.gone,
          },
        );
        final type =
            response.headers
                .value(HttpHeaders.contentTypeHeader)
                ?.toLowerCase() ??
            '';
        final encoding = response.headers
            .value(HttpHeaders.contentEncodingHeader)
            ?.trim()
            .toLowerCase();
        final isFileResponse =
            response.statusCode == HttpStatus.ok ||
            response.statusCode == HttpStatus.partialContent;
        final invalidMedia =
            isFileResponse &&
            (type.startsWith('text/html') ||
                type.startsWith('application/json'));
        final compressed =
            isFileResponse && encoding != null && encoding != 'identity';
        if (response.statusCode == HttpStatus.gone ||
            invalidMedia ||
            compressed) {
          await (response.data as ResponseBody).stream.listen(null).cancel();
          if (response.statusCode == HttpStatus.gone || invalidMedia) {
            throw const MediaSourceException(
              '下载链接失效或媒体访问权限不足',
              code: 'expired_link',
            );
          }
          throw const MediaSourceException('服务器返回压缩的媒体数据，无法验证下载字节');
        }
        return response;
      } on MediaSourceException catch (e) {
        if (!cloud ||
            attempt != 0 ||
            token.isCancelled ||
            !const {
              'unauthorized',
              'forbidden',
              'file_missing',
              'expired_link',
            }.contains(e.code)) {
          rethrow;
        }
        target = await refresh();
      }
    }
  }

  Future<int> _smb(
    SmbSourceAdapter adapter,
    MediaSourceConfig source,
    OfflineDownload item,
    _TransferFile output,
    int savedOffset,
  ) async {
    final smbToken = Smb2CancelToken();
    unawaited(output.token.whenCancel.then((_) => smbToken.cancel('下载已停止')));
    for (var attempt = 0; ; attempt++) {
      _ensureRunning(output.token);
      final opened = await adapter.openDownloadReader(
        source,
        item.locator,
        cancelToken: smbToken,
      );
      final reader = opened.reader;
      final version = _smbVersion(opened.stat);
      final identity =
          opened.stat.modified.millisecondsSinceEpoch > 0 &&
              opened.stat.changed.millisecondsSinceEpoch > 0
          ? version
          : null;
      Future<void>? closing;
      Future<void> close() => closing ??= reader.close();
      var closed = false;
      unawaited(
        output.token.whenCancel.then((_) {
          if (!closed) return close();
        }),
      );
      try {
        final size = opened.stat.size;
        var start = 0;
        if (attempt == 0 &&
            savedOffset > 0 &&
            savedOffset <= size &&
            identity != null &&
            identity == item.contentIdentity &&
            size == item.totalBytes) {
          final overlap = min(savedOffset, 64 * 1024);
          final remote = <int>[];
          await for (final bytes in reader.read(
            savedOffset - overlap,
            savedOffset,
          )) {
            remote.addAll(bytes);
          }
          final partial = await output.partial.open();
          try {
            await partial.setPosition(savedOffset - overlap);
            final local = await partial.read(overlap);
            if (remote.length == overlap &&
                sha256.convert(local) == sha256.convert(remote)) {
              start = savedOffset;
            }
          } finally {
            await partial.close();
          }
        }
        final bytes = await output.write(
          reader.read(start, size),
          from: start,
          total: size,
          end: size,
          identity: identity,
        );
        _ensureRunning(output.token);
        if (_smbVersion(await opened.restat()) != version) {
          await output.partial.delete();
          await store.progress(item.id, bytes: 0, total: null, identity: null);
          throw const MediaSourceException(
            'SMB 文件在读取期间已变化',
            code: 'source_changed',
          );
        }
        return bytes;
      } on MediaSourceException catch (e) {
        if (attempt != 0 || e.code != 'source_changed') rethrow;
      } finally {
        await close();
        closed = true;
      }
    }
  }
}

class _TransferFile {
  _TransferFile(this.store, this.item, this.partial, this.token, this.onUpdate);

  final OfflineDownloadStore store;
  final OfflineDownload item;
  final File partial;
  final CancelToken token;
  final OfflineTransferUpdate onUpdate;
  String? identity;

  Future<int> write(
    Stream<List<int>> stream, {
    required int from,
    required int? total,
    required int? end,
    required String? identity,
  }) async {
    final input = StreamIterator(stream);
    RandomAccessFile? file;
    var offset = from;
    var checkpointed = from;
    final watch = Stopwatch()..start();
    this.identity = identity;
    try {
      _ensureRunning(token);
      file = await partial.open(
        mode: from == 0 ? FileMode.write : FileMode.append,
      );
      if (from > 0) {
        await file.truncate(from);
        await file.setPosition(from);
      }
      await file.flush();
      if (!await store.progress(
        item.id,
        bytes: from,
        total: total,
        identity: identity,
      )) {
        throw const _TransferInterrupted();
      }
      onUpdate(item, from, total);
      while (await input.moveNext()) {
        _ensureRunning(token);
        final chunk = input.current;
        if (end != null && offset + chunk.length > end) {
          throw const MediaSourceException('下载响应超过已确认的字节范围');
        }
        await file.writeFrom(chunk);
        offset += chunk.length;
        if (watch.elapsedMilliseconds >= 1500) {
          watch.reset();
          await file.flush();
          if (!await store.progress(
            item.id,
            bytes: offset,
            total: total,
            identity: identity,
          )) {
            throw const _TransferInterrupted();
          }
          checkpointed = offset;
          onUpdate(item, offset, total);
        }
      }
      _ensureRunning(token);
      if (end != null && offset != end) {
        throw const MediaSourceException('下载提前中断，请重试');
      }
      return offset;
    } finally {
      try {
        if (file != null && offset != checkpointed) {
          await file.flush();
          await store.progress(
            item.id,
            bytes: offset,
            total: total,
            identity: identity,
            duringPause: true,
          );
        }
      } finally {
        try {
          await file?.close();
        } finally {
          await input.cancel();
        }
      }
    }
  }
}

class _TransferInterrupted implements Exception {
  const _TransferInterrupted();
}

void _ensureRunning(CancelToken token) {
  if (token.isCancelled) throw const _TransferInterrupted();
}

({int start, int end, int total})? _parseRange(String? value) {
  final match = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+)$',
    caseSensitive: false,
  ).firstMatch(value?.trim() ?? '');
  if (match == null) return null;
  final start = int.tryParse(match[1]!);
  final endInclusive = int.tryParse(match[2]!);
  final total = int.tryParse(match[3]!);
  if (start == null ||
      endInclusive == null ||
      total == null ||
      start > endInclusive ||
      endInclusive >= total) {
    return null;
  }
  return (start: start, end: endInclusive + 1, total: total);
}

String _smbVersion(Smb2Stat stat) => _identity([
  stat.size,
  stat.created.microsecondsSinceEpoch,
  stat.modified.microsecondsSinceEpoch,
  stat.changed.microsecondsSinceEpoch,
]);

String _identity(List<Object> parts) =>
    sha256.convert(utf8.encode(jsonEncode(parts))).toString();

bool _diskFull(int? code) =>
    Platform.isWindows ? code == 112 || code == 39 : code == 28;
