import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/app_database.dart';
import '../../core/logging/app_logger.dart';
import '../sources/application/source_providers.dart';
import '../sources/infrastructure/openlist_service.dart';
import 'offline_download_providers.dart';
import 'offline_transfer_worker.dart';

const _workerChannel = MethodChannel('reelva/offline_worker');

Future<void> runAndroidDownloads() async {
  WidgetsFlutterBinding.ensureInitialized();
  final database = AppDatabase();
  final container = ProviderContainer(
    overrides: [
      appDatabaseProvider.overrideWithValue(database),
      openListServiceProvider.overrideWith(
        (ref) => OpenListService(
          rpc: ref.watch(openListRpcProvider),
          credentials: ref.watch(remoteCredentialsStoreProvider),
        ),
      ),
    ],
  );
  final worker = OfflineTransferWorker(
    store: container.read(offlineDownloadStoreProvider),
    library: container.read(mediaLibraryRepositoryProvider),
    adapters: container.read(sourceAdaptersProvider),
    http: container.read(remoteHttpClientProvider),
    onUpdate: (item, bytes, total) {
      unawaited(
        _workerChannel.invokeMethod<void>('progress', {
          'name': item?.name,
          'bytes': bytes,
          'total': total,
        }),
      );
    },
  );
  var stopping = false;
  var revision = 0;
  _workerChannel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'wake':
        revision = call.arguments as int;
        await worker.wake();
      case 'stop':
        stopping = true;
        await worker.stop();
    }
  });
  try {
    revision = await _workerChannel.invokeMethod<int>('ready') ?? 0;
    while (!stopping) {
      final startedAt = revision;
      await worker.run();
      final current = await _workerChannel.invokeMethod<int>(
        'drained',
        startedAt,
      );
      if (current == startedAt || current == null) break;
      if (current > revision) revision = current;
    }
  } catch (error, stack) {
    AppLogger.instance.error(
      '运行 Android 下载队列失败',
      error: error.runtimeType,
      stackTrace: stack,
    );
  } finally {
    try {
      await container.read(openListServiceProvider).close(closeCore: false);
      container.dispose();
      await database.close();
    } finally {
      _workerChannel.setMethodCallHandler(null);
      await _workerChannel.invokeMethod<void>('finished');
    }
  }
}
