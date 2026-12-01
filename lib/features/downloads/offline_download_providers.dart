import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/app_database.dart';
import '../../core/logging/app_logger.dart';
import '../library/infrastructure/media_library_repository.dart';
import '../player/domain/subtitle_files.dart';
import '../sources/application/source_providers.dart';
import '../sources/domain/media_sidecar_adapter.dart';
import '../sources/domain/media_source_adapter.dart';
import '../sources/domain/source_models.dart';
import 'offline_download_store.dart';
import 'offline_transfer_worker.dart';

const _androidDownloads = MethodChannel('reelva/offline_downloads');
const offlineSourceKinds = {'webdav', 'smb', 'openlist'};
bool get supportsOfflineDownloads => Platform.isWindows || Platform.isAndroid;

final offlineDownloadStoreProvider = Provider<OfflineDownloadStore>(
  (ref) => OfflineDownloadStore(ref.watch(mediaLibraryRepositoryProvider).db),
);

final offlineDownloadsProvider =
    StreamProvider.autoDispose<List<OfflineDownload>>(
      (ref) => ref.watch(offlineDownloadStoreProvider).watch(),
    );

final offlineDownloadControllerProvider = Provider<OfflineDownloadController>((
  ref,
) {
  final store = ref.watch(offlineDownloadStoreProvider);
  final library = ref.watch(mediaLibraryRepositoryProvider);
  final adapters = ref.watch(sourceAdaptersProvider);
  final controller = OfflineDownloadController(
    Platform.isWindows
        ? OfflineTransferWorker(
            store: store,
            library: library,
            adapters: adapters,
            http: ref.watch(remoteHttpClientProvider),
            onUpdate: (_, _, _) {},
          )
        : null,
    store: store,
    library: library,
    adapters: adapters,
  );
  ref.onDispose(controller.dispose);
  return controller;
});

class OfflineDownloadController {
  OfflineDownloadController(
    this._windowsWorker, {
    required this.store,
    required this.library,
    required this.adapters,
  }) {
    if (Platform.isAndroid) {
      _androidDownloads.setMethodCallHandler((call) async {
        if (call.method == 'changed') _refresh();
      });
    }
  }

  final OfflineDownloadStore store;
  final MediaLibraryRepository library;
  final Map<String, MediaSourceAdapter> adapters;
  final OfflineTransferWorker? _windowsWorker;
  int _scheduleRevision = 0;
  bool _checkedLocalFiles = false;
  bool _disposed = false;

  void _refresh() =>
      store.db.notifyUpdates({TableUpdate.onTable(store.db.offlineDownloads)});

  Future<void> restore() async {
    if (_disposed) return;
    if (Platform.isAndroid) _refresh();
    try {
      if (!_checkedLocalFiles) {
        _checkedLocalFiles = true;
        await store.verifyPublishedCopies();
      }
      if (await store.hasWork(includeInterrupted: true) && !_disposed) {
        if (Platform.isAndroid && !await _wake()) await store.deletePending();
        if (await store.hasWork(includeInterrupted: true)) await schedule();
      }
    } catch (error, stack) {
      AppLogger.instance.error(
        '恢复下载队列失败',
        error: error.runtimeType,
        stackTrace: stack,
      );
    }
  }

  Future<List<MediaEntry>> subtitles(int fileId) async {
    final video = await store.libraryEntry(fileId);
    if (video == null) throw const MediaSourceException('未找到指定视频记录');
    final source = await library.getSource(video.sourceId);
    final adapter = adapters[source.kind];
    if (adapter is! MediaSidecarAdapter) return [];
    final directory = await adapter.parentDirectory(
      source,
      video.externalEntryId,
    );
    if (directory == null) return [];
    final entries = await adapter
        .listEntries(source, directory)
        .where((item) => !item.isDirectory && isSubtitleFile(item.name))
        .toList();
    entries.sort((a, b) => a.name.compareTo(b.name));
    return entries;
  }

  Future<bool> enqueue(int fileId, List<MediaEntry> subtitles) async {
    final video = await store.libraryEntry(fileId);
    if (video == null) throw const MediaSourceException('未找到指定视频记录');
    final source = await library.getSource(video.sourceId);
    if (!source.enabled || !offlineSourceKinds.contains(source.kind)) {
      throw const MediaSourceException('该媒体源已停用或不支持离线下载');
    }
    await store.enqueue(fileId, video, subtitles);
    return schedule(requestNotifications: true);
  }

  Future<bool> schedule({bool requestNotifications = false}) async {
    if (_disposed) return false;
    final worker = _windowsWorker;
    if (worker != null) {
      final requested = ++_scheduleRevision;
      final started = !worker.running;
      final run = worker.run();
      if (started) {
        unawaited(
          run.then(
            (_) {
              if (!_disposed && requested != _scheduleRevision) {
                unawaited(schedule());
              }
            },
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.error(
                '运行下载队列失败',
                error: error.runtimeType,
                stackTrace: stack,
              );
            },
          ),
        );
      }
      return true;
    }
    return Platform.isAndroid &&
        (await _androidDownloads.invokeMethod<bool>('schedule', {
              'requestNotifications': requestNotifications,
            }) ??
            false);
  }

  Future<void> pause(int id) async {
    await store.pause(id);
    if (!await _wake()) await store.finishPause(id);
  }

  Future<bool> resume(int id) async {
    await store.resume(id);
    return schedule(requestNotifications: true);
  }

  Future<void> delete(int id) async {
    final needsWorker = await store.requestDeletion(id);
    if (!needsWorker || !await _wake()) await store.deleteFiles(id);
  }

  Future<bool> _wake() async {
    final worker = _windowsWorker;
    if (worker != null) {
      await worker.wake();
      return worker.running;
    }
    return Platform.isAndroid &&
        (await _androidDownloads.invokeMethod<bool>('wake') ?? false);
  }

  void dispose() {
    _disposed = true;
    if (Platform.isAndroid) _androidDownloads.setMethodCallHandler(null);
    unawaited(_windowsWorker?.stop());
  }
}
