import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:datetime_loop/datetime_loop.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_chat_types/flutter_chat_types.dart' as types;
import 'package:uuid/uuid.dart';

import 'package:ollama_app/l10n/gen/app_localizations.dart';

import 'main.dart';
import 'worker/haptic.dart';
import 'worker/setter.dart';
import 'worker/theme.dart';
import 'worker/voice_ws_client.dart';
import 'settings/voice.dart';

class ScreenVoice extends StatefulWidget {
  const ScreenVoice({super.key});

  @override
  State<ScreenVoice> createState() => _ScreenVoiceState();
}

class _ScreenVoiceState extends State<ScreenVoice> {
  String text = "";
  String aiText = "";

  VoiceWsClient? _wsClient;
  VoiceWsState _wsState = VoiceWsState.disconnected;
  String? _activeAssistantMsgId;

  final ScrollController scrollController = ScrollController();
  bool atScrollEnd = false;

  String _resolveVoiceWsUrl() {
    final customUrl = (prefs?.getString("voiceServerUrl") ?? "").trim();
    if (customUrl.isNotEmpty) return customUrl;
    return "ws://192.168.1.121:8000/ws/voice";
  }

  List<dynamic> _buildInitialHistory() {
    final List<dynamic> history = [];
    for (final msg in messages.reversed) {
      if (msg is types.TextMessage) {
        history.add({
          "role": msg.author == user ? "user" : "assistant",
          "content": msg.text,
        });
      }
    }
    return history;
  }

  void _ensureChatExists(String firstPrompt) {
    if (chatUuid != null) return;
    chatUuid = const Uuid().v4();
    final chats = prefs!.getStringList("chats") ?? [];
    final title = firstPrompt.length > 40
        ? "${firstPrompt.substring(0, 40)}..."
        : firstPrompt;
    chats.insert(
      0,
      jsonEncode({
        "title": title,
        "uuid": chatUuid,
        "model": model,
        "messages": jsonEncode([]),
      }),
    );
    prefs!.setStringList("chats", chats);
  }

  void _saveVoiceChatToPrefs() {
    if (chatUuid == null || prefs == null) return;
    final chats = prefs!.getStringList("chats") ?? [];
    final index = chats.indexWhere((entry) {
      try {
        return jsonDecode(entry)["uuid"] == chatUuid;
      } catch (_) {
        return false;
      }
    });
    if (index == -1) return;

    final existing = jsonDecode(chats[index]) as Map<String, dynamic>;
    final List<Map<String, dynamic>> serialized = [];
    for (final msg in messages.reversed) {
      if (msg is types.TextMessage) {
        serialized.add({
          "role": msg.author == user ? "user" : "assistant",
          "content": msg.text,
        });
      }
    }

    chats.removeAt(index);
    chats.insert(
      0,
      jsonEncode({
        "title": existing["title"],
        "uuid": chatUuid,
        "model": model,
        "messages": jsonEncode(serialized),
      }),
    );
    prefs!.setStringList("chats", chats);
    setGlobalState?.call(() {});
  }

  void _persistTranscriptToChat(String role, String chunkText) {
    if (!mounted) return;
    if (role == "user") {
      _ensureChatExists(chunkText);
      _activeAssistantMsgId = null;
      messages.insert(
        0,
        types.TextMessage(
          author: user,
          id: const Uuid().v4(),
          text: chunkText,
        ),
      );
      setState(() {
        text = chunkText;
        aiText = "";
      });
    } else {
      _ensureChatExists(chunkText);
      setState(() {
        aiText = aiText.isEmpty ? chunkText : "$aiText $chunkText";
      });

      if (_activeAssistantMsgId == null) {
        _activeAssistantMsgId = const Uuid().v4();
        messages.insert(
          0,
          types.TextMessage(
            author: assistant,
            id: _activeAssistantMsgId!,
            text: aiText,
          ),
        );
      } else {
        final idx = messages.indexWhere((m) => m.id == _activeAssistantMsgId);
        if (idx != -1) {
          messages[idx] = types.TextMessage(
            author: assistant,
            id: _activeAssistantMsgId!,
            text: aiText,
          );
        }
      }
      updateScrollState();
    }

    _saveVoiceChatToPrefs();
  }

