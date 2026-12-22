package com.freakurl.apps.ollama

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val logTag = "VoiceCapture"
    private var diagnosticLogging = false
    private val channelName = "com.freakurl.apps.ollama/audio_route"
    private var methodChannel: MethodChannel? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)

        methodChannel?.setMethodCallHandler { call, result ->
            if (call.method == "getAudioRoute") {
                val route = detectAudioRoute()
                if (diagnosticLogging) Log.i(logTag, "route_query route=$route")
                result.success(route)
            } else if (call.method == "setDiagnosticLogging") {
                diagnosticLogging = call.arguments as? Boolean ?: false
                result.success(null)
            } else if (call.method == "logRecordingInputs") {
                if (diagnosticLogging) logRecordingInputs()
                result.success(null)
            } else if (call.method == "getRecordingInput") {
                try {
                    val recordings = (getSystemService(Context.AUDIO_SERVICE) as AudioManager)
                        .activeRecordingConfigurations
                    val recording = recordings.firstOrNull {
                        it.clientAudioSource == android.media.MediaRecorder.AudioSource.VOICE_COMMUNICATION &&
                            it.clientFormat.sampleRate == 16000
                    }
                    val input = recording?.audioDevice
                    result.success(if (recording == null || input == null) null else mapOf(
                        "type" to input.type,
                        "name" to input.productName.toString(),
                        "silenced" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && recording.isClientSilenced)
                    ))
                } catch (error: Exception) {
                    Log.w(logTag, "recording_input_query_failed", error)
                    result.success(null)
                }
            } else {
                result.notImplemented()
            }
        }

        registerAudioDeviceListener()
    }

    private fun logRecordingInputs() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            val recordings = audioManager.activeRecordingConfigurations
            Log.i(logTag, "recordings_active count=${recordings.size} " +
                recordings.joinToString(separator = "; ") { config ->
                    val input = config.audioDevice
                    val silenced = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) config.isClientSilenced else false
                    "session=${config.clientAudioSessionId} source=${config.clientAudioSource} " +
                        "input_type=${input?.type ?: -1} input_id=${input?.id ?: -1} " +
                        "input_name=${input?.productName ?: "unknown"} " +
                        "silenced=$silenced rate=${config.clientFormat.sampleRate}"
                })
        } catch (error: Exception) {
            Log.w(logTag, "recordings_query_failed", error)
        }
    }

    private fun detectAudioRoute(): String {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        @Suppress("DEPRECATION")
        if (audioManager.isBluetoothScoOn) {
            return "bluetooth"
        }

        val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        val hasBtMic = inputs.any { device ->
            device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                device.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        }

        // This reports an available Bluetooth input, not the recorder's selected input.
        return if (hasBtMic) "bluetooth" else "phone"
    }

    private fun registerAudioDeviceListener() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audioDeviceCallback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                val route = detectAudioRoute()
                if (diagnosticLogging) Log.i(logTag, "input_devices_added types=${addedDevices?.map { it.type }} route=$route")
                methodChannel?.invokeMethod("onAudioRouteChanged", route)
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                val route = detectAudioRoute()
                if (diagnosticLogging) Log.i(logTag, "input_devices_removed types=${removedDevices?.map { it.type }} route=$route")
                methodChannel?.invokeMethod("onAudioRouteChanged", route)
            }
        }
        audioManager.registerAudioDeviceCallback(audioDeviceCallback, null)
    }

    override fun onDestroy() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audioDeviceCallback?.let { audioManager.unregisterAudioDeviceCallback(it) }
        super.onDestroy()
    }
}
