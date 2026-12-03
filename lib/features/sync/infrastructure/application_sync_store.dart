import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:cryptography/cryptography.dart';

import '../../library/infrastructure/media_library_repository.dart';
import '../../metadata/infrastructure/tmdb_token_store.dart';
import '../../player/domain/player_settings.dart';
import '../../player/domain/player_shortcuts.dart';
import '../../player/infrastructure/player_settings_store.dart';
import '../../sources/domain/openlist_models.dart';
import '../../sources/domain/source_models.dart';
import '../../sources/infrastructure/openlist_service.dart';
import '../../sources/infrastructure/remote_credentials_store.dart';
import '../domain/application_sync.dart';
import '../domain/sync_models.dart';
import '../../../core/database/app_database.dart';
import 'library_index_store.dart';

/// 配置同步基线保存在安全存储，网盘备份回读当前内核授权，不复制内核数据库。
class ApplicationSyncStore {
  ApplicationSyncStore({
    required this.repository,
    required this.credentials,
    required this.tmdb,
    required this.player,
    required this.deviceId,
    this.openList,
    FlutterSecureStorage? storage,
    TargetPlatform? platform,
    DateTime Function()? clock,
    Set<int> Function()? activeScans,
  }) : _storage = storage ?? const FlutterSecureStorage(),
       platform = platform ?? defaultTargetPlatform,
       _clock = clock ?? DateTime.now,
       _activeScans = activeScans ?? _noScans;

  final MediaLibraryRepository repository;
  final RemoteCredentialsStore credentials;
  final TmdbTokenStore tmdb;
  final PlayerSettingsStore player;
  final Future<String> Function() deviceId;
  final OpenListService? openList;
  final FlutterSecureStorage _storage;
  final TargetPlatform platform;
  final DateTime Function() _clock;
  final Set<int> Function() _activeScans;
  static Set<int> _noScans() => {};
  static const _storageKey = 'reelva_application_sync_state_v1';
  static const _indexStorageKey = 'library_index_sync_v1';

