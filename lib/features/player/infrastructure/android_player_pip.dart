import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum AndroidPipWindow { normal, entering, active, returning }

typedef AndroidPipState = ({
  bool supported,
  bool allowed,
  AndroidPipWindow window,
});

class AndroidPlayerPip {
  const AndroidPlayerPip();

  static const _channel = MethodChannel('reelva/player_pip');
  static const AndroidPipState unavailable = (
    supported: false,
    allowed: false,
    window: AndroidPipWindow.normal,
  );

  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static AndroidPipState stateFrom(Map<Object?, Object?> args) => (
    supported: args['supported'] == true,
    allowed: args['allowed'] == true,
    window: switch (args['window']) {
      'entering' => AndroidPipWindow.entering,
      'active' => AndroidPipWindow.active,
      'returning' => AndroidPipWindow.returning,
      _ => AndroidPipWindow.normal,
    },
  );

  Future<AndroidPipState> status() async {
    if (!isAndroid) return unavailable;
    try {
      final result = await _channel.invokeMapMethod<Object?, Object?>('status');
      return result == null ? unavailable : stateFrom(result);
    } on MissingPluginException {
      return unavailable;
    } on PlatformException {
      return unavailable;
    }
  }

  void listen(void Function(String, Map<Object?, Object?>)? listener) {
    _channel.setMethodCallHandler(
      listener == null
          ? null
          : (call) async {
              listener(call.method, call.arguments as Map<Object?, Object?>);
            },
    );
  }

  Future<void> configure({
    required bool available,
    required bool autoEnter,
    required bool playing,
    required int width,
    required int height,
    required Rect? bounds,
  }) => _channel.invokeMethod<void>('configure', {
    'available': available,
    'autoEnter': autoEnter,
    'playing': playing,
    'width': width,
    'height': height,
    if (bounds != null)
      'bounds': [
        bounds.left.round(),
        bounds.top.round(),
        bounds.right.round(),
        bounds.bottom.round(),
      ],
  });

  Future<bool> enter() async =>
      await _channel.invokeMethod<bool>('enter') ?? false;

  Future<void> openSettings() => _channel.invokeMethod<void>('settings');
}