  Future<void> _startStreamingVoice() async {
    await _wsClient?.stop();

    final client = VoiceWsClient(
      wsUrl: _resolveVoiceWsUrl(),
      model: model,
      voice: prefs?.getString("kokoroVoice") ?? "af_heart",
      diagnosticLogging: prefs?.getBool('voiceDiagnosticLogging') ?? false,
      initialHistory: _buildInitialHistory(),
      onStateChanged: (nextState) {
        if (!mounted) return;
        setState(() {
          _wsState = nextState;
        });
      },
      onTranscript: (role, transcriptText) {
        lightHaptic();
        _persistTranscriptToChat(role, transcriptText);
      },
      onError: (err) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Voice Server: $err"),
            showCloseIcon: true,
          ),
        );
      },
    );

    _wsClient = client;
    await client.start();
  }

  void updateScrollState() {
    if (!scrollController.hasClients) return;
    setState(() {
      atScrollEnd = scrollController.position.extentAfter < 8.0;
    });
  }

  Future<void> _startMicForegroundService() async {
    final micStatus = await Permission.microphone.request();
    if (!micStatus.isGranted) return;
    await Permission.notification.request();
    await Permission.bluetoothConnect.request();

    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'voice_mic_channel',
        channelName: 'Voice Conversation',
        channelDescription: 'Keeps microphone active while screen is locked',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.restartService();
    } else {
      await FlutterForegroundTask.startService(
        serviceId: 4096,
        notificationTitle: 'Ollama Voice Mode',
        notificationText: 'Microphone Active',
      );
    }
  }

  Future<void> _stopMicForegroundService() async {
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.stopService();
    }
  }

  Future<void> _initVoiceSession() async {
    await _startMicForegroundService();
    if (!mounted) return;
    if (await Permission.microphone.isGranted) {
      await _startStreamingVoice();
    }
  }

  @override
  void initState() {
    super.initState();
    scrollController.addListener(updateScrollState);
    _initVoiceSession();
  }

  @override
  void dispose() {
    _stopMicForegroundService();
    _wsClient?.stop();
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool active = _wsState != VoiceWsState.disconnected;

    final double targetScale = _wsState == VoiceWsState.userSpeaking
        ? 2.3
        : _wsState == VoiceWsState.aiSpeaking
            ? 2.0
            : _wsState == VoiceWsState.thinking
                ? 1.85
                : _wsState == VoiceWsState.listening
                    ? 1.7
                    : 1.4;

    IconData? stateIcon;
    String stateKey = "idle";
    if (_wsState == VoiceWsState.connecting) {
      stateIcon = Icons.auto_awesome_rounded;
      stateKey = "connecting";
    } else if (_wsState == VoiceWsState.thinking) {
      stateIcon = Icons.hourglass_top_rounded;
      stateKey = "thinking";
    } else if (_wsState == VoiceWsState.aiSpeaking) {
      stateIcon = Icons.volume_up_rounded;
      stateKey = "speaking";
    } else if (_wsState == VoiceWsState.listening ||
        _wsState == VoiceWsState.userSpeaking) {
      stateIcon = Icons.mic_rounded;
      stateKey = "listening";
    }

    return Theme(
      data: themeDark(),
      child: PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) return;
          _wsClient?.stop();
          _saveVoiceChatToPrefs();
          if (chatUuid != null && setGlobalState != null) {
            loadChat(chatUuid!, setGlobalState!);
          }
          settingsOpen = false;
          logoVisible = true;
        },
        child: Scaffold(
          appBar: AppBar(
            scrolledUnderElevation: 0.0,
            leading: IconButton(
              enableFeedback: false,
              onPressed: () => Navigator.of(context).pop(),
              icon: const Icon(Icons.close_rounded, color: Colors.grey),
            ),
            title: Row(
              mainAxisSize: MainAxisSize.max,
              children: [
                Expanded(
                  child: Text(
                    (model ?? AppLocalizations.of(context)!.noSelectedModel)
                        .split(":")[0],
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.fade,
                    style:
                        const TextStyle(fontFamily: "monospace", fontSize: 16),
                  ),
                ),
              ],
            ),
            actions: [
              IconButton(
                enableFeedback: false,
                onPressed: () {
                  _wsClient?.stop();
                  settingsOpen = false;
                  logoVisible = true;
                  Navigator.of(context).pushReplacement(
                    MaterialPageRoute(
                      builder: (context) => const ScreenSettingsVoice(),
                    ),
                  );
                },
                icon: const Icon(Icons.settings_rounded, color: Colors.grey),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.max,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 16, right: 16),
                    child: Center(
                      child: Text(
                        text.isEmpty
                            ? (_wsState == VoiceWsState.connecting
                                ? "Connecting to voice server..."
                                : _wsState == VoiceWsState.userSpeaking
                                    ? "Hearing you..."
                                    : _wsState == VoiceWsState.thinking
                                        ? "Thinking..."
                                        : _wsState == VoiceWsState.listening
                                            ? "Listening..."
                                            : "Tap orb to connect")
                            : text,
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.fade,
                        style: const TextStyle(
                            color: Colors.grey, fontFamily: "monospace"),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: DateTimeLoopBuilder(
                      timeUnit: TimeUnit.seconds,
                      builder: (context, dateTime, child) {
                        return SizedBox(
                          height: 96,
                          width: 96,
                          child: AnimatedScale(
                            scale: targetScale,
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeInOut,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(48),
                              onTap: () {
                                if (active) {
                                  _wsClient?.stop();
                                } else {
                                  _initVoiceSession();
                                }
                              },
                              child: CircleAvatar(
                                backgroundColor: themeDark()
                                    .colorScheme
                                    .primary
                                    .withAlpha(active ? 255 : 200),
                                child: AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 200),
                                  child: stateIcon != null
                                      ? Icon(
                                          stateIcon,
                                          color: themeDark()
                                              .colorScheme
                                              .secondary,
                                          key: ValueKey(stateKey),
                                        )
                                      : null,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                Expanded(
                  child: Stack(
                    children: [
                      ShaderMask(
                        shaderCallback: (Rect bounds) {
                          return LinearGradient(
                            begin: Alignment.bottomCenter,
                            end: Alignment.topCenter,
                            colors: const [Colors.transparent, Colors.black],
                            stops: [0.0, atScrollEnd ? 0.0 : 0.1],
                          ).createShader(bounds);
                        },
                        blendMode: BlendMode.dstIn,
                        child: SingleChildScrollView(
                          controller: scrollController,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 16, right: 16),
                            child: Center(
                              child: Text(
                                aiText.isEmpty &&
                                        _wsState == VoiceWsState.thinking
                                    ? "Thinking..."
                                    : aiText,
                                textAlign: TextAlign.center,
                                overflow: TextOverflow.fade,
                                style: TextStyle(
                                  fontFamily: "monospace",
                                  color: aiText.isEmpty &&
                                          _wsState == VoiceWsState.thinking
                                      ? Colors.grey
                                      : null,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (!atScrollEnd)
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: IconButton(
                            icon: const Icon(Icons.arrow_downward_rounded,
                                color: Colors.grey),
                            onPressed: () {
                              scrollController.animateTo(
                                scrollController.position.maxScrollExtent,
                                duration: const Duration(milliseconds: 500),
                                curve: Curves.easeInOut,
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
