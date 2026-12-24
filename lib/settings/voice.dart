import 'package:flutter/material.dart';
import 'package:ollama_app/worker/haptic.dart';

import '../main.dart';
import '../screen_settings.dart';

import 'package:ollama_app/l10n/gen/app_localizations.dart';
import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:permission_handler/permission_handler.dart';

class ScreenSettingsVoice extends StatefulWidget {
  const ScreenSettingsVoice({super.key});

  @override
  State<ScreenSettingsVoice> createState() => _ScreenSettingsVoiceState();
}

class _ScreenSettingsVoiceState extends State<ScreenSettingsVoice> {
  bool permissionRecord = false;

  static const Map<String, String> kokoroVoices = {
    // American English - Female
    "af_heart": "Heart (US Female, Warm)",
    "af_alloy": "Alloy (US Female)",
    "af_aoede": "Aoede (US Female)",
    "af_bella": "Bella (US Female, Clear)",
    "af_jessica": "Jessica (US Female)",
    "af_kore": "Kore (US Female)",
    "af_nicole": "Nicole (US Female, Soft)",
    "af_nova": "Nova (US Female)",
    "af_river": "River (US Female)",
    "af_sarah": "Sarah (US Female)",
    "af_sky": "Sky (US Female)",
    // American English - Male
    "am_adam": "Adam (US Male, Deep)",
    "am_echo": "Echo (US Male)",
    "am_eric": "Eric (US Male)",
    "am_fenrir": "Fenrir (US Male)",
    "am_liam": "Liam (US Male)",
    "am_michael": "Michael (US Male, Neutral)",
    "am_onyx": "Onyx (US Male)",
    "am_puck": "Puck (US Male)",
    "am_santa": "Santa (US Male)",
    // British English - Female
    "bf_alice": "Alice (UK Female)",
    "bf_emma": "Emma (UK Female)",
    "bf_isabella": "Isabella (UK Female)",
    "bf_lily": "Lily (UK Female)",
    // British English - Male
    "bm_daniel": "Daniel (UK Male)",
    "bm_fable": "Fable (UK Male)",
    "bm_george": "George (UK Male)",
    "bm_lewis": "Lewis (UK Male)",
  };

  Future<void> load() async {
    permissionRecord = await Permission.microphone.isGranted;
    voiceSupported = true;
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  Widget build(BuildContext context) {
    final savedVoice = prefs!.getString("kokoroVoice") ?? "af_heart";
    final currentVoice =
        kokoroVoices.containsKey(savedVoice) ? savedVoice : "af_heart";

    return WindowBorder(
      color: Theme.of(context).colorScheme.surface,
      child: Scaffold(
        appBar: AppBar(
          title: Badge(
            label: Text(AppLocalizations.of(context)!.settingsExperimentalBeta),
            offset: const Offset(20, -4),
            backgroundColor: Theme.of(context).colorScheme.primary,
            textColor: Theme.of(context).colorScheme.onPrimary,
            child: Text(AppLocalizations.of(context)!.settingsTitleVoice),
          ),
        ),
        body: Padding(
          padding: const EdgeInsets.only(left: 16, right: 16),
          child: ListView(
            children: [
              if (!permissionRecord)
                button(
                  AppLocalizations.of(context)!.settingsVoicePermissionNot,
                  Icons.mic_off_rounded,
                  () async {
                    selectionHaptic();
                    if (await Permission.microphone.isPermanentlyDenied) {
                      await openAppSettings();
                    }
                    permissionRecord =
                        await Permission.microphone.request().isGranted;
                    if (mounted) setState(() {});
                  },
                ),
              toggle(
                context,
                AppLocalizations.of(context)!.settingsVoiceEnable,
                (prefs!.getBool("voiceModeEnabled") ?? true),
                (value) {
                  selectionHaptic();
                  prefs!.setBool("voiceModeEnabled", value);
                  voiceSupported = true;
                  setState(() {});
                },
              ),
              toggle(
                context,
                "Voice diagnostic logging",
                prefs!.getBool("voiceDiagnosticLogging") ?? false,
                (value) {
                  selectionHaptic();
                  prefs!.setBool("voiceDiagnosticLogging", value);
                  setState(() {});
                },
              ),
              button(
                (prefs!.getString("voiceServerUrl") ?? "").isEmpty
                    ? "ws://192.168.1.121:8000/ws/voice"
                    : prefs!.getString("voiceServerUrl")!,
                Icons.podcasts_rounded,
                () async {
                  selectionHaptic();
                  final controller = TextEditingController(
                    text: (prefs!.getString("voiceServerUrl") ?? "").isEmpty
                        ? "ws://192.168.1.121:8000/ws/voice"
                        : prefs!.getString("voiceServerUrl")!,
                  );
                  await showDialog(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text("Voice Server WebSocket URL"),
                      content: TextField(
                        controller: controller,
                        decoration: const InputDecoration(
                          hintText: "ws://192.168.1.121:8000/ws/voice",
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text("Cancel"),
                        ),
                        TextButton(
                          onPressed: () {
                            prefs!.setString(
                                "voiceServerUrl", controller.text.trim());
                            Navigator.of(context).pop();
                            setState(() {});
                          },
                          child: const Text("Save"),
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                value: currentVoice,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: "TTS Voice",
                  prefixIcon: const Icon(Icons.record_voice_over_rounded),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                items: kokoroVoices.entries.map((entry) {
                  return DropdownMenuItem<String>(
                    value: entry.key,
                    child: Text(
                      entry.value,
                      overflow: TextOverflow.ellipsis,
                    ),
                  );
                }).toList(),
                onChanged: (value) {
                  if (value == null) return;
                  selectionHaptic();
                  prefs!.setString("kokoroVoice", value);
                  setState(() {});
                },
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }
}
