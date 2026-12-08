package com.offline.interpreter.audio

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import com.offline.interpreter.model.AudioRouteStatus
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * 音频路由管理：锁死“手机内置麦克风采集 + 任意已连接耳机媒体输出”（支持蓝牙 A2DP / LE Audio / 有线 / USB-C 耳机）。
 * 严禁调用 startBluetoothSco() 或 MODE_IN_COMMUNICATION，彻底避免蓝牙耳机回退 HFP 窄带通话模式。
 */
class AudioRouteManager(context: Context) {

    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private val _routeStatus = MutableStateFlow(inspectRouteStatus())
    val routeStatus: StateFlow<AudioRouteStatus> = _routeStatus.asStateFlow()

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
            refreshStatus()
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
            refreshStatus()
        }
    }

    fun startMonitoring() {
        audioManager.registerAudioDeviceCallback(deviceCallback, Handler(Looper.getMainLooper()))
        refreshStatus()
    }

    fun stopMonitoring() {
        audioManager.unregisterAudioDeviceCallback(deviceCallback)
    }

    fun refreshStatus(): AudioRouteStatus {
        val status = inspectRouteStatus()
        _routeStatus.value = status
        return status
    }

    /** 获取手机机身内置麦克风，供 AudioRecord.setPreferredDevice 强制绑定。 */
    fun findBuiltInMic(): AudioDeviceInfo? {
        val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        return inputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
    }

    /** 查找任意已连接的耳机输出设备（蓝牙 A2DP / LE Audio / 有线 3.5mm / USB-C / 助听耳机）。 */
    fun findHeadphoneOutput(): AudioDeviceInfo? {
        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        return outputs.firstOrNull { isSupportedHeadphone(it.type) }
    }

    private fun isSupportedHeadphone(type: Int): Boolean = when (type) {
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_HEARING_AID -> true
        else -> false
    }

    private fun headphoneTypeLabel(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "蓝牙耳机"
        AudioDeviceInfo.TYPE_BLE_HEADSET -> "LE Audio 耳机"
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "有线耳机"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "USB-C 耳机"
        AudioDeviceInfo.TYPE_HEARING_AID -> "助听耳机"
        else -> "耳机"
    }

    /**
     * 确保音频模式处于 NORMAL（媒体通道），并构建绑定已连接耳机的 AudioTrack。
     */
    fun createHeadphoneAudioTrack(sampleRate: Int): AudioTrack {
        if (audioManager.mode != AudioManager.MODE_NORMAL) {
            audioManager.mode = AudioManager.MODE_NORMAL
        }
        val minBuf = AudioTrack.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_FLOAT
        ).coerceAtLeast(sampleRate / 5 * 4)

        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(minBuf)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()

        findHeadphoneOutput()?.let { headphoneDev ->
            track.preferredDevice = headphoneDev
        }
        return track
    }

    private fun inspectRouteStatus(): AudioRouteStatus {
        val mic = findBuiltInMic()
        val headphone = findHeadphoneOutput()
        return AudioRouteStatus(
            builtInMicName = mic?.productName?.toString(),
            headphoneName = headphone?.productName?.toString(),
            headphoneTypeLabel = headphone?.let { headphoneTypeLabel(it.type) },
            isHeadphoneConnected = headphone != null,
            isBuiltInMicAvailable = mic != null
        )
    }
}
