import 'package:path/path.dart' as p;

import 'playback_snapshot.dart';
import 'subtitle_files.dart';

enum _TrackRole { regular, forced, accessibility, commentary }

/// 只保存轨道特征，实际选择的编号在每个文件中重新匹配。
class PlaybackTrackRule {
  const PlaybackTrackRule._({
    this.language,
    this.title,
    this.codec,
    this._role,
    this.disabled = false,
  });

  final String? language;
  final String? title;
  final String? codec;
  final _TrackRole? _role;
  final bool disabled;

  static PlaybackTrackRule? fromTrack(
    PlaybackTrack track, {
    required bool audio,
    required String fileName,
  }) {
    if (track.id == 'auto') return null;
    if (track.id == 'no' || track.id == 'off') {
      return audio ? null : const PlaybackTrackRule._(disabled: true);
    }
    final rawTitle = track.title;
    var title = rawTitle;
    if (rawTitle != null && isSubtitleFile(rawTitle)) {
      title = p.basenameWithoutExtension(rawTitle);
      final video = p.basenameWithoutExtension(fileName);
      if (title.toLowerCase().startsWith(video.toLowerCase()) &&
          (title.length == video.length ||
              RegExp(r'^[.\s_\-\[(]')
                  .hasMatch(title.substring(video.length)))) {
        title = title.substring(video.length);
      }
    }
    final normalizedTitle = title
        ?.toLowerCase()
        .replaceAll(RegExp(r'[\s._\-()\[\]]+'), ' ')
        .trim();
    final language = _language(track.language, normalizedTitle);
    if (language == null &&
        (normalizedTitle == null || normalizedTitle.isEmpty)) {
      return null;
    }
    return PlaybackTrackRule._(
      language: language,
      title: normalizedTitle == '' ? null : normalizedTitle,
      codec: track.codec?.toLowerCase(),
      role: _roleFromTitle(normalizedTitle ?? ''),
    );
  }

  Map<String, dynamic> toJson() => {
    if (disabled) 'disabled': true,
    if (language != null) 'language': language,
    if (title != null) 'title': title,
    if (codec != null) 'codec': codec,
    if (_role != null) 'role': _role.name,
  };

  factory PlaybackTrackRule.fromJson(
    Map<String, dynamic> json, {
    required bool audio,
  }) {
    if (json['disabled'] == true && !audio) {
      return const PlaybackTrackRule._(disabled: true);
    }
    final language = json['language'] as String?;
    final title = json['title'] as String?;
    if ((language ?? '').isEmpty && (title ?? '').isEmpty) {
      throw const FormatException();
    }
    return PlaybackTrackRule._(
      language: language,
      title: title,
      codec: json['codec'] as String?,
      role: _TrackRole.values.byName(json['role'] as String),
    );
  }

  String? match(
    List<PlaybackTrack> tracks, {
    required bool audio,
    required String fileName,
  }) {
    if (disabled) return 'no';
    String? selected;
    var bestScore = 0;
    for (final track in tracks) {
      final candidate = fromTrack(track, audio: audio, fileName: fileName);
      if (candidate == null || candidate.disabled || candidate._role != _role) {
        continue;
      }
      final sameTitle = title != null && candidate.title == title;
      final sameLanguage = language != null && candidate.language == language;
      final similarLanguage =
          language != null &&
          candidate.language != null &&
          (language == 'zh' && candidate.language!.startsWith('zh-') ||
              candidate.language == 'zh' && language!.startsWith('zh-'));
      // 标题不能覆盖两个明确不同的语言，也不能用轨道顺序打破平局。
      if (!sameLanguage &&
          !similarLanguage &&
          (!sameTitle || language != null && candidate.language != null)) {
        continue;
      }
      final score =
          (sameLanguage
              ? 8
              : similarLanguage
              ? 4
              : 0) +
          (sameTitle ? 3 : 0) +
          (codec != null && candidate.codec == codec ? 1 : 0);
      if (score > bestScore) {
        bestScore = score;
        selected = track.id;
      } else if (score == bestScore) {
        selected = null;
      }
    }
    return selected;
  }

  static String? _language(String? language, String? title) {
    final tag = (language ?? '').trim().toLowerCase().replaceAll('_', '-');
    final chinese =
        tag.isEmpty || const {'zh', 'chi', 'zho', 'und'}.contains(tag);
    if (title != null && chinese) {
      if (_simplified.hasMatch(title)) return 'zh-hans';
      if (_traditional.hasMatch(title)) return 'zh-hant';
    }
    final fallback = title == null ? null : subtitleLanguage('$title.srt');
    final specified = tag.isEmpty || tag == 'und' || tag == 'unknown'
        ? fallback
        : tag;
    return switch (specified) {
      'zh' || 'chi' || 'zho' => 'zh',
      'chs' || 'sc' || 'zh-hans' || 'zh-cn' || 'zh-sg' => 'zh-hans',
      'cht' || 'tc' || 'zh-hant' || 'zh-tw' || 'zh-hk' || 'zh-mo' => 'zh-hant',
      'eng' || 'english' => 'en',
      'jpn' || 'japanese' => 'ja',
      'kor' || 'korean' => 'ko',
      'fre' || 'fra' => 'fr',
      'ger' || 'deu' => 'de',
      'spa' => 'es',
      'por' => 'pt',
      'rus' => 'ru',
      'ita' => 'it',
      'dut' || 'nld' => 'nl',
      'vie' => 'vi',
      'tha' => 'th',
      'ara' => 'ar',
      'ind' => 'id',
      'hin' => 'hi',
      final value => value?.split('-').first,
    };
  }

  static final _simplified = RegExp(
    r'简[体中]|簡[體中]|\bsimplified\b|\b(zh hans|chs|sc)\b',
  );
  static final _traditional = RegExp(
    r'繁[体體中]|\btraditional\b|\b(zh hant|cht|tc)\b',
  );
  static final _commentary = RegExp(r'\bcommentary\b|评论音轨|導演評述|导演解说');
  static final _accessibility = RegExp(
    r'\b(sdh|cc|hearing impaired|audio description|descriptive audio)\b|听障|聽障|口述影像',
  );
  static final _forced = RegExp(r'\bforced\b|\bsigns\b|强制|強制');

  static _TrackRole _roleFromTitle(String title) {
    if (_commentary.hasMatch(title)) return _TrackRole.commentary;
    if (_accessibility.hasMatch(title)) return _TrackRole.accessibility;
    if (_forced.hasMatch(title)) return _TrackRole.forced;
    return _TrackRole.regular;
  }
}
