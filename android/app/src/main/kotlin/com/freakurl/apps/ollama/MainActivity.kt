package com.freakurl.apps.ollama

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "com.freakurl.apps.ollama/audio_route"
    private var methodChannel: MethodChannel? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)

        methodChannel?.setMethodCallHandler { call, result ->
            if (call.method == "getAudioRoute") {
                result.success(detectAudioRoute())
            } else {
                result.notImplemented()
            }
        }

        registerAudioDeviceListener()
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

        return if (hasBtMic) "bluetooth" else "phone"
    }

    private fun registerAudioDeviceListener() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audioDeviceCallback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                methodChannel?.invokeMethod("onAudioRouteChanged", detectAudioRoute())
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                methodChannel?.invokeMethod("onAudioRouteChanged", detectAudioRoute())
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
