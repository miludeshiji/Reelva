import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:reelva/app/router.dart';
import 'package:reelva/app/theme/reelva_theme.dart';
import 'package:reelva/features/sync/application/sync_providers.dart';
import 'package:reelva/features/update/presentation/update_prompt_host.dart';

class ReelvaApp extends ConsumerStatefulWidget {
  const ReelvaApp({super.key});

  @override
  ConsumerState<ReelvaApp> createState() => _ReelvaAppState();
}

class _ReelvaAppState extends ConsumerState<ReelvaApp>
    with WidgetsBindingObserver {
  bool _needsForegroundSync = true;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    binding.addPostFrameCallback((_) {
      if (!mounted) return;
      final lifecycle = binding.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
        _syncForegroundProgress();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncForegroundProgress();
    } else {
      _needsForegroundSync = true;
    }
  }

  void _syncForegroundProgress() {
    if (!_needsForegroundSync) return;
    _needsForegroundSync = false;
    ref
        .read(syncControllerProvider.notifier)
        .requestProgressSync(ProgressSyncTrigger.foreground);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);

    return MaterialApp.router(
      title: 'Reelva',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.light,
      darkTheme: ReelvaTheme.player,
      theme: ReelvaTheme.light,
      routerConfig: router,
      builder: (context, child) => UpdatePromptHost(
        router: router,
        child: child ?? const SizedBox.shrink(),
      ),
    );
  }
}
