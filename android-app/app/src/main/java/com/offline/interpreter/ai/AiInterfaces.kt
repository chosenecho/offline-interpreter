package com.offline.interpreter.ai

import com.offline.interpreter.model.AsrResult
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.TranslationStats

interface VadEngine : AutoCloseable {
    /** 送入 16kHz float 帧，若检测到完整句子（静音>=800ms 或 达到15s上限）则返回整句波形列表。 */
    fun acceptFrame(frame: FloatArray): List<FloatArray>
    fun flush(): List<FloatArray>
}

interface AsrEngine : AutoCloseable {
    /** 阿里 SenseVoice-Small 整句识别，返回带标点文本与语种标签。 */
    fun recognize(samples: FloatArray, sampleRate: Int = 16000): AsrResult
}

interface SpeakerEmbeddingEngine : AutoCloseable {
    /** 阿里 3D-Speaker CAM++ 提取声纹向量（仅取前 4 秒有效人声）。 */
    fun extract(samples: FloatArray, sampleRate: Int = 16000): FloatArray?
}

interface TranslatorEngine : AutoCloseable {
    /** Hy-MT3-1.8B 离线整句翻译（支持多人上下文角色标注）。 */
    fun translate(sourceText: String, targetLang: Language, speakerLabel: String? = null): String
    /** 仅将无需翻译的发言（本人或同母语同行者）写入短期背景上下文以辅助指代。 */
    fun recordContextOnly(sourceText: String, speakerLabel: String? = null) {}
    fun clearContext()
    val lastTranslationStats: TranslationStats?
        get() = null
}

data class SynthesizedAudio(
    val samples: FloatArray,
    val sampleRate: Int
)

interface TtsEngine : AutoCloseable {
    /** MeloTTS 主力 + Matcha（高温降级兜底），支持动态语速调节。 */
    fun synthesize(
        text: String,
        targetLang: Language,
        preferFallback: Boolean = false,
        speed: Float = 1.05f
    ): SynthesizedAudio?
}
