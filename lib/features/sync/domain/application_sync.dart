import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../metadata/infrastructure/tmdb_token_store.dart';
import '../../player/domain/player_settings.dart';
import '../../player/domain/player_shortcuts.dart';
import '../../sources/domain/openlist_models.dart';
import '../../sources/domain/source_models.dart';
import '../../sources/infrastructure/remote_credentials_store.dart';
import 'sync_models.dart';
import '../infrastructure/library_index_store.dart';

class ApplicationSyncRecord {
  const ApplicationSyncRecord({required this.version, required this.value});

  final SyncVersion version;
  final Map<String, dynamic>? value;

  Map<String, dynamic> toJson() => {
    'version': version.toJson(),
    'value': value,
  };
}

/// 按设置类别、平台、媒体源及索引快照分别合并，不包含设备运行状态。
class ApplicationSyncDocument {
  const ApplicationSyncDocument(this.records);

  final Map<String, ApplicationSyncRecord> records;

  Map<String, dynamic> toJson() => {
    'version': 1,
    'records': records.map((key, value) => MapEntry(key, value.toJson())),
  };

  factory ApplicationSyncDocument.fromJson(Map<String, dynamic> json) {
    try {
      if (json['version'] != 1) throw const FormatException();
      final raw = json['records'] as Map<String, dynamic>;
      final records = <String, ApplicationSyncRecord>{};
      for (final entry in raw.entries) {
        final record = entry.value as Map<String, dynamic>;
        final value = record['value'] as Map<String, dynamic>?;
        _validate(entry.key, value);
        records[entry.key] = ApplicationSyncRecord(
          version: SyncVersion.fromJson(
            record['version'] as Map<String, dynamic>,
          ),
          value: value,
        );
      }
      return ApplicationSyncDocument(records);
    } catch (_) {
      throw const SyncException('同步的应用配置格式无效');
    }
  }

  ApplicationSyncDocument merge(ApplicationSyncDocument other) {
    final merged = {...records};
    for (final entry in other.records.entries) {
      final current = merged[entry.key];
      if (current == null ||
          entry.value.version.compareTo(current.version) > 0) {
        merged[entry.key] = entry.value;
      }
    }
    // 目录设置的版本不能淘汰较新的令牌；同账号的目录共用整组授权。
    final accounts = <String, RemoteCredentials>{};
    for (final entry in [...records.entries, ...other.records.entries]) {
      final value = entry.value.value;
      if (!entry.key.startsWith('source:') ||
          value?['kind'] != 'openlist' ||
          value?['enabled'] != true) {
        continue;
      }
      final secret = RemoteCredentials.fromJson(
        value!['credentials'] as Map<String, dynamic>,
      );
      if (secret.openListDriver != '123 Open') continue;
      final accountId = OpenListRoot.parse(value['rootLocator'] as String)
          .accountId;
      final current = accounts[accountId];
      if (current == null || secret.compareOpenListAuthorization(current) > 0) {
        accounts[accountId] = secret;
      }
    }
    for (final entry in merged.entries.toList()) {
      final value = entry.value.value;
      if (!entry.key.startsWith('source:') ||
          value?['kind'] != 'openlist' ||
          value?['enabled'] != true) {
        continue;
      }
      final accountId = OpenListRoot.parse(value!['rootLocator'] as String)
          .accountId;
      final newest = accounts[accountId];
      if (newest == null) continue;
      final current = RemoteCredentials.fromJson(
        value['credentials'] as Map<String, dynamic>,
      );
      if (newest.compareOpenListAuthorization(current) > 0) {
        merged[entry.key] = ApplicationSyncRecord(
          version: entry.value.version,
          value: {...value, 'credentials': newest.toJson()},
        );
      }
    }
    return ApplicationSyncDocument(merged);
  }

  /// 旧快照以地址为键，可以从启用中的源凭据推导账号，并迁移对应索引。
  ({ApplicationSyncDocument document, Map<String, String> aliases})
  withWebdavAccountKeys() {
    final aliases = <String, String>{};
    final updated = {...records};

    void moveRecord(String from, String to, ApplicationSyncRecord record) {
      final existing = updated[to];
      if (existing == null || record.version.compareTo(existing.version) > 0) {
        updated[to] = record;
      }
      updated.remove(from);
      aliases[from] = to;
    }

    for (final entry in records.entries) {
      final value = entry.value.value;
      if (!entry.key.startsWith('source:') ||
          value == null ||
          value['kind'] != 'webdav' ||
          value['enabled'] != true ||
          value.containsKey('webdavAccountKey')) {
        continue;
      }
      final root = value['rootLocator'] as String;
      final credentials = value['credentials'] as Map<String, dynamic>?;
      final accountKey = webdavAccountKeyFor(
        root,
        credentials?['username'] as String? ?? '',
      );
      final key = sourceKey(
        'webdav',
        root,
        value['originDeviceId'] as String,
        webdavAccountKey: accountKey,
      );
      moveRecord(
        entry.key,
        key,
        ApplicationSyncRecord(
          version: entry.value.version,
          value: {...value, 'webdavAccountKey': accountKey},
        ),
      );
      final indexKey = 'index:${entry.key}';
      final index = records[indexKey];
      if (index != null) moveRecord(indexKey, 'index:$key', index);
    }
    return (document: ApplicationSyncDocument(updated), aliases: aliases);
  }

