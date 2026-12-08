package com.offline.interpreter.ai

import com.offline.interpreter.model.SensitivityLevel
import com.offline.interpreter.model.SpeakerDecision
import com.offline.interpreter.model.SpeakerRole
import kotlin.math.sqrt

/**
 * PRD 3.2 节精确实现：CAM++ 声纹余弦相似度 + SenseVoice 语种标签 (LID) 联合决策。
 */
object SpeakerDecisionEngine {

    private const val MIN_DURATION_FOR_SV_S = 0.80f

    fun cosineSimilarity(a: FloatArray, b: FloatArray): Float {
        if (a.size != b.size || a.isEmpty()) return 0f
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for (i in a.indices) {
            val va = a[i].toDouble()
            val vb = b[i].toDouble()
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        val denom = sqrt(normA) * sqrt(normB)
        return if (denom <= 1e-8) 0f else (dot / denom).toFloat()
    }

    fun decide(
        detectedLang: String,
        targetLangCode: String,
        durationSeconds: Float,
        similarity: Float?,
        voiceprintEnabled: Boolean,
        sensitivity: SensitivityLevel
    ): SpeakerDecision {
        // 1. 未注册声纹或关闭过滤 -> 降级为 LID 判定
        if (!voiceprintEnabled || similarity == null) {
            return if (detectedLang.equals(targetLangCode, ignoreCase = true)) {
                SpeakerDecision(SpeakerRole.SELF, similarity, "LID降级: 语种与目标语一致", false)
            } else {
                SpeakerDecision(SpeakerRole.OTHER, similarity, "LID降级: 检测到外语($detectedLang)", true)
            }
        }

        // 2. 极短填充词防误触发
        if (durationSeconds < MIN_DURATION_FOR_SV_S && detectedLang.equals(targetLangCode, ignoreCase = true)) {
            return SpeakerDecision(SpeakerRole.SELF, similarity, "短句+目标语一致防误播", false)
        }

        // 3. 高置信本人声纹
        if (similarity >= sensitivity.highThreshold) {
            return SpeakerDecision(SpeakerRole.SELF, similarity, "CAM++高置信本人(sim=${"%.2f".format(similarity)})", false)
        }

        // 4. 灰区 [low, high)：联合 LID 裁决
        if (similarity >= sensitivity.lowThreshold) {
            return if (detectedLang.equals(targetLangCode, ignoreCase = true)) {
                SpeakerDecision(SpeakerRole.SELF, similarity, "灰区+LID一致判本人", false)
            } else {
                SpeakerDecision(SpeakerRole.OTHER, similarity, "灰区+外语($detectedLang)判对方", true)
            }
        }

        // 5. 低相似度：对方发言
        if (detectedLang.equals(targetLangCode, ignoreCase = true)) {
            return SpeakerDecision(SpeakerRole.OTHER, similarity, "对方发言已为目标语，无需翻译", false)
        }
        return SpeakerDecision(SpeakerRole.OTHER, similarity, "CAM++判定对方(sim=${"%.2f".format(similarity)})", true)
    }
}
