import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../app/theme/reelva_theme.dart';
import '../../../shared/widgets/glass_widgets.dart' show GlassPopupMenuItem;
import '../application/playback_session.dart';
import '../domain/playback_resource.dart';
import '../domain/playback_snapshot.dart';
import '../domain/player_engine.dart';
import '../domain/player_settings.dart';
import 'player_rule_controls.dart';
import 'player_selection_panel.dart';
import 'timeline_preview_slider.dart';

/// 格式化时长为分:秒或时:分:秒。
String formatDuration(Duration d) {
  if (d < Duration.zero) return '00:00';
  final hours = d.inHours;
  final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (hours > 0) return '$hours:$minutes:$seconds';
  return '$minutes:$seconds';
}

/// 透明悬浮播放控件；音量按需展开，窄屏将字幕、音轨和倍速收入设置面板。
class PlayerControls extends StatefulWidget {
  const PlayerControls({
    super.key,
    required this.snapshot,
    required this.engine,
    required this.isFullscreen,
    required this.onToggleFullscreen,
    this.overlay = false,
    this.onInteractionChanged,
    this.maxVolume = 100,
    this.onPickLocalSubtitle,
    this.onPickSourceSubtitle,
    this.onAdjustSubtitle,
    this.onPreviousEpisode,
    this.onNextEpisode,
    this.onReplay,
    this.onSeek,
    this.onShowPlaylist,
    this.playlistAnchorKey,
    this.onShowDanmaku,
    this.session,
    this.resource,
    this.previewEnabled = false,
  });

  final PlaybackSnapshot snapshot;
  final PlayerEngine engine;
  final bool isFullscreen;
  final VoidCallback onToggleFullscreen;
  final bool overlay;
  final ValueChanged<bool>? onInteractionChanged;
  final double maxVolume;
  final VoidCallback? onPickLocalSubtitle;
  final VoidCallback? onPickSourceSubtitle;
  final VoidCallback? onAdjustSubtitle;
  final VoidCallback? onPreviousEpisode;
  final VoidCallback? onNextEpisode;
  final VoidCallback? onReplay;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onShowPlaylist;
  final GlobalKey? playlistAnchorKey;
  final VoidCallback? onShowDanmaku;
  final PlaybackSession? session;
  final PlaybackResource? resource;
  final bool previewEnabled;

  @override
  State<PlayerControls> createState() => _PlayerControlsState();
}

