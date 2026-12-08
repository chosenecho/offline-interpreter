package com.offline.interpreter.audio

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.isActive

/**
 * 16kHz 单声道 PCM 采集引擎：强制将输入路由锁死在手机内置麦克风（TYPE_BUILTIN_MIC），
 * 零音频文件落盘，所有帧仅存于内存缓冲区（PRD 4.3 隐私合规）。
 */
class AudioCaptureEngine(
    private val routeManager: AudioRouteManager,
    private val sampleRate: Int = 16000,
    private val frameSize: Int = 512 // 32ms @ 16kHz，直接对齐 Silero-VAD
) {
    @SuppressLint("MissingPermission")
    fun captureFrames(): Flow<FloatArray> = flow {
        val minBufBytes = AudioRecord.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(frameSize * 8)

        // UNPROCESSED / VOICE_RECOGNITION 避免触发系统通信模式回退到蓝牙 SCO
        val recorder = AudioRecord(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
            minBufBytes
        )

        routeManager.findBuiltInMic()?.let { builtInMic ->
            recorder.preferredDevice = builtInMic
        }

        val shortBuf = ShortArray(frameSize)
        try {
            recorder.startRecording()
            while (currentCoroutineContext().isActive) {
                val read = recorder.read(shortBuf, 0, frameSize)
                if (read > 0) {
                    val floatFrame = FloatArray(read) { i -> shortBuf[i] / 32768.0f }
                    emit(floatFrame)
                }
            }
        } finally {
            runCatching { recorder.stop() }
            recorder.release()
        }
    }.flowOn(Dispatchers.IO)
}