  Future<_LocalState> _read(String scope) async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return _LocalState(scope);
    final json = jsonDecode(raw) as Map<String, dynamic>;
    if (json['scope'] != scope) return _LocalState(scope);
    var document = ApplicationSyncDocument.fromJson(
      json['document'] as Map<String, dynamic>,
    );
    final cached = await (repository.db.select(
      repository.db.syncState,
    )..where((row) => row.key.equals(_indexStorageKey))).getSingleOrNull();
    if (cached != null) {
      final indexes = jsonDecode(cached.value) as Map<String, dynamic>;
      if (indexes['scope'] == scope) {
        final indexDocument = ApplicationSyncDocument.fromJson(
          indexes['document'] as Map<String, dynamic>,
        );
        document = ApplicationSyncDocument({
          ...document.records,
          ...indexDocument.records,
        });
      }
    }
    final observed = (json['observed'] as Map<String, dynamic>)
        .cast<String, String>();
    final upgraded = document.withWebdavAccountKeys();
    for (final alias in upgraded.aliases.entries) {
      final previous = observed.remove(alias.key);
      if (previous == null || observed.containsKey(alias.value)) continue;
      if (alias.key.startsWith('index:')) {
        observed[alias.value] = previous;
      } else {
        final value = document.records[alias.key]!.value!;
        if (previous == canonicalJson(value)) {
          observed[alias.value] = canonicalJson({
            ...value,
            'webdavAccountKey': upgraded
                .document
                .records[alias.value]!
                .value!['webdavAccountKey'],
          });
        }
      }
    }
    return _LocalState(
      scope,
      document: upgraded.document,
      observed: observed,
      bindings: (json['bindings'] as Map<String, dynamic>)
          .cast<String, String>(),
    );
  }

  Future<void> _save(_LocalState state) async {
    final records = state.document.records;
    await _storage.write(
      key: _storageKey,
      value: jsonEncode({
        'scope': state.scope,
        'document': ApplicationSyncDocument({
          for (final e in records.entries)
            if (!e.key.startsWith('index:')) e.key: e.value,
        }).toJson(),
        'observed': state.observed,
        'bindings': state.bindings,
      }),
    );
    await repository.db
        .into(repository.db.syncState)
        .insertOnConflictUpdate(
          SyncStateCompanion.insert(
            key: _indexStorageKey,
            value: jsonEncode({
              'scope': state.scope,
              'document': ApplicationSyncDocument({
                for (final e in records.entries)
                  if (e.key.startsWith('index:')) e.key: e.value,
              }).toJson(),
            }),
          ),
        );
  }

  static Future<String> _signature(String key, Object? value) async {
    final json = canonicalJson(value);
    if (!key.startsWith('index:')) return json;
    return (await Sha256().hash(utf8.encode(json))).bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  static String _identity(String kind, String root) => '$kind:$root';

  Future<Map<String, Map<String, dynamic>?>> _current(_LocalState state) async {
    final id = await deviceId();
    final token = await tmdb.read();
    final values = <String, Map<String, dynamic>?>{
      'tmdb': token == null ? null : {'token': token},
    };
    final settings = await player.readSaved();
    if (settings != null) {
      values['player:${platform.name}'] = Map<String, dynamic>.from(
        settings.toJson(),
      )..remove('input');
      values['shortcuts'] = Map<String, dynamic>.from(settings.input.toJson());
    }
    final sources = await repository.db
        .select(repository.db.mediaSources)
        .get();
    final cloudSecrets = <String, RemoteCredentials>{};
    for (final row in sources) {
      if (!const {
        'local',
        'androidSaf',
        'webdav',
        'smb',
        'openlist',
      }.contains(row.kind)) {
        continue;
      }
      final remote = const {'webdav', 'smb', 'openlist'}.contains(row.kind);
      RemoteCredentials? secret;
      if (remote && row.enabled) {
        if (row.kind == 'openlist' && openList != null) {
          final accountId = OpenListRoot.parse(row.rootLocator).accountId;
          secret = cloudSecrets[accountId] ??= await openList!.readAccount(
            accountId,
          );
        } else {
          secret = await credentials.read(row.credentialRef);
        }
      }
      final accountKey = row.kind == 'webdav' && secret != null
          ? webdavAccountKeyFor(row.rootLocator, secret.username)
          : row.webdavAccountKey;
      final identity = _identity(row.kind, row.rootLocator);
      final binding = state.bindings.entries
          .where((entry) => entry.value == identity)
          .firstOrNull;
      final key =
          binding?.key ??
          ApplicationSyncDocument.sourceKey(
            row.kind,
            row.rootLocator,
            id,
            webdavAccountKey: accountKey,
          );
      final original = state.document.records[key]?.value;
      if (!remote) state.bindings[key] = identity;
      values[key] = {
        'kind': original?['kind'] ?? row.kind,
        'rootLocator': original?['rootLocator'] ?? row.rootLocator,
        'originDeviceId': original?['originDeviceId'] ?? id,
        'name': row.name,
        'enabled': row.enabled,
        'extensions': jsonDecode(row.extensions),
        'excludedDirectories': jsonDecode(row.excludedDirectories),
        if (accountKey.isNotEmpty) 'webdavAccountKey': accountKey,
        if (remote) 'credentials': secret?.toJson(),
      };
      if (row.enabled && !_activeScans().contains(row.id)) {
        final index = await LibraryIndexStore(repository.db)
            .capture(await repository.getSource(row.id));
        if (index != null) values['index:$key'] = index;
      }
    }
    // 修改用户名后同步停用旧账号，避免其他设备恢复旧配置。
    for (final entry in state.document.records.entries) {
      final value = entry.value.value;
      if (entry.key.startsWith('source:') &&
          value?['kind'] == 'webdav' &&
          state.observed.containsKey(entry.key) &&
          !values.containsKey(entry.key)) {
        values[entry.key] = {...value!, 'enabled': false, 'credentials': null};
      }
    }
    return values;
  }

  Future<ApplicationSyncDocument> capture(String scope) async {
    final state = await _read(scope);
    final values = await _current(state);
    final id = await deviceId();
    final records = {...state.document.records};
    for (final entry in values.entries) {
      final signature = await _signature(entry.key, entry.value);
      // 新设备只修改画质等平台设置时，不用默认快捷键覆盖已有通用按键。
      if (entry.key == 'shortcuts' &&
          !state.observed.containsKey(entry.key) &&
          signature == canonicalJson(const PlayerInputSettings().toJson())) {
        continue;
      }
      if (state.observed[entry.key] == signature &&
              records.containsKey(entry.key) ||
          !state.observed.containsKey(entry.key) && entry.value == null) {
        continue;
      }
      final previous = records[entry.key];
      records[entry.key] = ApplicationSyncRecord(
        version: SyncVersion(
          stamp: max(
            _clock().millisecondsSinceEpoch,
            (previous?.version.stamp ?? 0) + 1,
          ),
          deviceId: id,
        ),
        value: entry.value,
      );
      state.observed[entry.key] = signature;
    }
    state.document = ApplicationSyncDocument(records);
    await _save(state);
    return state.document;
  }

  Future<int> apply(String scope, ApplicationSyncDocument incoming) async {
    // 网络等待期间产生的本地修改先登记，再按同一套版本规则合并。
    await capture(scope);
    final state = await _read(scope);
    final merged = state.document.merge(
      incoming.withWebdavAccountKeys().document,
    );
    final current = await _current(state);
    var applied = 0;
    final sourceEntries = merged.records.entries.where(
      (entry) =>
          entry.key.startsWith('source:') &&
          entry.value.value?['enabled'] == false,
    );
    final entries = [
      ...merged.records.entries.where(
        (entry) =>
            !entry.key.startsWith('source:') ||
            entry.value.value?['enabled'] != false,
      ),
      ...sourceEntries,
    ];
    for (final entry in entries) {
      final key = entry.key;
      if (key.startsWith('index:')) continue;
      final value = entry.value.value;
      if (current.containsKey(key) &&
          canonicalJson(current[key]) == canonicalJson(value)) {
        continue;
      }
      if (key == 'tmdb') {
        if (value == null) {
          await tmdb.delete();
        } else {
          await tmdb.save(value['token'] as String);
        }
      } else if (key == 'player:${platform.name}') {
        final settings = await player.read();
        await player.save(
          PlayerSettings.fromJson(
            value!,
            defaults: settings,
          ).copyWith(input: settings.input),
        );
      } else if (key == 'shortcuts') {
        await player.save(
          (await player.read()).copyWith(
            input: PlayerInputSettings.fromJson(value!),
          ),
        );
      } else if (key.startsWith('source:')) {
        final source = value!;
        final applied = source['kind'] == 'webdav'
            ? await repository.db.transaction(
                () => _applySource(state, key, source),
              )
            : await _applySource(state, key, source);
        if (!applied) continue;
      } else {
        // 其他平台的播放器偏好保留在同步文档中，不应用到当前平台。
        continue;
      }
      state.observed[key] = canonicalJson(value);
      applied++;
    }
    state.document = merged;
    var restoredIndex = false;
    for (final entry in merged.records.entries.where(
      (e) => e.key.startsWith('index:'),
    )) {
      final signature = await _signature(entry.key, entry.value.value);
      if (current.containsKey(entry.key) &&
          await _signature(entry.key, current[entry.key]) == signature) {
        continue;
      }
      final source = await _indexSource(state, entry.key.substring(6));
      if (source == null ||
          !source.enabled ||
          _activeScans().contains(source.id)) {
        continue;
      }
      await LibraryIndexStore(repository.db)
          .restore(source, entry.value.value!);
      restoredIndex = true;
      state.observed[entry.key] = signature;
      applied++;
    }
    await _save(state);
    if (restoredIndex) repository.schedulePendingRecognition();
    return applied;
  }

  Future<MediaSourceConfig?> _indexSource(_LocalState state, String key) {
    final value = state.document.records[key]?.value;
    if (value == null) return Future.value(null);
    final kind = value['kind'] as String;
    if (kind == 'webdav') {
      return repository.findWebdavSource(
        value['rootLocator'] as String,
        value['webdavAccountKey'] as String? ?? '',
        credentials,
      );
    }
    if (const {'smb', 'openlist'}.contains(kind)) {
      return repository.findSourceByRoot(kind, value['rootLocator'] as String);
    }
    final binding = state.bindings[key];
    if (binding == null) return Future.value(null);
    final split = binding.indexOf(':');
    return repository.findSourceByRoot(
      binding.substring(0, split),
      binding.substring(split + 1),
    );
  }

  Future<bool> _applySource(
    _LocalState state,
    String key,
    Map<String, dynamic> value,
  ) async {
    var kind = value['kind'] as String;
    var root = value['rootLocator'] as String;
    final remote = const {'webdav', 'smb', 'openlist'}.contains(kind);
    if (!remote) {
      final binding = state.bindings[key];
      if (binding == null) return false;
      final separator = binding.indexOf(':');
      kind = binding.substring(0, separator);
      root = binding.substring(separator + 1);
    }
    final accountKey = value['webdavAccountKey'] as String? ?? '';
    final existing = kind == 'webdav'
        ? await repository.findWebdavSource(root, accountKey, credentials)
        : await repository.findSourceByRoot(kind, root);
    if (value['enabled'] == false) {
      if (existing != null) {
        if (kind != 'openlist' && existing.credentialRef != null) {
          await credentials.delete(existing.credentialRef!);
        }
        await repository.updateSourceCredentials(
          existing.id,
          null,
          webdavAccountKey: kind == 'webdav' ? accountKey : null,
        );
        await repository.disableSource(existing.id);
      }
      if (kind == 'openlist') {
        final accountId = OpenListRoot.parse(root).accountId;
        if (openList != null) {
          await openList!.deleteAccount(accountId);
        } else if (!await _hasEnabledAccount(accountId)) {
          await credentials.delete(
            OpenListService.credentialReference(accountId),
          );
        }
      }
      return true;
    }
    String? reference = existing?.credentialRef;
    if (remote) {
      final raw = value['credentials'] as Map<String, dynamic>?;
      final secret = raw == null
          ? const RemoteCredentials.anonymous()
          : RemoteCredentials.fromJson(raw);
      if (kind == 'openlist') {
        final accountId = OpenListRoot.parse(root).accountId;
        reference = OpenListService.credentialReference(accountId);
        if (openList != null) {
          await openList!.restoreAccount(
            accountId: accountId,
            name: value['name'] as String,
            credentials: secret,
          );
        } else {
          final local = await _readCloudCredentials(
            existing?.credentialRef ?? reference,
          );
          await credentials.write(
            reference,
            local == null || secret.compareOpenListAuthorization(local) > 0
                ? secret
                : local,
          );
        }
      } else if (secret.isAnonymous) {
        if (reference != null) await credentials.delete(reference);
        reference = null;
      } else {
        reference ??= RemoteCredentialsStore.generateReference(kind);
        await credentials.write(reference, secret);
      }
    }
    try {
      await repository.upsertSource(
        kind: kind,
        rootLocator: root,
        name: value['name'] as String,
        webdavAccountKey: accountKey,
        existingSourceId: existing?.id,
        credentialRef: reference,
        clearCredentialRef: reference == null,
        extensions: (value['extensions'] as List<dynamic>).cast<String>(),
        excludedDirectories: (value['excludedDirectories'] as List<dynamic>)
            .cast<String>(),
      );
    } catch (_) {
      if (reference != null && reference != existing?.credentialRef) {
        if (kind == 'openlist') {
          final accountId = OpenListRoot.parse(root).accountId;
          if (openList != null) {
            await openList!.deleteAccount(accountId);
          } else if (!await _hasEnabledAccount(accountId)) {
            await credentials.delete(reference);
          }
        } else {
          await credentials.delete(reference);
        }
      }
      rethrow;
    }
    return true;
  }

  Future<RemoteCredentials?> _readCloudCredentials(String reference) async {
    try {
      final secret = await credentials.read(reference);
      return secret.openListDriver != null &&
              secret.openListAuthorization.isNotEmpty
          ? secret
          : null;
    } on MediaSourceException catch (error) {
      if (error.code == 'credential_not_found') return null;
      rethrow;
    }
  }

  Future<bool> _hasEnabledAccount(String accountId) async {
    final sources = await repository.db
        .select(repository.db.mediaSources)
        .get();
    return sources.any(
      (source) =>
          source.enabled &&
          source.kind == 'openlist' &&
          OpenListRoot.parse(source.rootLocator).accountId == accountId,
    );
  }

  Future<List<PendingSourceBinding>> pendingSources(String scope) async {
    final state = await _read(scope);
    return [
      for (final entry in state.document.records.entries)
        if (entry.key.startsWith('source:') &&
            entry.value.value?['enabled'] == true &&
            const {
              'local',
              'androidSaf',
            }.contains(entry.value.value?['kind']) &&
            !state.bindings.containsKey(entry.key))
          PendingSourceBinding(entry.key, entry.value.value!),
    ];
  }

  Future<void> bindSource(
    String scope,
    String key,
    MediaSourceConfig source,
  ) async {
    final state = await _read(scope);
    final identity = _identity(source.kind, source.rootLocator);
    if (state.bindings.entries.any(
      (entry) => entry.key != key && entry.value == identity,
    )) {
      throw const SyncException('该目录已绑定其他同步媒体源');
    }
    state.bindings[key] = identity;
    state.observed[key] = canonicalJson(state.document.records[key]!.value);
    final index = state.document.records['index:$key'];
    if (index != null) {
      await LibraryIndexStore(repository.db).restore(source, index.value!);
      state.observed['index:$key'] = await _signature(
        'index:$key',
        index.value,
      );
    }
    await _save(state);
    if (index != null) repository.schedulePendingRecognition();
  }
}

class _LocalState {
  _LocalState(
    this.scope, {
    this.document = const ApplicationSyncDocument({}),
    Map<String, String>? observed,
    Map<String, String>? bindings,
  }) : observed = observed ?? {},
       bindings = bindings ?? {};

  final String scope;
  ApplicationSyncDocument document;
  final Map<String, String> observed;
  final Map<String, String> bindings;
}

String canonicalJson(Object? value) {
  Object? sorted(Object? item) => switch (item) {
    Map<String, dynamic>() => {
      for (final key in item.keys.toList()..sort()) key: sorted(item[key]),
    },
    List<dynamic>() => item.map(sorted).toList(),
    _ => item,
  };
  return jsonEncode(sorted(value));
}
