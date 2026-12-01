import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';

import '../../../core/database/app_database.dart';
import '../../sync/domain/application_sync.dart';
import '../../sync/domain/sync_models.dart';
import '../../sync/infrastructure/application_sync_store.dart'
    show canonicalJson;
import '../../sync/infrastructure/sync_repository.dart';
import '../domain/playback_rules.dart';

class PlaybackRulesStore extends ChangeNotifier {
  PlaybackRulesStore({required this._repository});

  final SyncRepository Function() _repository;
  Future<String> deviceId() => _repository().deviceId();
  static const _storageKey = 'playback_rules_v1';

  PlaybackRulesDocument? _document;
  Set<String> blockedWords = const {};
  Future<void>? _loading;
  Future<void> _pending = Future.value();
  bool _disposed = false;

  Map<String, dynamic>? value(String key) => _document?.records[key]?.value;

  Future<PlaybackRuleIdentity?> loadIdentity(int fileId) async {
    // 下载副本在源离线时仍使用原季集身份和原文件名。
    final db = _repository().db;
    final row = await db
        .customSelect(
          '''
      SELECT w.id AS work_id, e.episode_number, s.season_number,
             me.name, me.size, ei.provider_entity_id
      FROM media_files mf
      JOIN media_entries me ON me.id = mf.entry_id
      JOIN media_assignments a ON a.file_id = mf.id
      JOIN episodes e ON e.id = a.episode_id
      JOIN seasons s ON s.id = e.season_id
      JOIN works w ON w.id = s.series_id
      LEFT JOIN external_ids ei ON ei.work_id = w.id AND ei.provider = 'tmdb'
      WHERE mf.id = ? AND w.type = 'series'
        AND s.season_number >= 0 AND e.episode_number > 0
      ''',
          variables: [Variable.withInt(fileId)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final external = row.readNullable<String>('provider_entity_id');
    final tmdb = external != null && external.startsWith('series:')
        ? int.tryParse(external.substring(7))
        : null;
    return PlaybackRuleIdentity(
      fileId: fileId,
      workId: row.read<int>('work_id'),
      tmdbId: tmdb != null && tmdb > 0 ? tmdb : null,
      season: row.read<int>('season_number'),
      episode: row.read<int>('episode_number'),
      fileName: row.read<String>('name'),
      indexedBytes: row.readNullable<int>('size'),
    );
  }

  Future<void> load() async {
    if (_document == null) {
      await (_loading ??= _read().whenComplete(() => _loading = null));
    }
  }

  Future<void> _read() async {
    final db = _repository().db;
    final row = await (db.select(
      db.syncState,
    )..where((row) => row.key.equals(_storageKey))).getSingleOrNull();
    _setDocument(
      row == null
          ? const PlaybackRulesDocument({})
          : PlaybackRulesDocument.fromJson(
              jsonDecode(row.value) as Map<String, dynamic>,
              allowLocal: true,
            ),
    );
  }

  void _setDocument(PlaybackRulesDocument document) {
    _document = document;
    blockedWords = Set.unmodifiable({
      for (final entry in document.records.entries)
        if (entry.key.startsWith('word:') && entry.value.value != null)
          entry.value.value!['word'] as String,
    });
    if (!_disposed) notifyListeners();
  }

  Future<void> _save(PlaybackRulesDocument document) async {
    final db = _repository().db;
    await db
        .into(db.syncState)
        .insertOnConflictUpdate(
          SyncStateCompanion.insert(
            key: _storageKey,
            value: jsonEncode(document.toJson()),
          ),
        );
    _setDocument(document);
  }

  Future<T> _mutate<T>(Future<T> Function() action) {
    final operation = _pending.then((_) async {
      await load();
      return action();
    });
    _pending = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> write(String key, Map<String, dynamic>? value) =>
      _mutate(() async {
        final records = _document!.records;
        final previous = records[key];
        if (canonicalJson(previous?.value) == canonicalJson(value)) return;
        final version = SyncVersion(
          stamp: max(
            DateTime.now().millisecondsSinceEpoch,
            (previous?.version.stamp ?? 0) + 1,
          ),
          deviceId: await deviceId(),
        );
        await _save(
          PlaybackRulesDocument({
            ...records,
            key: ApplicationSyncRecord(version: version, value: value),
          }),
        );
      });

  Future<PlaybackRulesDocument> capture() async {
    await _pending;
    await load();
    return PlaybackRulesDocument({
      for (final entry in _document!.records.entries)
        if (!entry.key.startsWith('local:')) entry.key: entry.value,
    });
  }

  Future<int> apply(PlaybackRulesDocument incoming) => _mutate(() async {
    final current = _document!;
    final merged = current.merge(incoming);
    var applied = 0;
    var changed = false;
    for (final entry in merged.records.entries) {
      final previous = current.records[entry.key];
      if (identical(previous, entry.value)) continue;
      changed = true;
      if (canonicalJson(previous?.value) != canonicalJson(entry.value.value)) {
        applied++;
      }
    }
    if (changed) await _save(merged);
    return applied;
  });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
