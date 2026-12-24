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

  VoiceWsState _state = VoiceWsState.disconnected;
  bool _stopped = false;
  int _remainingFrames = 0;
  int _activeTurnId = -1;
  int _playbackEpoch = 0;
  bool _acceptingAudio = false;
  Future<void> _resetPlayback = Future<void>.value();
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
    if (route == 'bluetooth') {
      unawaited(AudioRouteHelper.startBluetoothAudio());
    }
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
          manageBluetooth: false,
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

    _routeCheckTimer?.cancel();
    _routeCheckTimer = Timer(const Duration(milliseconds: 500), () async {
      if (!_stopped) {
        final route = await AudioRouteHelper.getCurrentRoute();
        _sendAudioRouteUpdate(route);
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

  void _checkCapture() {
    if (_stopped) return;
    final now = DateTime.now();
    final age = _lastPcmAt == null ? -1 : now.difference(_lastPcmAt!).inSeconds;
    _log('window route=$_currentAudioRoute state=$_state '
        'chunks=$_pcmChunks bytes=$_pcmBytes rms_max=${_peakRms.toStringAsFixed(5)} '
        'seconds_since_pcm=$age send_failures=$_sendFailures');
    if (diagnosticLogging) unawaited(AudioRouteHelper.logRecordingInputs());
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

      // Explicitly route communication audio to Bluetooth (if connected) before
      // opening the recorder stream.
      _currentAudioRoute = await AudioRouteHelper.startBluetoothAudio();
      if (_currentAudioRoute == 'bluetooth') {
        await Future.delayed(const Duration(milliseconds: 300));
      }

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

  // Queue resets so a late release cannot tear down a newly initialized player.
  void _queuePlaybackReset() {
    final epoch = ++_playbackEpoch;
    _acceptingAudio = false;
    _resetPlayback = _resetPlayback.catchError((Object _) {}).then((_) async {
      if (_stopped || epoch != _playbackEpoch) return;
      await _flushAudioBuffer();
    });
  }

  bool _acceptTurn(Map<String, dynamic> data) {
    final id = data['turn_id'];
    // Older servers do not send IDs; keep compatibility with them.
    if (id is! int) return true;
    if (id < _activeTurnId) {
      _log('discard_stale type=${data['type']} turn=$id active=$_activeTurnId');
      return false;
    }
    if (id > _activeTurnId) {
      _activeTurnId = id;
      _acceptingAudio = false;
      _drainTimer?.cancel();
    }
    return true;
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
      // Server sends raw PCM; the preceding 'speaking' state opens this gate.
      if (!_acceptingAudio || message.lengthInBytes.isOdd) return;
      final epoch = _playbackEpoch;
      final int16Data = Int16List.view(
        message.buffer,
        message.offsetInBytes,
        message.lengthInBytes ~/ 2,
      );
      // Wait for a prior clear_audio reset before feeding the new turn.
      unawaited(_resetPlayback.catchError((Object _) {}).then((_) async {
        if (_stopped || !_acceptingAudio || epoch != _playbackEpoch) return;
        _drainTimer?.cancel();
        _remainingFrames += int16Data.length;
        _setState(VoiceWsState.aiSpeaking);
        FlutterPcmSound.feed(PcmArrayInt16.fromList(int16Data));
        if (_stopped || epoch != _playbackEpoch) return;
        FlutterPcmSound.start();
      }));
    } else if (message is String) {
      final data = jsonDecode(message) as Map<String, dynamic>;
      if (!_acceptTurn(data)) return;
      switch (data['type']) {
        case 'state':
          final srvState = data['state'] as String?;
          if (srvState == 'listening') {
            _acceptingAudio = false;
            _transitionToListeningAfterPlayback();
          } else if (srvState == 'user_speaking') {
            _acceptingAudio = false;
            _setState(VoiceWsState.userSpeaking);
          } else if (srvState == 'thinking') {
            _acceptingAudio = false;
            _setState(VoiceWsState.thinking);
          } else if (srvState == 'speaking') {
            _acceptingAudio = true;
            _setState(VoiceWsState.aiSpeaking);
          }
          break;
        case 'speech_start':
          _setState(VoiceWsState.userSpeaking);
          break;
        case 'clear_audio':
          _queuePlaybackReset();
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
    _acceptingAudio = false;
    _playbackEpoch++;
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

    await AudioRouteHelper.stopBluetoothAudio();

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
