import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/logging/app_logger.dart';
import '../application/playback_rules_controller.dart';
import '../application/playback_session.dart';
import '../domain/playback_chapter.dart';
import '../domain/playback_resource.dart';
import '../domain/playback_snapshot.dart';

Map<String, (String, Future<void> Function())> playerTrackRuleActions(
  BuildContext context, {
  required PlaybackSession session,
  required PlaybackResource? resource,
  required bool audio,
}) {
  final rules = session.rules;
  if (resource == null || rules == null || !rules.supportsSeasonFor(resource)) {
    return const {};
  }
  return {
    '__remember_season_track': (
      '应用到本季',
      () => _runRuleAction(
        context,
        () => rules.rememberTrack(resource, audio: audio),
        success: '已应用到本季',
      ),
    ),
    '__reset_season_track': (
      '恢复默认',
      () => _runRuleAction(
        context,
        () => rules.restoreTrack(resource, audio: audio),
        success: '已恢复全局轨道选择',
      ),
    ),
  };
}

class PlayerSkipPrompt extends StatelessWidget {
  const PlayerSkipPrompt({
    super.key,
    required this.session,
    required this.resource,
    required this.snapshot,
    required this.visible,
  });

  final PlaybackSession session;
  final PlaybackResource? resource;
  final PlaybackSnapshot snapshot;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final rules = session.rules;
    final current = resource;
    if (!visible || rules == null || current == null) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: rules,
      builder: (context, _) {
        final kind = rules.promptFor(current, snapshot);
        if (kind == null) return const SizedBox.shrink();
        return FilledButton.tonalIcon(
          key: ValueKey('player_skip_${kind.name}'),
          onPressed: () =>
              _runRuleAction(context, () => rules.skip(current, kind)),
          icon: const Icon(Icons.skip_next_rounded),
          label: Text('跳过${kind.label}'),
        );
      },
    );
  }
}

Future<void> showPlayerSkipRules(
  BuildContext context, {
  required PlaybackSession session,
  required PlaybackResource resource,
}) async {
  final rules = session.rules;
  if (rules == null || !rules.supportsSeasonFor(resource)) return;
  final wasPlaying = session.engine.snapshot.isPlaying;
  rules.setEditing(resource, true);
  try {
    if (wasPlaying) await session.engine.pause();
    if (!context.mounted || !rules.supportsSeasonFor(resource)) return;
    await showDialog<void>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: rules,
        builder: (context, _) => AlertDialog(
          title: const Text('片头片尾规则'),
          scrollable: true,
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final kind in PlaybackSkipKind.values) ...[
                  if (kind == PlaybackSkipKind.credits) const Divider(),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('自动跳过${kind.label}'),
                    value: rules.isAutomatic(kind),
                    onChanged: !rules.supportsSeasonFor(resource)
                        ? null
                        : (value) => _runRuleAction(
                            context,
                            () => rules.setAutomatic(resource, kind, value),
                          ),
                  ),
                  for (final forVersion in const [false, true])
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${forVersion ? '当前文件修正' : '本季'} · ${kind.label}',
                      ),
                      subtitle: Text(
                        _formatRange(
                          rules.savedRange(kind, forVersion: forVersion),
                        ),
                      ),
                      trailing: const Icon(Icons.arrow_right),
                      onTap: rules.supportsVersionFor(resource)
                          ? () => _editRange(
                              context,
                              rules,
                              session,
                              resource,
                              kind,
                              forVersion: forVersion,
                            )
                          : null,
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  } finally {
    rules.setEditing(resource, false);
    if (wasPlaying &&
        rules.supportsSeasonFor(resource) &&
        session.engine.snapshot.status == PlaybackStatus.paused) {
      await session.engine.play();
    }
  }
}

Future<void> _editRange(
  BuildContext context,
  PlaybackRulesController rules,
  PlaybackSession session,
  PlaybackResource resource,
  PlaybackSkipKind kind, {
  required bool forVersion,
}) async {
  final existing = rules.savedRange(kind, forVersion: forVersion);
  var start = existing?.start;
  var end = existing?.end;
  double? preview;
  final save = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => StreamBuilder<PlaybackSnapshot>(
        stream: session.engine.snapshots,
        initialData: session.engine.snapshot,
        builder: (context, event) {
          final current = event.data!;
          final available =
              rules.supportsVersionFor(resource) &&
              current.duration.inMilliseconds > 1;
          final previewMax = (current.duration.inMilliseconds - 1)
              .clamp(1, double.infinity)
              .toDouble();
          return AlertDialog(
            title: Text('${forVersion ? '当前文件' : '本季'}${kind.label}'),
            scrollable: true,
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('预览进度 ${_formatTime(current.position)}'),
                  Slider(
                    value:
                        (preview ?? current.position.inMilliseconds.toDouble())
                            .clamp(0.0, previewMax),
                    max: previewMax,
                    onChanged: available
                        ? (value) => setState(() => preview = value)
                        : null,
                    onChangeEnd: (value) {
                      unawaited(
                        session.engine.seek(
                          Duration(milliseconds: value.round()),
                        ),
                      );
                      setState(() => preview = null);
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('起点 ${_formatTime(start)}'),
                    trailing: TextButton(
                      onPressed: available
                          ? () => setState(
                              () => start = session.engine.snapshot.position,
                            )
                          : null,
                      child: const Text('用当前进度'),
                    ),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('终点 ${_formatTime(end)}'),
                    trailing: TextButton(
                      onPressed: available
                          ? () => setState(
                              () => end = session.engine.snapshot.position,
                            )
                          : null,
                      child: const Text('用当前进度'),
                    ),
                  ),
                  if (kind == PlaybackSkipKind.credits)
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: available
                            ? () => setState(() => end = current.duration)
                            : null,
                        child: const Text('终点设为片末'),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              if (existing != null)
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('清除'),
                ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed:
                    available &&
                        start != null &&
                        end != null &&
                        end!.inMilliseconds > start!.inMilliseconds &&
                        end! <= current.duration
                    ? () => Navigator.pop(context, true)
                    : null,
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    ),
  );
  if (save == null || !context.mounted) return;
  final range = save ? PlaybackSkipRange(start!, end!) : null;
  await _runRuleAction(
    context,
    () => rules.saveRange(resource, kind, range, forVersion: forVersion),
  );
}

String _formatRange(PlaybackSkipRange? value) => value == null
    ? '未设置'
    : '${_formatTime(value.start)} – ${_formatTime(value.end)}';

String _formatTime(Duration? value) {
  if (value == null) return '未设置';
  final hours = value.inHours;
  final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
  final fraction = value.inMilliseconds
      .remainder(1000)
      .toString()
      .padLeft(3, '0');
  return '${hours == 0 ? '' : '$hours:'}$minutes:$seconds.$fraction';
}

Future<void> _runRuleAction(
  BuildContext context,
  Future<void> Function() action, {
  String? success,
}) async {
  var message = success;
  try {
    await action();
  } catch (error, stack) {
    AppLogger.instance.error('播放规则操作失败', error: error, stackTrace: stack);
    message = error is PlaybackResourceException
        ? error.message
        : '无法完成播放规则操作，请重试';
  }
  if (context.mounted && message != null) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