  static String sourceKey(
    String kind,
    String root,
    String deviceId, {
    String webdavAccountKey = '',
  }) =>
      'source:${const {'webdav', 'smb', 'openlist'}.contains(kind) ? 'network' : deviceId}:'
      '${base64Url.encode(utf8.encode('$kind:$root'))}'
      '${webdavAccountKey.isEmpty ? '' : ':$webdavAccountKey'}';

  static void _validate(String key, Map<String, dynamic>? value) {
    if (key.startsWith('index:source:')) {
      if (value == null) throw const FormatException();
      LibraryIndexStore.validate(value);
    } else if (key == 'tmdb') {
      if (value != null &&
          !TmdbTokenStore.isValidToken(value['token'] as String)) {
        throw const FormatException();
      }
    } else if (key == 'shortcuts') {
      if (value == null) throw const FormatException();
      PlayerInputSettings.fromJson(value).validate();
    } else if (key.startsWith('player:')) {
      final platform = TargetPlatform.values.byName(key.substring(7));
      if (value == null || value.containsKey('input')) {
        throw const FormatException();
      }
      PlayerSettings.fromJson(
        value,
        defaults: PlayerSettings.defaultsFor(platform),
      );
    } else if (key.startsWith('source:')) {
      if (value == null) throw const FormatException();
      final kind = value['kind'] as String;
      final root = value['rootLocator'] as String;
      final origin = value['originDeviceId'] as String;
      final accountKey = value['webdavAccountKey'] as String? ?? '';
      if (!const {
            'local',
            'androidSaf',
            'webdav',
            'smb',
            'openlist',
          }.contains(kind) ||
          !RegExp(r'^[0-9a-f]{32}$').hasMatch(origin) ||
          (value.containsKey('webdavAccountKey') &&
              (kind != 'webdav' ||
                  !RegExp(r'^[0-9a-f]{64}$').hasMatch(accountKey))) ||
          sourceKey(kind, root, origin, webdavAccountKey: accountKey) != key ||
          value['name'] is! String ||
          value['enabled'] is! bool) {
        throw const FormatException();
      }
      sanitizeAndValidateRootLocator(kind: kind, rawInput: root);
      if (kind == 'openlist') OpenListRoot.parse(root);
      (value['extensions'] as List<dynamic>).cast<String>().toList();
      (value['excludedDirectories'] as List<dynamic>).cast<String>().toList();
      final credentials = value['credentials'];
      RemoteCredentials? secret;
      if (credentials != null) {
        if (!const {'webdav', 'smb', 'openlist'}.contains(kind)) {
          throw const FormatException();
        }
        secret = RemoteCredentials.fromJson(
          credentials as Map<String, dynamic>,
        );
        if (kind == 'openlist' &&
            (!openListDrivers.containsKey(secret.openListDriver) ||
                secret.openListAuthorization.isEmpty)) {
          throw const FormatException();
        }
      } else if (kind == 'openlist' && value['enabled'] == true) {
        throw const FormatException();
      }
      if (accountKey.isNotEmpty &&
          value['enabled'] == true &&
          accountKey != webdavAccountKeyFor(root, secret?.username ?? '')) {
        throw const FormatException();
      }
    } else {
      throw const FormatException();
    }
  }
}

class ApplicationSyncSnapshot {
  const ApplicationSyncSnapshot(
    this.body,
    this.etag, {
    this.updates = const [],
  });
  final String body;
  final String? etag;
  final List<String> updates;
}

abstract interface class ApplicationSyncTransport {
  Future<ApplicationSyncSnapshot?> downloadApplicationData();

  /// 有强 ETag 时条件更新原文件，否则保存独立快照；false 表示条件冲突。
  Future<bool> uploadApplicationData(
    String body, {
    required String deviceId,
    String? etag,
  });
}

class PendingSourceBinding {
  const PendingSourceBinding(this.key, this.value);
  final String key;
  final Map<String, dynamic> value;
  String get name => value['name'] as String;
  String get rootLocator => value['rootLocator'] as String;
  List<String> get extensions =>
      (value['extensions'] as List<dynamic>).cast<String>();
  List<String> get excludedDirectories =>
      (value['excludedDirectories'] as List<dynamic>).cast<String>();
}