class _PlayerControlsState extends State<PlayerControls> {
  double _lastNonZeroVolume = 100.0;
  double? _dragPositionMs;
  bool _draggingSeek = false;
  bool _cancelledSeek = false;
  FocusNode? _focusBeforeVolumeMenu;
  final _playlistAnchorKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    if (widget.snapshot.volume > 0) {
      _lastNonZeroVolume = widget.snapshot.volume;
    }
  }

  @override
  void didUpdateWidget(covariant PlayerControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.snapshot.volume > 0) {
      _lastNonZeroVolume = widget.snapshot.volume;
    }
    if (!identical(oldWidget.resource, widget.resource) ||
        (oldWidget.previewEnabled && !widget.previewEnabled)) {
      _cancelSeekDrag();
    }
  }

  @override
  void dispose() {
    _cancelSeekDrag();
    super.dispose();
  }

  void _cancelSeekDrag() {
    if (!_draggingSeek) return;
    _draggingSeek = false;
    _cancelledSeek = true;
    _dragPositionMs = null;
    final onInteractionChanged = widget.onInteractionChanged;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      onInteractionChanged?.call(false);
    });
  }

  void _toggleMute(PlaybackSnapshot snapshot) {
    if (snapshot.volume > 0) {
      _lastNonZeroVolume = snapshot.volume;
      widget.engine.setVolume(0);
    } else {
      widget.engine.setVolume(
        _lastNonZeroVolume > 0 ? _lastNonZeroVolume : 100.0,
      );
    }
  }

  Widget _buildPlaybackAction(
    BuildContext context,
    PlaybackSnapshot snapshot,
    PlayerEngine engine,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final style = IconButton.styleFrom(
      backgroundColor: Colors.transparent,
      foregroundColor: scheme.onSurface,
      disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.38),
      fixedSize: const Size(48, 44),
      iconSize: 26,
      padding: const EdgeInsets.all(8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ReelvaDesign.radiusSmall),
      ),
    );

    if (snapshot.status == PlaybackStatus.completed) {
      return IconButton(
        key: const Key('player_replay_button'),
        icon: const Icon(Icons.replay_rounded),
        tooltip: '重新播放',
        style: style,
        onPressed:
            widget.onReplay ??
            () async {
              await engine.seek(Duration.zero);
              await engine.play();
            },
      );
    }

    if (snapshot.status == PlaybackStatus.resolving ||
        snapshot.status == PlaybackStatus.opening) {
      return IconButton(
        key: const Key('player_play_button'),
        icon: const SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        tooltip: '正在准备',
        style: style,
        onPressed: null,
      );
    }

    if (snapshot.status == PlaybackStatus.error ||
        snapshot.status == PlaybackStatus.idle) {
      return IconButton(
        key: const Key('player_play_button'),
        icon: const Icon(Icons.play_arrow_rounded),
        tooltip: '不可播放',
        style: style,
        onPressed: null,
      );
    }

    if (snapshot.isPlaying) {
      return IconButton(
        key: const Key('player_pause_button'),
        icon: const Icon(Icons.pause_rounded),
        tooltip: '暂停',
        style: style,
        onPressed: engine.pause,
      );
    }

    return IconButton(
      key: const Key('player_play_button'),
      icon: const Icon(Icons.play_arrow_rounded),
      tooltip: '播放',
      style: style,
      onPressed: engine.play,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isOverlay = widget.overlay || widget.isFullscreen;
    return Theme(
      data: isOverlay ? ReelvaTheme.player : ReelvaTheme.light,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final controls = _buildControls(
            context,
            constraints.maxWidth <
                (widget.onShowDanmaku == null ? 700 : 800) *
                    MediaQuery.textScalerOf(context).scale(1),
          );
          return constraints.hasBoundedHeight
              ? SingleChildScrollView(child: controls)
              : controls;
        },
      ),
    );
  }

  Widget _buildControls(BuildContext context, bool compact) {
    final theme = Theme.of(context);
    final snapshot = widget.snapshot;
    final engine = widget.engine;
    final mobile =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final hasKnownDuration = snapshot.duration > Duration.zero;
    final totalDurationMs = hasKnownDuration
        ? snapshot.duration.inMilliseconds.toDouble()
        : 1.0;
    final currentPosMs = hasKnownDuration
        ? snapshot.position.inMilliseconds
              .clamp(0, snapshot.duration.inMilliseconds)
              .toDouble()
        : 0.0;
    final isSeekEnabled =
        hasKnownDuration &&
        snapshot.status != PlaybackStatus.idle &&
        snapshot.status != PlaybackStatus.error &&
        snapshot.status != PlaybackStatus.resolving &&
        snapshot.status != PlaybackStatus.opening;
    final seek = widget.onSeek ?? engine.seek;
    final displayPosMs = _dragPositionMs ?? currentPosMs;
    final displayPosText = formatDuration(
      Duration(milliseconds: displayPosMs.round()),
    );
    final totalDurText = hasKnownDuration
        ? formatDuration(snapshot.duration)
        : '--:--';

    final seekSlider = Slider(
      key: const Key('player_seek_slider'),
      value: displayPosMs.clamp(0.0, totalDurationMs),
      min: 0.0,
      max: totalDurationMs,
      secondaryTrackValue: hasKnownDuration
          ? snapshot.buffered.inMilliseconds
                .clamp(0, totalDurationMs.toInt())
                .toDouble()
          : null,
      onChangeStart: isSeekEnabled
          ? (_) {
              _draggingSeek = true;
              _cancelledSeek = false;
              widget.onInteractionChanged?.call(true);
            }
          : null,
      onChanged: isSeekEnabled
          ? (value) {
              if (!_cancelledSeek) setState(() => _dragPositionMs = value);
            }
          : null,
      onChangeEnd: isSeekEnabled
          ? (value) {
              if (_cancelledSeek) return;
              _draggingSeek = false;
              setState(() => _dragPositionMs = null);
              seek(Duration(milliseconds: value.round()));
              widget.onInteractionChanged?.call(false);
            }
          : null,
    );
    final resource = widget.resource;
    final timeline =
        resource != null &&
            !kIsWeb &&
            (defaultTargetPlatform == TargetPlatform.windows ||
                defaultTargetPlatform == TargetPlatform.android)
        ? TimelinePreviewSlider(
            key: ObjectKey(resource),
            resource: resource,
            duration: snapshot.duration,
            enabled: isSeekEnabled && widget.previewEnabled,
            dragPosition: _dragPositionMs == null
                ? null
                : Duration(milliseconds: _dragPositionMs!.round()),
            timeLabel: formatDuration,
            slider: seekSlider,
          )
        : seekSlider;
    final timeDisplay = Text(
      '$displayPosText / $totalDurText',
      key: const Key('player_time_display_text'),
      style: theme.textTheme.labelMedium?.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    final bufferDisplay = Text(
      '缓冲: ${formatDuration(snapshot.buffered)}',
      key: const Key('player_buffer_text'),
      style: theme.textTheme.labelSmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );

    final transport = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: ReelvaDesign.space4,
      children: [
        IconButton(
          key: const Key('player_previous_episode_button'),
          icon: const Icon(Icons.skip_previous_rounded),
          tooltip: '上一集',
          onPressed: widget.onPreviousEpisode,
        ),
        if (mobile)
          IconButton(
            key: const Key('player_seek_back_button'),
            icon: const Icon(Icons.replay_10_rounded),
            tooltip: '后退 10 秒',
            onPressed: isSeekEnabled
                ? () {
                    final target =
                        snapshot.position - const Duration(seconds: 10);
                    seek(target < Duration.zero ? Duration.zero : target);
                  }
                : null,
          ),
        _buildPlaybackAction(context, snapshot, engine),
        if (mobile)
          IconButton(
            key: const Key('player_seek_forward_button'),
            icon: const Icon(Icons.forward_10_rounded),
            tooltip: '快进 10 秒',
            onPressed: isSeekEnabled
                ? () {
                    final target =
                        snapshot.position + const Duration(seconds: 10);
                    seek(
                      target > snapshot.duration ? snapshot.duration : target,
                    );
                  }
                : null,
          ),
        IconButton(
          key: const Key('player_next_episode_button'),
          icon: const Icon(Icons.skip_next_rounded),
          tooltip: '下一集',
          onPressed: widget.onNextEpisode,
        ),
      ],
    );
    final volume = _buildVolumeMenu(context, snapshot);
    final fullscreen = IconButton(
      key: const Key('player_fullscreen_button'),
      icon: Icon(
        widget.isFullscreen
            ? Icons.fullscreen_exit_rounded
            : Icons.fullscreen_rounded,
      ),
      tooltip: widget.isFullscreen ? '退出全屏' : '全屏',
      onPressed: widget.onToggleFullscreen,
    );
    final playlist = KeyedSubtree(
      key: widget.playlistAnchorKey ?? _playlistAnchorKey,
      child: IconButton(
        key: const Key('player_playlist_button'),
        onPressed: widget.onShowPlaylist,
        icon: const Icon(Icons.playlist_play_rounded),
        tooltip: '播放列表',
      ),
    );
    final more = IconButton(
      key: const Key('player_more_button'),
      icon: const Icon(Icons.more_horiz_rounded),
      tooltip: '播放设置',
      onPressed: () async {
        final onInteractionChanged = widget.onInteractionChanged;
        onInteractionChanged?.call(true);
        try {
          await showModalBottomSheet<void>(
            context: context,
            backgroundColor: theme.colorScheme.surface,
            showDragHandle: true,
            builder: (context) => Theme(
              data: theme,
              child: SafeArea(
                top: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  child: StreamBuilder<PlaybackSnapshot>(
                    stream: engine.snapshots,
                    initialData: engine.snapshot,
                    builder: (context, state) => _buildSettings(
                      context,
                      state.data ?? snapshot,
                      inBottomSheet: true,
                    ),
                  ),
                ),
              ),
            ),
          );
        } finally {
          onInteractionChanged?.call(false);
        }
      },
    );

    return IconButtonTheme(
      data: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: theme.colorScheme.onSurface,
          minimumSize: const Size(40, 40),
          padding: const EdgeInsets.all(8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          iconSize: 24,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(ReelvaDesign.radiusSmall),
          ),
        ),
      ),
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          trackHeight: 3,
          activeTrackColor: theme.colorScheme.primary,
          inactiveTrackColor: theme.colorScheme.onSurface.withValues(
            alpha: 0.16,
          ),
          secondaryActiveTrackColor: theme.colorScheme.primary.withValues(
            alpha: 0.32,
          ),
          thumbColor: theme.colorScheme.primary,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (snapshot.progressErrorMessage?.isNotEmpty ?? false)
                Padding(
                  key: const Key('player_progress_error_banner'),
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    snapshot.progressErrorMessage!,
                    key: const Key('player_progress_error_text'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              if (compact) ...[
                SizedBox(height: 32, child: timeline),
                timeDisplay,
              ] else
                Row(
                  children: [
                    Expanded(child: timeline),
                    timeDisplay,
                    const SizedBox(width: 16),
                    bufferDisplay,
                  ],
                ),
              if (compact) ...[
                Center(child: transport),
                Wrap(
                  alignment: WrapAlignment.end,
                  children: [
                    more,
                    if (!mobile) volume,
                    if (!mobile) fullscreen,
                    playlist,
                  ],
                ),
              ] else
                Stack(
                  alignment: Alignment.center,
                  children: [
                    Row(
                      children: [
                        const Spacer(),
                        SizedBox(width: mobile ? 224 : 136),
                        Expanded(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              _buildSettings(context, snapshot),
                              if (!mobile) volume,
                              if (!mobile) fullscreen,
                              playlist,
                            ],
                          ),
                        ),
                      ],
                    ),
                    transport,
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVolumeMenu(BuildContext context, PlaybackSnapshot snapshot) {
    const panelWidth = 280.0;
    final theme = Theme.of(context);
    final engine = widget.engine;
    return MenuAnchor(
      alignmentOffset: const Offset(-panelWidth, 8),
      style: const MenuStyle(
        alignment: Alignment.bottomRight,
        padding: WidgetStatePropertyAll(EdgeInsets.all(8)),
      ),
      consumeOutsideTap: true,
      onOpen: () {
        _focusBeforeVolumeMenu = FocusManager.instance.primaryFocus;
        widget.onInteractionChanged?.call(true);
      },
      onClose: () {
        _focusBeforeVolumeMenu?.requestFocus();
        _focusBeforeVolumeMenu = null;
        widget.onInteractionChanged?.call(false);
      },
      menuChildren: [
        StreamBuilder<PlaybackSnapshot>(
          stream: engine.snapshots,
          initialData: snapshot,
          builder: (context, state) {
            final current = state.data ?? snapshot;
            final isMuted = current.volume == 0;
            return SizedBox(
              key: const Key('player_volume_panel'),
              width: panelWidth - 16,
              child: Row(
                children: [
                  IconButton(
                    key: const Key('player_mute_button'),
                    tooltip: isMuted ? '取消静音' : '静音',
                    icon: Icon(
                      isMuted
                          ? Icons.volume_up_rounded
                          : Icons.volume_off_rounded,
                    ),
                    onPressed: () => _toggleMute(current),
                  ),
                  Expanded(
                    child: Slider(
                      key: const Key('player_volume_slider'),
                      autofocus: true,
                      value: current.volume.clamp(0.0, widget.maxVolume),
                      max: widget.maxVolume,
                      onChanged: (volume) {
                        if (volume > 0) _lastNonZeroVolume = volume;
                        engine.setVolume(volume);
                      },
                    ),
                  ),
                  Text(
                    '${current.volume.round()}%',
                    key: const Key('player_volume_text'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
      builder: (context, controller, child) => IconButton(
        key: const Key('player_volume_button'),
        icon: Icon(
          snapshot.volume == 0
              ? Icons.volume_off_rounded
              : Icons.volume_up_rounded,
        ),
        tooltip: '音量',
        onPressed: () {
          if (controller.isOpen) {
            controller.close();
          } else {
            controller.open();
          }
        },
      ),
    );
  }

  Widget _buildSettings(
    BuildContext context,
    PlaybackSnapshot snapshot, {
    bool inBottomSheet = false,
  }) {
    final rules = widget.session?.rules;
    return rules == null
        ? _buildSettingsContent(context, snapshot, inBottomSheet)
        : ListenableBuilder(
            listenable: rules,
            builder: (context, _) =>
                _buildSettingsContent(context, snapshot, inBottomSheet),
          );
  }

  Widget _buildSettingsContent(
    BuildContext context,
    PlaybackSnapshot snapshot,
    bool inBottomSheet,
  ) {
    final theme = Theme.of(context);
    final engine = widget.engine;
    final resource = widget.resource;
    final session = widget.session;
    final adjustSubtitle = widget.onAdjustSubtitle;
    final subtitleRules = resource != null && session != null
        ? playerTrackRuleActions(
            context,
            session: session,
            resource: resource,
            audio: false,
          )
        : const <String, (String, Future<void> Function())>{};
    final audioRules = resource != null && session != null
        ? playerTrackRuleActions(
            context,
            session: session,
            resource: resource,
            audio: true,
          )
        : const <String, (String, Future<void> Function())>{};
    final canOpenSkipRules =
        resource != null && session?.rules?.supportsSeasonFor(resource) == true;
    Future<void> openSkipRules() async {
      if (inBottomSheet) Navigator.pop(context);
      final onInteractionChanged = widget.onInteractionChanged;
      onInteractionChanged?.call(true);
      try {
        await showPlayerSkipRules(
          this.context,
          session: session!,
          resource: resource!,
        );
      } finally {
        onInteractionChanged?.call(false);
      }
    }

    return Wrap(
      spacing: ReelvaDesign.space4,
      runSpacing: ReelvaDesign.space4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (widget.onShowDanmaku != null)
          IconButton(
            key: const Key('player_danmaku_button'),
            tooltip: '弹幕设置',
            icon: const Icon(Icons.tune_rounded),
            onPressed: widget.onShowDanmaku,
          ),
        _buildTrackMenu(
          context,
          menuKey: const Key('player_subtitle_track_button'),
          panelKey: const Key('player_subtitle_panel'),
          icon: Icons.subtitles_rounded,
          tooltip: '字幕',
          tracks: snapshot.subtitleTracks,
          selectedId: snapshot.subtitleTrackId,
          onSelected: engine.setSubtitleTrack,
          extraActions: {
            ...subtitleRules,
            if (widget.onPickLocalSubtitle != null)
              '__local_subtitle': ('选择本地字幕', widget.onPickLocalSubtitle!),
            if (widget.onPickSourceSubtitle != null)
              '__source_subtitle': (
                resource?.isOffline == true ? '选择已下载字幕' : '选择媒体源字幕',
                widget.onPickSourceSubtitle!,
              ),
            if (adjustSubtitle != null)
              '__adjust_subtitle': (
                '字幕校准',
                () {
                  if (inBottomSheet &&
                      context.mounted &&
                      ModalRoute.of(context)?.isCurrent == true) {
                    Navigator.pop(context);
                  }
                  adjustSubtitle();
                },
              ),
          },
        ),
        _buildTrackMenu(
          context,
          menuKey: const Key('player_audio_track_button'),
          panelKey: const Key('player_audio_panel'),
          icon: Icons.audiotrack_rounded,
          tooltip: '音频',
          tracks: snapshot.audioTracks,
          selectedId: snapshot.audioTrackId,
          onSelected: engine.setAudioTrack,
          extraActions: audioRules,
        ),
        if (canOpenSkipRules)
          if (inBottomSheet)
            TextButton.icon(
              key: const Key('player_skip_rules_button'),
              icon: const Icon(Icons.skip_next_rounded),
              label: const Text('片头片尾规则'),
              onPressed: openSkipRules,
            )
          else
            IconButton(
              key: const Key('player_skip_rules_button'),
              tooltip: '片头片尾规则',
              icon: const Icon(Icons.skip_next_rounded),
              onPressed: openSkipRules,
            ),
        PopupMenuButton<double>(
          key: const Key('player_rate_button'),
          tooltip: '播放倍速',
          onOpened: () => widget.onInteractionChanged?.call(true),
          onCanceled: () => widget.onInteractionChanged?.call(false),
          onSelected: (rate) {
            widget.onInteractionChanged?.call(false);
            engine.setRate(rate);
          },
          itemBuilder: (context) => PlayerSettings.playbackRates
              .map(
                (rate) => GlassPopupMenuItem<double>(
                  value: rate,
                  selected: rate == snapshot.rate,
                  child: Text('${rate}x'),
                ),
              )
              .toList(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
            child: Text(
              '${snapshot.rate}x',
              key: const Key('player_rate_text'),
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTrackMenu(
    BuildContext context, {
    required Key menuKey,
    required Key panelKey,
    required IconData icon,
    required String tooltip,
    required List<PlaybackTrack> tracks,
    required String? selectedId,
    required ValueChanged<String> onSelected,
    Map<String, (String, VoidCallback)> extraActions = const {},
  }) {
    return IconButton(
      key: menuKey,
      tooltip: tooltip,
      icon: Icon(icon),
      iconSize: 24,
      onPressed: tracks.isEmpty && extraActions.isEmpty
          ? null
          : () async {
              final onInteractionChanged = widget.onInteractionChanged;
              onInteractionChanged?.call(true);
              String? selected;
              try {
                selected = await showDialog<String>(
                  context: context,
                  useSafeArea: false,
                  builder: (context) => PlayerSelectionPanel(
                    anchorKey: widget.playlistAnchorKey ?? _playlistAnchorKey,
                    panelKey: panelKey,
                    title: tooltip,
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      children: [
                        for (final track in tracks)
                          ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                ReelvaDesign.radiusSmall,
                              ),
                            ),
                            selected: track.id == selectedId,
                            leading: Icon(icon),
                            title: Text(
                              track.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: track.id == selectedId
                                ? const Icon(Icons.check_rounded, size: 20)
                                : null,
                            onTap: () => Navigator.pop(context, track.id),
                          ),
                        if (tracks.isNotEmpty && extraActions.isNotEmpty)
                          const Divider(),
                        for (final entry in extraActions.entries)
                          ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                ReelvaDesign.radiusSmall,
                              ),
                            ),
                            title: Text(entry.value.$1),
                            onTap: () => Navigator.pop(context, entry.key),
                          ),
                      ],
                    ),
                  ),
                );
              } finally {
                onInteractionChanged?.call(false);
              }
              if (!mounted || selected == null) return;
              final action = extraActions[selected];
              if (action != null) {
                action.$2();
              } else {
                onSelected(selected);
              }
            },
    );
  }
}
