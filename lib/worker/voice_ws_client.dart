import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:record/record.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'audio_route.dart';

enum VoiceWsState {
  connecting,
  listening,
  userSpeaking,
  thinking,
  aiSpeaking,
  disconnected,
}

class VoiceWsClient {
  final String wsUrl;
  final String? model;
  final String voice;
  final List<dynamic> initialHistory;
  final void Function(VoiceWsState state)? onStateChanged;
  final void Function(String role, String text)? onTranscript;
  final void Function(String error)? onError;

  WebSocketChannel? _channel;
  final AudioRecorder _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _drainTimer;
  Timer? _routeCheckTimer;

  VoiceWsState _state = VoiceWsState.disconnected;
  bool _stopped = false;
  int _remainingFrames = 0;
  String _currentAudioRoute = 'phone';

  VoiceWsClient({
    required this.wsUrl,
    this.model,
    this.voice = 'af_heart',
    this.initialHistory = const [],
    this.onStateChanged,
    this.onTranscript,
    this.onError,
  });

  VoiceWsState get state => _state;
  String get audioRoute => _currentAudioRoute;

  void _setState(VoiceWsState next) {
    if (_state == next || _stopped) return;
    _state = next;
    onStateChanged?.call(next);
  }

  void _sendAudioRouteUpdate(String route) {
    if (_stopped || _channel == null || route == _currentAudioRoute) return;
    _currentAudioRoute = route;
    _channel!.sink.add(jsonEncode({
      'type': 'config',
      'audio_route': route,
    }));
  }

  Future<void> _initPcm() async {
    await FlutterPcmSound.setup(sampleRate: 24000, channelCount: 1);
    await FlutterPcmSound.setFeedThreshold(2400);
    FlutterPcmSound.setFeedCallback((int remainingFrames) {
      _remainingFrames = remainingFrames;
      if (remainingFrames <= 0 && _state == VoiceWsState.aiSpeaking) {
        _setState(VoiceWsState.listening);
      }
    });
  }

  Future<void> _startMicStream() async {
    await _micSub?.cancel();
    if (await _recorder.isRecording()) {
      await _recorder.stop();
    }

    final micStream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
        autoGain: true,
        androidConfig: AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceCommunication,
          manageBluetooth: true,
        ),
      ),
    );

    _micSub = micStream.listen((Uint8List pcmBytes) {
      if (!_stopped && _channel != null) {
        _channel!.sink.add(pcmBytes);
      }
    });

    // Re-check route 500ms after stream starts in case manageBluetooth enabled SCO
    _routeCheckTimer?.cancel();
    _routeCheckTimer = Timer(const Duration(milliseconds: 500), () async {
      if (!_stopped) {
        final route = await AudioRouteHelper.getCurrentRoute();
        _sendAudioRouteUpdate(route);
      }
    });
  }

  Future<void> start() async {
    _stopped = false;
    _setState(VoiceWsState.connecting);

    try {
      await _initPcm();

      _currentAudioRoute = await AudioRouteHelper.getCurrentRoute();

      _channel = WebSocketChannel.connect(Uri.parse(wsUrl));
      await _channel!.ready;

      _channel!.sink.add(jsonEncode({
        'type': 'config',
        if (model != null) 'model': model,
        'voice': voice,
        'audio_route': _currentAudioRoute,
        'history': initialHistory,
      }));

      AudioRouteHelper.listenForRouteChanges((newRoute) {
        _sendAudioRouteUpdate(newRoute);
      });

      _wsSub = _channel!.stream.listen(
        _handleServerMessage,
        onDone: () {
          if (!_stopped) stop();
        },
        onError: (err) {
          debugPrint('VoiceWsClient stream error: $err');
          onError?.call(err.toString());
          if (!_stopped) stop();
        },
      );

      if (!await _recorder.hasPermission()) {
        onError?.call('Microphone permission denied');
        await stop();
        return;
      }

      await _startMicStream();
      _setState(VoiceWsState.listening);
    } catch (e) {
      debugPrint('VoiceWsClient start failed: $e');
      onError?.call(e.toString());
      await stop();
    }
  }

  Future<void> _flushAudioBuffer() async {
    _drainTimer?.cancel();
    _remainingFrames = 0;
    try {
      await FlutterPcmSound.release();
      if (!_stopped) {
        await _initPcm();
      }
    } catch (_) {}
  }

  void _transitionToListeningAfterPlayback() {
    _drainTimer?.cancel();
    if (_remainingFrames <= 0) {
      _setState(VoiceWsState.listening);
      return;
    }
    // Wait until buffered 24kHz PCM finishes playing, then return to listening
    final waitMs = ((_remainingFrames / 24000.0) * 1000).round().clamp(150, 4000);
    _drainTimer = Timer(Duration(milliseconds: waitMs), () {
      if (!_stopped && _state == VoiceWsState.aiSpeaking) {
        _remainingFrames = 0;
        _setState(VoiceWsState.listening);
      }
    });
  }

  void _handleServerMessage(dynamic message) {
    if (_stopped) return;

    if (message is Uint8List) {
      _drainTimer?.cancel();
      _setState(VoiceWsState.aiSpeaking);
      final int16Data = Int16List.view(
        message.buffer,
        message.offsetInBytes,
        message.lengthInBytes ~/ 2,
      );
      _remainingFrames += int16Data.length;
      FlutterPcmSound.feed(PcmArrayInt16.fromList(int16Data));
      FlutterPcmSound.start();
    } else if (message is String) {
      final data = jsonDecode(message) as Map<String, dynamic>;
      switch (data['type']) {
        case 'state':
          final srvState = data['state'] as String?;
          if (srvState == 'listening') {
            _transitionToListeningAfterPlayback();
          } else if (srvState == 'user_speaking') {
            _setState(VoiceWsState.userSpeaking);
          } else if (srvState == 'thinking') {
            _setState(VoiceWsState.thinking);
          } else if (srvState == 'speaking') {
            _setState(VoiceWsState.aiSpeaking);
          }
          break;
        case 'speech_start':
          _setState(VoiceWsState.userSpeaking);
          break;
        case 'clear_audio':
          unawaited(_flushAudioBuffer());
          _setState(VoiceWsState.userSpeaking);
          break;
        case 'transcript':
          onTranscript?.call(
            data['role'] as String,
            data['text'] as String,
          );
          break;
        case 'error':
          onError?.call((data['message'] ?? 'Unknown voice server error').toString());
          break;
      }
    }
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _drainTimer?.cancel();
    _routeCheckTimer?.cancel();
    _state = VoiceWsState.disconnected;
    AudioRouteHelper.dispose();

    try {
      await _micSub?.cancel();
      await _recorder.stop();
      await _recorder.dispose();
    } catch (_) {}

    try {
      await _wsSub?.cancel();
      await _channel?.sink.close();
    } catch (_) {}

    try {
      await FlutterPcmSound.release();
    } catch (_) {}

    onStateChanged?.call(VoiceWsState.disconnected);
  }
}
