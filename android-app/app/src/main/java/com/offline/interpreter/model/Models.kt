package com.offline.interpreter.model

enum class Language(val code: String, val displayName: String) {
    ZH("zh", "中文"),
    EN("en", "英语"),
    JA("ja", "日语"),
    KO("ko", "韩语"),
    YUE("yue", "粤语");

    companion object {
        fun fromCode(code: String): Language? =
            entries.firstOrNull { it.code.equals(code.trim(), ignoreCase = true) }
    }
}

enum class SpeakerRole {
    SELF,
    OTHER
}

enum class SensitivityLevel(val label: String, val highThreshold: Float, val lowThreshold: Float) {
    LOOSE("宽松", 0.62f, 0.45f),
    STANDARD("标准", 0.55f, 0.40f),
    STRICT("严格", 0.48f, 0.35f)
}

enum class SpeechSpeed(val label: String, val rateLabel: String, val rate: Float) {
    SLOW("偏慢", "0.9x", 0.90f),
    NORMAL("标准", "1.05x", 1.05f),
    FAST("较快", "1.2x", 1.22f);

    companion object {
        fun fromName(name: String?): SpeechSpeed =
            entries.firstOrNull { it.name == name } ?: NORMAL
    }
}

data class AsrResult(
    val text: String,
    val detectedLang: String
)

data class SpeakerDecision(
    val role: SpeakerRole,
    val similarity: Float?,
    val reason: String,
    val shouldTranslate: Boolean
)

data class TranslationStats(
    val prefillMs: Long,
    val decodeMs: Long,
    val promptTokens: Int,
    val genTokens: Int,
    val totalMs: Long
) {
    val tokensPerSec: Float
        get() = if (decodeMs > 0L && genTokens > 0) (genTokens * 1000f) / decodeMs.toFloat() else 0f
}

/**
 * 单句全链路分阶段耗时拆解（毫秒）：
 * - vadTailSilenceMs：Silero-VAD 尾静音判定窗口（当前 800ms）
 * - queueWaitMs：VAD 切出整句到引擎接手的排队等待
 * - asrMs / speakerMs：SenseVoice 与 CAM++ 各自耗时（两者并行执行）
 * - parallelVoiceMs：并行语音阶段挂钟耗时（约等于 max(asrMs, speakerMs)）
 * - translateMs：Hy-MT3 翻译总耗时（含 prefillMs / decodeMs / tok/s）
 * - ttsFirstClauseMs：MeloTTS 首子句合成耗时（决定耳边出第一声的延迟）
 * - totalSubtitleMs：VAD 切出 -> 译文上屏总耗时
 * - totalAudioTtfaMs：VAD 切出 -> 首子句音频就绪总耗时（不含 800ms 尾静音）
 */
data class StageLatencyBreakdown(
    val vadTailSilenceMs: Long = 800L,
    val queueWaitMs: Long = 0L,
    val asrMs: Long = 0L,
    val speakerMs: Long = 0L,
    val parallelVoiceMs: Long = 0L,
    val translateMs: Long = 0L,
    val translatePrefillMs: Long? = null,
    val translateDecodeMs: Long? = null,
    val translateGenTokens: Int? = null,
    val translateTokensPerSec: Float? = null,
    val ttsFirstClauseMs: Long? = null,
    val totalSubtitleMs: Long = 0L,
    val totalAudioTtfaMs: Long? = null
)

data class PipelinePerfSummary(
    val sampleCount: Int = 0,
    val latest: StageLatencyBreakdown? = null,
    val avgQueueWaitMs: Long = 0L,
    val avgAsrMs: Long = 0L,
    val avgSpeakerMs: Long = 0L,
    val avgTranslateMs: Long = 0L,
    val avgTokensPerSec: Float = 0f,
    val avgTtsFirstClauseMs: Long? = null,
    val avgSubtitleTotalMs: Long = 0L,
    val avgAudioTtfaMs: Long? = null
)

data class BenchmarkReport(
    val runAtMs: Long,
    val sampleDurationSec: Float,
    val asrRecognizedPreview: String,
    val sourceText: String,
    val translatedText: String,
    val breakdown: StageLatencyBreakdown,
    val ttsFullSentenceMs: Long
)

data class SessionSpeakerProfile(
    val id: String,
    val defaultLabel: String,
    val customName: String? = null,
    val colorIndex: Int,
    val sampleCount: Int = 1
) {
    val displayName: String
        get() = customName?.takeIf { it.isNotBlank() } ?: defaultLabel
}

data class SubtitleItem(
    val id: Long,
    val role: SpeakerRole,
    val detectedLang: String,
    val originalText: String,
    val translatedText: String? = null,
    val isTranslating: Boolean = false,
    val speakerId: String? = null,
    val latencyMs: Long? = null,
    val stageLatency: StageLatencyBreakdown? = null,
    val timestampMs: Long = System.currentTimeMillis()
)

data class AudioRouteStatus(
    val builtInMicName: String?,
    val headphoneName: String?,
    val headphoneTypeLabel: String?,
    val isHeadphoneConnected: Boolean,
    val isBuiltInMicAvailable: Boolean
)

enum class ModelKind(val required: Boolean) {
    SILERO_VAD(true),
    SENSE_VOICE_ASR(true),
    CAMPP_SPEAKER(true),
    HY_MT3_TRANSLATOR(true),
    MELOTTS_PRIMARY(true),
    MATCHA_FALLBACK_TTS(false)
}

data class ModelFileItem(
    val url: String,
    val relativePath: String,
    val sha256: String = ""
)

data class OfflineModelSpec(
    val kind: ModelKind,
    val id: String,
    val name: String,
    val description: String,
    val sizeMb: Int,
    val files: List<ModelFileItem>
)

sealed interface ModelDownloadState {
    data object NotDownloaded : ModelDownloadState
    data class Downloading(val progress: Float) : ModelDownloadState
    data object Verifying : ModelDownloadState
    data object Ready : ModelDownloadState
    data class Error(val message: String) : ModelDownloadState
}
