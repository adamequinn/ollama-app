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
    private var previousAudioMode: Int? = null
    private var scoStartedLegacy = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)

        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAudioRoute" -> {
                    val route = detectAudioRoute()
                    if (diagnosticLogging) Log.i(logTag, "route_query route=$route")
                    result.success(route)
                }
                "startBluetoothAudio" -> {
                    val route = startBluetoothAudio()
                    result.success(route)
                }
                "stopBluetoothAudio" -> {
                    stopBluetoothAudio()
                    result.success(null)
                }
                "setDiagnosticLogging" -> {
                    diagnosticLogging = call.arguments as? Boolean ?: false
                    result.success(null)
                }
                "logRecordingInputs" -> {
                    if (diagnosticLogging) logRecordingInputs()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        registerAudioDeviceListener()
    }

    private fun restoreAudioMode(audioManager: AudioManager) {
        previousAudioMode?.let {
            audioManager.mode = it
            previousAudioMode = null
        }
    }

    private fun startBluetoothAudio(): String {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        if (previousAudioMode == null) {
            previousAudioMode = audioManager.mode
        }
        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = audioManager.availableCommunicationDevices
            val btDevice = devices.firstOrNull { device ->
                device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    device.type == AudioDeviceInfo.TYPE_BLE_HEADSET
            }
            if (btDevice != null) {
                val ok = audioManager.setCommunicationDevice(btDevice)
                if (diagnosticLogging) {
                    Log.i(
                        logTag,
                        "bt_comm_device ok=$ok type=${btDevice.type} id=${btDevice.id} name=${btDevice.productName}"
                    )
                }
                if (ok) {
                    "bluetooth"
                } else {
                    audioManager.clearCommunicationDevice()
                    restoreAudioMode(audioManager)
                    "phone"
                }
            } else {
                audioManager.clearCommunicationDevice()
                restoreAudioMode(audioManager)
                if (diagnosticLogging) {
                    Log.i(logTag, "bt_comm_device none_available count=${devices.size} -> normal mode")
                }
                "phone"
            }
        } else {
            val hasBtMic = hasBluetoothInput(audioManager)
            if (hasBtMic) {
                @Suppress("DEPRECATION")
                audioManager.startBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = true
                scoStartedLegacy = true
                if (diagnosticLogging) Log.i(logTag, "bt_sco_legacy started")
                "bluetooth"
            } else {
                restoreAudioMode(audioManager)
                if (diagnosticLogging) Log.i(logTag, "bt_sco_legacy none_available -> normal mode")
                "phone"
            }
        }
    }

    private fun stopBluetoothAudio() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
                if (diagnosticLogging) Log.i(logTag, "bt_comm_device cleared")
            } else if (scoStartedLegacy) {
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
                scoStartedLegacy = false
                if (diagnosticLogging) Log.i(logTag, "bt_sco_legacy stopped")
            }

            restoreAudioMode(audioManager)
        } catch (error: Exception) {
            Log.w(logTag, "bt_audio_stop_failed", error)
        }
    }

    private fun logRecordingInputs() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            val recordings = audioManager.activeRecordingConfigurations
            Log.i(
                logTag,
                "recordings_active count=${recordings.size} " +
                    recordings.joinToString(separator = "; ") { config ->
                        val input = config.audioDevice
                        val silenced =
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) config.isClientSilenced else false
                        "session=${config.clientAudioSessionId} source=${config.clientAudioSource} " +
                            "input_type=${input?.type ?: -1} input_id=${input?.id ?: -1} " +
                            "input_name=${input?.productName ?: "unknown"} " +
                            "silenced=$silenced rate=${config.clientFormat.sampleRate}"
                    }
            )
        } catch (error: Exception) {
            Log.w(logTag, "recordings_query_failed", error)
        }
    }

    private fun hasBluetoothInput(audioManager: AudioManager): Boolean {
        val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        return inputs.any { device ->
            device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    device.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        }
    }

    private fun detectAudioRoute(): String {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val active = audioManager.communicationDevice
            if (active != null &&
                (active.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    active.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
            ) {
                return "bluetooth"
            }
        }

        @Suppress("DEPRECATION")
        if (audioManager.isBluetoothScoOn) {
            return "bluetooth"
        }

        return if (hasBluetoothInput(audioManager)) "bluetooth" else "phone"
    }

    private fun registerAudioDeviceListener() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audioDeviceCallback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                val route = detectAudioRoute()
                if (diagnosticLogging) {
                    Log.i(logTag, "input_devices_added types=${addedDevices?.map { it.type }} route=$route")
                }
                methodChannel?.invokeMethod("onAudioRouteChanged", route)
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                val route = detectAudioRoute()
                if (diagnosticLogging) {
                    Log.i(logTag, "input_devices_removed types=${removedDevices?.map { it.type }} route=$route")
                }
                methodChannel?.invokeMethod("onAudioRouteChanged", route)
            }
        }
        audioManager.registerAudioDeviceCallback(audioDeviceCallback, null)
    }

    override fun onDestroy() {
        stopBluetoothAudio()
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audioDeviceCallback?.let { audioManager.unregisterAudioDeviceCallback(it) }
        super.onDestroy()
    }
}
