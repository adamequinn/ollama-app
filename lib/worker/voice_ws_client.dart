import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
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
  final bool diagnosticLogging;

  WebSocketChannel? _channel;
  final AudioRecorder _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _drainTimer;
  Timer? _routeCheckTimer;
  Timer? _captureTimer;
  DateTime? _lastPcmAt;
  int _pcmChunks = 0;
  int _pcmBytes = 0;
  int _sendFailures = 0;
  double _peakRms = 0;
  int _restartAttempts = 0;
  bool _restartingMic = false;
  int _micGeneration = 0;
  int _badCaptureWindows = 0;
  bool _windowHasNonzeroSample = false;
  bool _managedBluetooth = false;
  bool _checkingInput = false;
  int _phoneInputChecks = 0;
  bool _phoneFallbackReported = false;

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
    this.diagnosticLogging = false,
  });

  void _log(String message) {
    if (diagnosticLogging) debugPrint('VoiceCapture $message');
  }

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
    _log('route_changed route=$route state=$_state');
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
    final generation = ++_micGeneration;
    _badCaptureWindows = 0;
    _log('recorder_start route=$_currentAudioRoute generation=$generation');
    await _micSub?.cancel();
    _micSub = null;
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
          manageBluetooth: _managedBluetooth,
        ),
      ),
    );

    if (_stopped || generation != _micGeneration) {
      await _recorder.stop();
      return;
    }
    _lastPcmAt = DateTime.now();
    _micSub = micStream.listen((Uint8List pcmBytes) {
      if (generation != _micGeneration) return;
      _lastPcmAt = DateTime.now();
      _pcmChunks++;
      _pcmBytes += pcmBytes.length;
      // An all-zero stream with too little data can look alive to the no-frame
      // watchdog. Check for nonzero samples even when logging is disabled.
      if (!_windowHasNonzeroSample) {
        for (final byte in pcmBytes) {
          if (byte != 0) {
            _windowHasNonzeroSample = true;
            break;
          }
        }
      }
      if (diagnosticLogging && pcmBytes.length >= 2) {
        final samples = ByteData.sublistView(pcmBytes);
        double sum = 0;
        final count = pcmBytes.length ~/ 2;
        for (var i = 0; i < count; i++) {
          final sample = samples.getInt16(i * 2, Endian.little) / 32768.0;
          sum += sample * sample;
        }
        _peakRms = math.max(_peakRms, math.sqrt(sum / count));
      }
      if (!_stopped && _channel != null) {
        try {
          _channel!.sink.add(pcmBytes);
        } catch (error) {
          _sendFailures++;
          _log('send_error error=$error');
          onError?.call('Audio connection failed. Reopen voice mode.');
          unawaited(stop());
        }
      }
    }, onError: (Object error) {
      _log('recorder_error generation=$generation error=$error');
      unawaited(_recoverMic('stream_error'));
    }, onDone: () {
      _log('recorder_done generation=$generation');
      if (!_stopped && generation == _micGeneration) {
        unawaited(_recoverMic('stream_done'));
      }
    });
    _log('recorder_ready generation=$generation');

    // Re-check available devices after the recorder has started.
    _routeCheckTimer?.cancel();
    _routeCheckTimer = Timer(const Duration(milliseconds: 500), () async {
      if (!_stopped) {
        await _checkRecordingInput();
      }
    });
  }

  Future<void> _recoverMic(String reason) async {
    if (_stopped || _restartingMic) return;
    if (_restartAttempts >= 2) {
      _log('recovery_exhausted reason=$reason');
      onError?.call('Microphone stopped sending audio. Reopen voice mode.');
      await stop();
      return;
    }
    _restartingMic = true;
    _restartAttempts++;
    _log('recovery_start reason=$reason attempt=$_restartAttempts');
    try {
      await _startMicStream();
      _log('recovery_ready attempt=$_restartAttempts');
    } catch (error) {
      _log('recovery_error error=$error');
      onError?.call('Microphone restart failed. Reopen voice mode.');
      await stop();
    } finally {
      _restartingMic = false;
    }
  }

  Future<void> _checkRecordingInput() async {
    if (_stopped || _restartingMic || _checkingInput) return;
    _checkingInput = true;
    try {
      final desired = await AudioRouteHelper.getCurrentRoute();
      final input = await AudioRouteHelper.getRecordingInput();
      if (_stopped || input == null) return;
      _log('recording_input desired=$desired name=${input.name} '
          'bluetooth=${input.bluetooth} silenced=${input.silenced} '
          'manage_bluetooth=$_managedBluetooth');
      if (desired != 'bluetooth') {
        _phoneInputChecks = 0;
        _sendAudioRouteUpdate('phone');
        return;
      }
      if (input.bluetooth && !input.silenced) {
        _phoneInputChecks = 0;
        _phoneFallbackReported = false;
        _sendAudioRouteUpdate('bluetooth');
        return;
      }
      if (input.bluetooth) return; // A silenced input needs separate diagnosis.
      _phoneInputChecks++;
      _sendAudioRouteUpdate('phone');
      if (!_managedBluetooth && _phoneInputChecks >= 2) {
        _managedBluetooth = true;
        _phoneInputChecks = 0;
        _log('bluetooth_input_retry actual=${input.name}');
        _restartingMic = true;
        try {
          await _startMicStream();
        } finally {
          _restartingMic = false;
        }
      } else if (_managedBluetooth && _phoneInputChecks >= 2 &&
          !_phoneFallbackReported) {
        _phoneFallbackReported = true;
        _sendAudioRouteUpdate('phone');
        onError?.call('Bluetooth microphone unavailable; using phone microphone.');
        _log('bluetooth_input_fallback actual=${input.name}');
      }
    } catch (error) {
      _log('recording_input_check_failed error=$error');
    } finally {
      _checkingInput = false;
    }
  }

  void _checkCapture() {
    if (_stopped) return;
    final now = DateTime.now();
    final age = _lastPcmAt == null ? -1 : now.difference(_lastPcmAt!).inSeconds;
    _log('window route=$_currentAudioRoute state=$_state '
        'chunks=$_pcmChunks bytes=$_pcmBytes rms_max=${_peakRms.toStringAsFixed(5)} '
        'seconds_since_pcm=$age send_failures=$_sendFailures');
    if (diagnosticLogging) unawaited(AudioRouteHelper.logRecordingInputs());
    unawaited(_checkRecordingInput());
    // 16 kHz mono PCM16 should deliver about 160 KB in five seconds. Only
    // restart for a sustained severe shortfall *and* exact digital silence.
    final sparseSilence = _pcmBytes > 0 &&
        _pcmBytes < 40000 && !_windowHasNonzeroSample;
    if (sparseSilence) {
      _badCaptureWindows++;
      _log('sparse_silence window=$_badCaptureWindows bytes=$_pcmBytes');
    } else {
      _badCaptureWindows = 0;
      if (_pcmBytes >= 40000 || _windowHasNonzeroSample) {
        _restartAttempts = 0;
      }
    }
    _pcmChunks = 0;
    _pcmBytes = 0;
    _peakRms = 0;
    _windowHasNonzeroSample = false;
    if (age >= 8) {
      unawaited(_recoverMic('no_pcm_for_${age}s'));
    } else if (_badCaptureWindows >= 3) {
      _badCaptureWindows = 0;
      unawaited(_recoverMic('sparse_zero_pcm'));
    }
  }

  Future<void> start() async {
    _stopped = false;
    _setState(VoiceWsState.connecting);

    try {
      await _initPcm();

      await AudioRouteHelper.setDiagnosticLogging(diagnosticLogging);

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
        if (newRoute == 'phone') {
          _sendAudioRouteUpdate('phone');
        } else {
          unawaited(_checkRecordingInput());
        }
      });

      _wsSub = _channel!.stream.listen(
        _handleServerMessage,
        onDone: () {
          if (!_stopped) stop();
        },
        onError: (err) {
          _log('socket_error error=$err');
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
      _captureTimer = Timer.periodic(const Duration(seconds: 5), (_) => _checkCapture());
      _setState(VoiceWsState.listening);
    } catch (e) {
      _log('start_failed error=$e');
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
    _captureTimer?.cancel();
    _micGeneration++;
    _log('stop route=$_currentAudioRoute state=$_state');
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
