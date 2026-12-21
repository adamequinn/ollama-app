import 'package:flutter/material.dart';
import 'package:ollama_app/worker/haptic.dart';
import 'package:ollama_app/worker/theme.dart';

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
    "af_heart": "Heart (Female, Warm)",
    "af_bella": "Bella (Female, Clear)",
    "af_nicole": "Nicole (Female, Soft)",
    "am_adam": "Adam (Male, Deep)",
    "am_michael": "Michael (Male, Neutral)",
    "bf_emma": "Emma (British Female)",
    "bm_george": "George (British Male)",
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
    final currentVoice = prefs!.getString("kokoroVoice") ?? "af_heart";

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
              button(
                "TTS Voice: ${kokoroVoices[currentVoice] ?? currentVoice}",
                Icons.record_voice_over_rounded,
                () {
                  selectionHaptic();
                  showModalBottomSheet(
                    context: context,
                    builder: (context) => Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(16),
                      child: Wrap(
                        spacing: 8.0,
                        runSpacing: 8.0,
                        alignment: WrapAlignment.center,
                        children: kokoroVoices.entries.map((entry) {
                          final selected = currentVoice == entry.key;
                          return ChoiceChip(
                            label: Text(entry.value),
                            selected: selected,
                            selectedColor: themeDark().colorScheme.primary,
                            onSelected: (_) {
                              selectionHaptic();
                              prefs!.setString("kokoroVoice", entry.key);
                              Navigator.of(context).pop();
                              setState(() {});
                            },
                          );
                        }).toList(),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
