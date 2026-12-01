import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../sync/application/sync_providers.dart';
import '../infrastructure/playback_rules_store.dart';

final playbackRulesStoreProvider = Provider<PlaybackRulesStore>((ref) {
  final store = PlaybackRulesStore(
    repository: () => ref.read(syncRepositoryProvider),
  );
  ref.onDispose(store.dispose);
  return store;
});
