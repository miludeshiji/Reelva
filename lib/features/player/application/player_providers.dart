import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/logging/app_logger.dart';
import '../../progress/application/progress_providers.dart';
import '../../sync/application/sync_providers.dart';
import '../infrastructure/media_file_picker.dart';
import '../infrastructure/media_kit_player_engine.dart';
import 'playback_session.dart';
import 'playback_rules_provider.dart';
import 'player_settings_provider.dart';

/// 跨平台本地文件选择器 Provider
final mediaFilePickerProvider = Provider<MediaFilePicker>((ref) {
  return const MediaFilePicker();
});

/// 播放会话 Provider（autoDispose，退出播放路由时兜底销毁引擎并捕获异步异常）
final playerSessionProvider = Provider.autoDispose<PlaybackSession>((ref) {
  final session = createMediaKitSession(
    settings: ref.read(playerSettingsProvider),
    rulesStore: ref.watch(playbackRulesStoreProvider),
  );
  final progressRepo = ref.watch(playbackProgressRepositoryProvider);
  final syncController = ref.read(syncControllerProvider.notifier);
  final progressEngine = ProgressPlayerEngine(
    inner: session.engine,
    progressRepository: progressRepo,
    onExitWithSavedProgress: () =>
        syncController.requestProgressSync(ProgressSyncTrigger.playbackExit),
  );

  ref.onDispose(() {
    progressEngine.dispose().catchError((Object e, StackTrace st) {
      AppLogger.instance.error(
        'Provider.onDispose 释放播放引擎异常',
        error: e,
        stackTrace: st,
      );
    });
  });

  return PlaybackSession(
    engine: progressEngine,
    videoBuilder: session.videoBuilder,
    maxVolume: session.maxVolume,
    adjustSubtitle: session.adjustSubtitle,
    rules: session.rules,
  );
});
