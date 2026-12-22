import 'dart:io';
import 'package:flutter/services.dart';

class AudioRouteHelper {
  static const MethodChannel _channel =
      MethodChannel('com.freakurl.apps.ollama/audio_route');

  static Future<void> setDiagnosticLogging(bool enabled) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setDiagnosticLogging', enabled);
    } on PlatformException {
      // Older builds do not expose this optional diagnostic method.
    }
  }

  static Future<void> logRecordingInputs() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('logRecordingInputs');
    } on PlatformException {
      // Diagnostic snapshot must never interrupt the audio stream.
    }
  }

  // Null means Android has not yet exposed this recorder's active input.
  static Future<({bool bluetooth, String name, bool silenced})?>
      getRecordingInput() async {
    if (!Platform.isAndroid) return null;
    try {
      final input = await _channel.invokeMapMethod<String, dynamic>(
        'getRecordingInput',
      );
      if (input == null) return null;
      final type = input['type'] as int?;
      return (
        bluetooth: type == 7 || type == 26, // SCO or BLE headset input
        name: (input['name'] ?? 'unknown').toString(),
        silenced: input['silenced'] == true,
      );
    } on PlatformException {
      return null;
    }
  }

  static Future<String> getCurrentRoute() async {
    if (!Platform.isAndroid) return 'phone';
    try {
      final route = await _channel.invokeMethod<String>('getAudioRoute');
      return (route == 'bluetooth') ? 'bluetooth' : 'phone';
    } on PlatformException {
      return 'phone';
    }
  }

  static void listenForRouteChanges(void Function(String route) onRouteChanged) {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onAudioRouteChanged') {
        final route = (call.arguments == 'bluetooth') ? 'bluetooth' : 'phone';
        onRouteChanged(route);
      }
    });
  }

  static void dispose() {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler(null);
  }
}
