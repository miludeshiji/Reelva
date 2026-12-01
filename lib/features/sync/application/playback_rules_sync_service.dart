import 'dart:convert';

import '../../player/domain/playback_rules.dart';
import '../../player/infrastructure/playback_rules_store.dart';
import '../domain/sync_models.dart';
import '../infrastructure/application_sync_store.dart' show canonicalJson;
import '../infrastructure/sync_cipher.dart';
import '../infrastructure/webdav_sync_transport.dart';

/// 单独同步规则，旧端仍按原样读取应用配置 v1 和进度批次。
class PlaybackRulesSyncService {
  PlaybackRulesSyncService({
    required this.store,
    required this.transport,
    required this.password,
  });

  final PlaybackRulesStore store;
  final WebDavSyncTransport transport;
  final String password;

  Future<int> synchronize() async {
    final cipher = SyncCipher();
    for (var attempt = 0; attempt < 3; attempt++) {
      final snapshot = await transport.downloadPlaybackRules();
      var remote = const PlaybackRulesDocument({});
      var encrypted = false;
      if (snapshot != null) {
        for (final body in [snapshot.body, ...snapshot.updates]) {
          final decoded = _decode(body);
          final isEncrypted = decoded.containsKey('format');
          if (isEncrypted && password.isEmpty) {
            throw const SyncException('远端追剧规则已加密，请填写原同步加密密码后重试');
          }
          encrypted = encrypted || isEncrypted;
          remote = remote.merge(
            PlaybackRulesDocument.fromJson(
              isEncrypted ? await cipher.decrypt(body, password) : decoded,
            ),
          );
        }
      }
      final merged = (await store.capture()).merge(remote);
      if (canonicalJson(merged.toJson()) != canonicalJson(remote.toJson()) ||
          snapshot != null && encrypted != password.isNotEmpty) {
        final body = password.isEmpty
            ? jsonEncode(merged.toJson())
            : await cipher.encrypt(merged.toJson(), password);
        if (!await transport.uploadPlaybackRules(
          body,
          deviceId: await store.deviceId(),
          etag: snapshot?.etag,
        )) {
          continue;
        }
      }
      // 写入可能与用户操作同时发生，合并时再次读取最新本机规则。
      return store.apply(merged);
    }
    throw const SyncException('其他设备正在更新追剧规则，请稍后重新同步');
  }

  Map<String, dynamic> _decode(String body) {
    try {
      return jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      throw const SyncException('追剧规则文档格式无效');
    }
  }
}
