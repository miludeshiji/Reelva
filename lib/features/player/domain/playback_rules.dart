import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../sync/domain/application_sync.dart';
import '../../sync/domain/sync_models.dart';
import 'playback_chapter.dart';
import 'playback_track_rule.dart';

class PlaybackRuleIdentity {
  const PlaybackRuleIdentity({
    required this.fileId,
    required this.workId,
    required this.tmdbId,
    required this.season,
    required this.episode,
    required this.fileName,
    required this.indexedBytes,
  });

  final int fileId;
  final int workId;
  final int? tmdbId;
  final int season;
  final int episode;
  final String fileName;
  final int? indexedBytes;

  String get _localSeason => 'local:$workId:s$season';
  String get seasonKey =>
      tmdbId == null ? _localSeason : 'tmdb:$tmdbId:s$season';

  String versionKey(Duration duration, int? nativeBytes) {
    final bytes = nativeBytes ?? indexedBytes ?? 0;
    final shareable = tmdbId != null && bytes > 0 && fileName.isNotEmpty;
    // 按原文件名、字节长度和时长定位版本；离线副本与远程原件沿用同一原文件名。
    final identity = jsonEncode([
      fileName,
      bytes,
      duration.inMilliseconds,
      if (!shareable) fileId,
    ]);
    final digest = sha256.convert(utf8.encode(identity));
    return '${shareable ? seasonKey : _localSeason}:e$episode:v$digest';
  }
}

String normalizeBlockedWord(String word) => word.trim().toLowerCase();

/// 规则单独版本化，每个轨道、区间、自动开关和屏蔽词独立比较版本。
class PlaybackRulesDocument {
  const PlaybackRulesDocument(this.records);

  final Map<String, ApplicationSyncRecord> records;

  static final _seasonKey = RegExp(
    r'^(tmdb|local):[1-9]\d*:s\d+:(audio|subtitle|intro:range|credits:range|intro:auto|credits:auto)$',
  );
  static final _versionKey = RegExp(
    r'^(tmdb|local):[1-9]\d*:s\d+:e[1-9]\d*:v[0-9a-f]{64}:(intro|credits):range$',
  );

  static String wordKey(String word) => 'word:$word';

  Map<String, dynamic> toJson() => {
    'version': 1,
    'records': records.map((key, value) => MapEntry(key, value.toJson())),
  };

  factory PlaybackRulesDocument.fromJson(
    Map<String, dynamic> json, {
    bool allowLocal = false,
  }) {
    try {
      if (json['version'] != 1) throw const FormatException();
      final raw = json['records'] as Map<String, dynamic>;
      final records = <String, ApplicationSyncRecord>{};
      for (final entry in raw.entries) {
        final record = entry.value as Map<String, dynamic>;
        final value = record['value'] as Map<String, dynamic>?;
        _validate(entry.key, value, allowLocal: allowLocal);
        records[entry.key] = ApplicationSyncRecord(
          version: SyncVersion.fromJson(
            record['version'] as Map<String, dynamic>,
          ),
          value: value,
        );
      }
      return PlaybackRulesDocument(records);
    } catch (_) {
      throw const SyncException('追剧规则文档格式无效');
    }
  }

  static void _validate(
    String key,
    Map<String, dynamic>? value, {
    required bool allowLocal,
  }) {
    if (key.startsWith('word:')) {
      final word = key.substring(5);
      if (word.isEmpty ||
          normalizeBlockedWord(word) != word ||
          (value != null && value['word'] != word)) {
        throw const FormatException();
      }
      return;
    }
    if ((!allowLocal && key.startsWith('local:')) ||
        (!_seasonKey.hasMatch(key) && !_versionKey.hasMatch(key))) {
      throw const FormatException();
    }
    if (value == null) return;
    if (key.endsWith(':range')) {
      PlaybackSkipRange.fromJson(value);
    } else if (key.endsWith(':auto')) {
      if (value['enabled'] is! bool) throw const FormatException();
    } else {
      PlaybackTrackRule.fromJson(value, audio: key.endsWith(':audio'));
    }
  }

  PlaybackRulesDocument merge(PlaybackRulesDocument other) {
    final merged = {...records};
    for (final entry in other.records.entries) {
      final current = merged[entry.key];
      if (current == null ||
          entry.value.version.compareTo(current.version) > 0) {
        merged[entry.key] = entry.value;
      }
    }
    return PlaybackRulesDocument(merged);
  }
}
