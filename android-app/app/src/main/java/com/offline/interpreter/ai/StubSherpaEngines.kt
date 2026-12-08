package com.offline.interpreter.ai

import com.offline.interpreter.model.AsrResult
import com.offline.interpreter.model.Language
import kotlin.math.sqrt

/**
 * Phase 0 可直接编译运行的默认本地引擎适配层：
 * - 内置简易能量 VAD（按 PRD 静音 >= 800ms / 最长 15s 切句），待放入 sherpa-onnx AAR 后替换为 Silero-VAD / SenseVoice / CAM++ / Kokoro 真实实现。
 */
class EnergyFallbackVadEngine(
    private val sampleRate: Int = 16000,
    private val minSilenceMs: Int = 800,
    private val maxSpeechMs: Int = 15_000,
    private val rmsThreshold: Float = 0.015f
) : VadEngine {

    private val buffer = ArrayList<Float>(sampleRate * 4)
    private var inSpeech = false
    private var silenceSamples = 0
    private val minSilenceSamples = sampleRate * minSilenceMs / 1000
    private val maxSpeechSamples = sampleRate * maxSpeechMs / 1000

    override fun acceptFrame(frame: FloatArray): List<FloatArray> {
        var energy = 0.0
        for (v in frame) energy += v * v
        val rms = sqrt(energy / frame.size.coerceAtLeast(1)).toFloat()

        val ready = mutableListOf<FloatArray>()
        if (rms >= rmsThreshold) {
            inSpeech = true
            silenceSamples = 0
            for (v in frame) buffer.add(v)
        } else if (inSpeech) {
            for (v in frame) buffer.add(v)
            silenceSamples += frame.size
            if (silenceSamples >= minSilenceSamples) {
                emitBuffer(ready)
            }
        }

        if (inSpeech && buffer.size >= maxSpeechSamples) {
            emitBuffer(ready)
        }
        return ready
    }

    override fun flush(): List<FloatArray> {
        val ready = mutableListOf<FloatArray>()
        if (buffer.isNotEmpty()) emitBuffer(ready)
        return ready
    }

    private fun emitBuffer(out: MutableList<FloatArray>) {
        if (buffer.size >= sampleRate * 4 / 10) { // >= 400ms
            out.add(buffer.toFloatArray())
        }
        buffer.clear()
        inSpeech = false
        silenceSamples = 0
    }

    override fun close() {
        buffer.clear()
    }
}

class StubAsrEngine : AsrEngine {
    override fun recognize(samples: FloatArray, sampleRate: Int): AsrResult {
        // 接入 sherpa-onnx AAR 后替换为 OfflineRecognizer.fromSenseVoice(...)
        val sec = "%.1f".format(samples.size / sampleRate.toFloat())
        return AsrResult(
            text = "Sample captured sentence (${sec}s) — replace with SenseVoice-Small AAR",
            detectedLang = "en"
        )
    }

    override fun close() = Unit
}

class StubSpeakerEngine : SpeakerEmbeddingEngine {
    override fun extract(samples: FloatArray, sampleRate: Int): FloatArray? {
        // 接入 sherpa-onnx AAR 后替换为 SpeakerEmbeddingExtractor (CAM++)
        if (samples.size < sampleRate / 2) return null
        return FloatArray(192) { i -> ((i % 7) - 3) * 0.1f }
    }

    override fun close() = Unit
}

class StubTtsEngine : TtsEngine {
    override fun synthesize(
        text: String,
        targetLang: Language,
        preferFallback: Boolean,
        speed: Float
    ): SynthesizedAudio? {
        return null
    }

    override fun close() = Unit
}
