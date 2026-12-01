import 'package:flutter/foundation.dart';

@immutable
class PlaybackChapter {
  const PlaybackChapter({
    required this.title,
    required this.start,
    required this.end,
  });

  final String title;
  final Duration start;
  final Duration end;

  @override
  bool operator ==(Object other) =>
      other is PlaybackChapter &&
      title == other.title &&
      start == other.start &&
      end == other.end;

  @override
  int get hashCode => Object.hash(title, start, end);
}

enum PlaybackSkipKind {
  intro('片头'),
  credits('片尾');

  const PlaybackSkipKind(this.label);
  final String label;
}

@immutable
class PlaybackSkipRange {
  const PlaybackSkipRange(this.start, this.end);

  final Duration start;
  final Duration end;

  bool contains(Duration position) => position >= start && position < end;

  Map<String, dynamic> toJson() => {
    'startMs': start.inMilliseconds,
    'endMs': end.inMilliseconds,
  };

  factory PlaybackSkipRange.fromJson(Map<String, dynamic> json) {
    final start = json['startMs'] as int;
    final end = json['endMs'] as int;
    if (start < 0 || end <= start) throw const FormatException();
    final range = PlaybackSkipRange(
      Duration(milliseconds: start),
      Duration(milliseconds: end),
    );
    if (range.start.inMilliseconds != start ||
        range.end.inMilliseconds != end) {
      throw const FormatException();
    }
    return range;
  }

  @override
  bool operator ==(Object other) =>
      other is PlaybackSkipRange && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(start, end);
}

String _chapterTitle(PlaybackChapter chapter) => chapter.title
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9\u3400-\u9fff]+'), ' ')
    .trim();

bool isPostCreditsChapter(PlaybackChapter chapter) {
  final title = _chapterTitle(chapter);
  return RegExp(r'\b(post|after|mid) (end )?credits?\b|\bpostcredits\b')
          .hasMatch(title) ||
      title.contains('彩蛋') ||
      title.contains('片尾后') ||
      title.contains('片尾之后');
}

/// 只有明确、连续的同类章节才合并为一个区间。各集普通章节名无需猜测。
PlaybackSkipRange? chapterSkipRange(
  List<PlaybackChapter> chapters,
  PlaybackSkipKind kind,
) {
  final titles = switch (kind) {
    PlaybackSkipKind.intro => const {
      'op',
      'opening',
      'opening credits',
      'opening theme',
      'intro',
      '片头',
      '片头曲',
      '片头动画',
      '开场动画',
    },
    PlaybackSkipKind.credits => const {
      'ed',
      'ending',
      'ending theme',
      'credits',
      'end credits',
      'ending credits',
      'closing credits',
      '片尾',
      '片尾曲',
      '片尾字幕',
    },
  };
  PlaybackSkipRange? range;
  for (final chapter in chapters) {
    if (!titles.contains(_chapterTitle(chapter))) continue;
    if (range != null && range.end != chapter.start) return null;
    range = PlaybackSkipRange(range?.start ?? chapter.start, chapter.end);
  }
  return range;
}
