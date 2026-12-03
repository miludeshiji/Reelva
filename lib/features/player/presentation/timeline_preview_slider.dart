import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../domain/playback_resource.dart';
import '../infrastructure/timeline_preview_decoder.dart';

class TimelinePreviewSlider extends StatefulWidget {
  const TimelinePreviewSlider({
    super.key,
    required this.resource,
    required this.duration,
    required this.enabled,
    required this.dragPosition,
    required this.timeLabel,
    required this.slider,
  });

  final PlaybackResource resource;
  final Duration duration;
  final bool enabled;
  final Duration? dragPosition;
  final String Function(Duration) timeLabel;
  final Slider slider;

  @override
  State<TimelinePreviewSlider> createState() => _TimelinePreviewSliderState();
}

class _TimelinePreviewSliderState extends State<TimelinePreviewSlider> {
  static const _bucketMs = 1000;
  static const _cacheSize = 24;

  final _link = LayerLink();
  final _overlay = OverlayPortalController()..show();
  final _cache = <int, MemoryImage>{};
  TimelinePreviewDecoder? _decoder;
  Timer? _debounce;
  Duration? _position;
  int? _bucket;
  Offset? _hover;
  bool _pending = false;
  bool _decoding = false;

  bool get _useHover => defaultTargetPlatform == TargetPlatform.windows;

  @override
  void didUpdateWidget(covariant TimelinePreviewSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) {
      _hover = null;
      _updateTarget(null);
      if (oldWidget.enabled) _clearFrames();
    } else if (oldWidget.dragPosition != widget.dragPosition) {
      _updateTarget(widget.dragPosition ?? _hoverPosition());
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _clearFrames();
    super.dispose();
  }

  void _clearFrames() {
    final decoder = _decoder;
    _decoder = null;
    _decoding = false;
    unawaited(decoder?.close());
    for (final image in _cache.values) {
      unawaited(image.evict());
    }
    _cache.clear();
  }

  Rect _trackRect(RenderBox box, BuildContext context) {
    final theme = SliderTheme.of(context);
    return (theme.trackShape ?? const RoundedRectSliderTrackShape())
        .getPreferredRect(
          parentBox: box,
          sliderTheme: theme,
          isEnabled: widget.enabled,
        );
  }

  Duration? _hoverPosition() {
    final point = _hover;
    final box = context.findRenderObject();
    if (point == null || box is! RenderBox || !box.hasSize) return null;
    final track = _trackRect(box, context);
    if (track.width <= 0) return null;
    var fraction = ((point.dx - track.left) / track.width).clamp(0.0, 1.0);
    if (Directionality.of(context) == TextDirection.rtl) {
      fraction = 1 - fraction;
    }
    return widget.duration * fraction;
  }

  void _hoverAt(PointerEvent event) {
    if (event.kind != PointerDeviceKind.mouse || !widget.enabled) return;
    setState(() {
      _hover = event.localPosition;
      _updateTarget(widget.dragPosition ?? _hoverPosition());
    });
  }

  void _updateTarget(Duration? position) {
    _position = position;
    final bucket = position == null
        ? null
        : (position.inMilliseconds / _bucketMs).round();
    if (bucket == _bucket) return;
    _bucket = bucket;
    _debounce?.cancel();
    _pending = false;
    if (bucket == null || widget.resource.isStrm) return;
    final cached = _cache.remove(bucket);
    if (cached != null) {
      _cache[bucket] = cached;
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 90), () {
      _pending = true;
      unawaited(_decodeNext());
    });
  }

  Future<void> _decodeNext() async {
    final bucket = _bucket;
    if (_decoding || !_pending || bucket == null) return;
    _pending = false;
    _decoding = true;
    final duration = widget.duration.inMilliseconds;
    final target = Duration(
      milliseconds: math.min(bucket * _bucketMs, math.max(0, duration - 100)),
    );
    final decoder = _decoder ??= TimelinePreviewDecoder(widget.resource);
    final bytes = await decoder.frameAt(
      target,
      isCurrent: () => mounted && _bucket == bucket,
    );
    if (!mounted || !identical(_decoder, decoder)) return;
    _decoding = false;
    if (_bucket == bucket && bytes != null && bytes.isNotEmpty) {
      setState(() {
        _cache[bucket] = MemoryImage(bytes);
        if (_cache.length > _cacheSize) {
          unawaited(_cache.remove(_cache.keys.first)!.evict());
        }
      });
      _pending = false;
    }
    if (_pending) unawaited(_decodeNext());
  }

  Widget _buildPreview(BuildContext context) {
    final position = _position;
    final box = this.context.findRenderObject();
    if (position == null || box is! RenderBox || !box.hasSize) {
      return const SizedBox.shrink();
    }
    final track = _trackRect(box, this.context);
    var fraction = (position.inMilliseconds / widget.duration.inMilliseconds)
        .clamp(0.0, 1.0);
    if (Directionality.of(this.context) == TextDirection.rtl) {
      fraction = 1 - fraction;
    }
    final width = math.min(160.0, box.size.width);
    final left = (track.left + track.width * fraction - width / 2).clamp(
      0.0,
      box.size.width - width,
    );
    final image = _cache[_bucket];
    return IgnorePointer(
      child: Align(
        alignment: Alignment.topLeft,
        child: CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          followerAnchor: Alignment.bottomLeft,
          offset: Offset(left, -4),
          child: SizedBox(
            width: width,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xE61B2634),
                borderRadius: BorderRadius.circular(8),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Column(
                  key: const Key('player_timeline_preview'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (image != null)
                      AspectRatio(
                        aspectRatio: 16 / 9,
                        child: Image(image: image, fit: BoxFit.contain),
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        widget.timeLabel(position),
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: Colors.white,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => CompositedTransformTarget(
    link: _link,
    child: OverlayPortal(
      controller: _overlay,
      overlayChildBuilder: _buildPreview,
      child: MouseRegion(
        onEnter: _useHover ? _hoverAt : null,
        onHover: _useHover ? _hoverAt : null,
        onExit: _useHover
            ? (_) {
                setState(() {
                  _hover = null;
                  _updateTarget(widget.dragPosition);
                });
              }
            : null,
        child: widget.slider,
      ),
    ),
  );
}
