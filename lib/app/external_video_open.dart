import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:reelva/features/player/domain/playback_resource.dart';
import 'package:reelva/features/player/infrastructure/media_file_picker.dart';
import 'package:reelva/features/player/infrastructure/strm_playback.dart';

class ExternalVideoOpen {
  const ExternalVideoOpen(this.arguments);

  final List<String> arguments;
  static const _channel = EventChannel('reelva/external_video');

  Stream<PlaybackResource> get requests async* {
    if (kIsWeb) return;
    final platform = defaultTargetPlatform;
    if (platform != TargetPlatform.windows &&
        platform != TargetPlatform.android) {
      return;
    }

    if (platform == TargetPlatform.windows && arguments.length == 1) {
      final resource = await _windowsResource(arguments.single);
      if (resource != null) yield resource;
    }
    await for (final Object? event in _channel.receiveBroadcastStream()) {
      final resource = platform == TargetPlatform.windows
          ? await _windowsResource(event)
          : _androidResource(event);
      if (resource != null) yield resource;
    }
  }

  static Future<PlaybackResource?> _windowsResource(Object? event) async {
    if (event is! String || !p.windows.isAbsolute(event)) return null;
    final extension = p.windows.extension(event).toLowerCase();
    if (extension.isEmpty ||
        !MediaFilePicker.videoExtensions.contains(extension.substring(1))) {
      return null;
    }
    try {
      if (!await FileSystemEntity.isFile(event)) return null;
      return MediaFilePicker.windowsVideoResource(event);
    } on FileSystemException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static PlaybackResource? _androidResource(Object? event) {
    if (event case {'uri': final String uriString, 'name': final String name}) {
      final uri = Uri.tryParse(uriString);
      if (uri != null && (uri.isScheme('content') || uri.isScheme('file'))) {
        return withStrmPlayback(PlaybackResource(uri: uri, displayName: name));
      }
    }
    return null;
  }
}
