package com.offline.interpreter.ai

import com.offline.interpreter.model.Language
import com.offline.interpreter.model.SensitivityLevel
import com.offline.interpreter.model.SpeakerRole
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CoreLogicTest {

    @Test
    fun selfHighSimilaritySkipsTranslation() {
        val decision = SpeakerDecisionEngine.decide(
            detectedLang = "en",
            targetLangCode = "zh",
            durationSeconds = 2.4f,
            similarity = 0.70f,
            voiceprintEnabled = true,
            sensitivity = SensitivityLevel.STANDARD
        )
        assertEquals(SpeakerRole.SELF, decision.role)
        assertFalse(decision.shouldTranslate)
    }

    @Test
    fun grayZoneUsesLidToResolve() {
        val selfDec = SpeakerDecisionEngine.decide(
            detectedLang = "zh",
            targetLangCode = "zh",
            durationSeconds = 2.0f,
            similarity = 0.46f,
            voiceprintEnabled = true,
            sensitivity = SensitivityLevel.STANDARD
        )
        assertEquals(SpeakerRole.SELF, selfDec.role)
        assertFalse(selfDec.shouldTranslate)

        val otherDec = SpeakerDecisionEngine.decide(
            detectedLang = "ja",
            targetLangCode = "zh",
            durationSeconds = 2.0f,
            similarity = 0.46f,
            voiceprintEnabled = true,
            sensitivity = SensitivityLevel.STANDARD
        )
        assertEquals(SpeakerRole.OTHER, otherDec.role)
        assertTrue(otherDec.shouldTranslate)
    }

    @Test
    fun promptBuilderExpiresContextAfter60Seconds() {
        val builder = HyMtPromptBuilder(maxTurns = 2, maxChars = 260, expireMs = 60_000L)
        builder.recordTurn("Hello", "你好", nowMs = 10_000L)

        val withCtx = builder.buildPrompt("How are you?", Language.ZH, nowMs = 30_000L)
        assertTrue(withCtx.contains("【背景信息】"))
        assertTrue(withCtx.contains("原文：Hello"))

        val expired = builder.buildPrompt("How are you?", Language.ZH, nowMs = 80_000L)
        assertFalse(expired.contains("【背景信息】"))
    }

    @Test
    fun clauseSplitterAndSenseVoiceParserWork() {
        val clauses = ClauseSplitter.splitForStreaming("大家好，这款离线同声传译软件完全在您的设备上运行，既保护隐私，又不需要联网。")
        assertTrue(clauses.size >= 2)
        assertTrue(clauses.all { it.length >= 4 })

        val parsed = SenseVoiceTagParser.parse("<|en|><|NEUTRAL|><|Speech|>Hello everyone.")
        assertEquals("en", parsed.detectedLang)
        assertEquals("Hello everyone.", parsed.text)
    }

    @Test
    fun socOptimizerHandlesSnapdragonDimensityAndEmulatorTopologies() {
        // 骁龙 8 Gen 3 (1+5+2): 3.3GHz x1, 3.15GHz x3, 2.96GHz x2, 2.27GHz x2
        val sd8g3 = SoCOptimizer.computeProfile(
            socName = "高通骁龙 (QTI SM8650)",
            totalCores = 8,
            maxFreqsKHz = listOf(2270000, 2270000, 2960000, 2960000, 3150000, 3150000, 3150000, 3300000),
            isArm64 = true,
            hasArmI8mm = true
        )
        assertTrue(sd8g3.isHeterogeneous)
        assertEquals(6, sd8g3.performanceCores)
        assertEquals(4, sd8g3.llmDecodeThreads)
        assertEquals(6, sd8g3.llmPrefillThreads)
        assertEquals("hy_mt_jni_i8mm", sd8g3.preferredJniLib)

        // 天玑 9300 (全大核 4+4): 3.25GHz x1, 2.85GHz x3, 2.0GHz x4 (全 A720/X4，仍按频率识别 4 核高主频)
        val dim9300 = SoCOptimizer.computeProfile(
            socName = "联发科天玑 (MT6989)",
            totalCores = 8,
            maxFreqsKHz = listOf(2000000, 2000000, 2000000, 2000000, 2850000, 2850000, 2850000, 3250000),
            isArm64 = true,
            hasArmI8mm = true
        )
        assertTrue(dim9300.isHeterogeneous)
        assertEquals(4, dim9300.performanceCores)
        assertEquals(4, dim9300.llmDecodeThreads)
        assertEquals("hy_mt_jni_i8mm", dim9300.preferredJniLib)

        // 骁龙 888 (1+3+4, 无 i8mm): 回退通用 dotprod+fp16 库
        val sd888 = SoCOptimizer.computeProfile(
            socName = "高通骁龙 (QTI SM8350)",
            totalCores = 8,
            maxFreqsKHz = listOf(1804800, 1804800, 1804800, 1804800, 2419200, 2419200, 2419200, 2841600),
            isArm64 = true,
            hasArmI8mm = false
        )
        assertEquals(4, sd888.performanceCores)
        assertEquals(4, sd888.llmDecodeThreads)
        assertEquals("hy_mt_jni", sd888.preferredJniLib)

        // 模拟器 6 核对称 x86_64
        val emu = SoCOptimizer.computeProfile(
            socName = "Android 模拟器 (x86_64)",
            totalCores = 6,
            maxFreqsKHz = emptyList(),
            isArm64 = false,
            hasArmI8mm = false
        )
        assertFalse(emu.isHeterogeneous)
        assertEquals(6, emu.llmDecodeThreads)
        assertEquals("hy_mt_jni", emu.preferredJniLib)
    }

    @Test
    fun promptBuilderDirectFallbackOmitsBackground() {
        val builder = HyMtPromptBuilder()
        builder.recordTurn("Hi", "你好")
        val direct = builder.buildDirectPrompt("Good morning", Language.ZH)
        assertFalse(direct.contains("【背景信息】"))
        assertTrue(direct.contains("Good morning"))
    }

    @Test
    fun promptBuilderInjectsSpeakerLabelsAndSanitizesEchoedPrefix() {
        val builder = HyMtPromptBuilder()
        builder.recordTurn("We should ship next week.", "我们下周应该发布。", nowMs = 10_000L, speakerLabel = "说话人 A")
        builder.recordTurn("我同意这个排期。", null, nowMs = 15_000L, speakerLabel = "我")

        val prompt = builder.buildPrompt("He will prepare the demo.", Language.ZH, nowMs = 20_000L, currentSpeakerLabel = "说话人 B")
        assertTrue(prompt.contains("[说话人 A] 原文：We should ship next week."))
        assertTrue(prompt.contains("[我] 发言：我同意这个排期。"))
        assertTrue(prompt.contains("当前发言：说话人 B"))

        assertEquals("他会准备好演示。", builder.sanitizeOutput("[说话人 B]：他会准备好演示。", "说话人 B"))
        assertEquals("没问题。", builder.sanitizeOutput("Alex: 没问题。", "Alex"))
        assertEquals("明天见。", builder.sanitizeOutput("译文：明天见。", null))
    }

    @Test
    fun onlineSpeakerClustererEnforcesShortUtteranceCapRenameMergeAndUndo() {
        val clusterer = OnlineSpeakerClusterer(maxSpeakers = 6, minCreateDurationSec = 1.2f)
        fun basis(idx: Int): FloatArray = FloatArray(8) { if (it == idx) 1f else 0f }

        // 短句在尚无任何对方时不建新角色（Q9A）
        assertEquals(null, clusterer.assignSpeaker(basis(0), durationSec = 0.6f))
        assertEquals(0, clusterer.speakerCount())

        // 有效长句建立 A 和 B
        assertEquals("A", clusterer.assignSpeaker(basis(0), durationSec = 2.0f))
        assertEquals("B", clusterer.assignSpeaker(basis(1), durationSec = 1.8f))
        assertEquals(2, clusterer.speakerCount())

        // 极短插话不新建 C，若相似则命中 A，若完全不相似则沿用上一位（B）
        assertEquals("A", clusterer.assignSpeaker(basis(0), durationSec = 0.7f))
        assertEquals("A", clusterer.assignSpeaker(basis(5), durationSec = 0.5f))
        assertEquals(2, clusterer.speakerCount())

        // 改名 + 合并（Q7B）
        clusterer.renameSpeaker("A", "Alex")
        assertEquals("Alex", clusterer.displayNameFor("A"))
        assertTrue(clusterer.mergeSpeaker(fromId = "B", intoId = "A"))
        assertEquals(1, clusterer.speakerCount())
        assertEquals("Alex", clusterer.displayNameFor("A"))

        // 快照与撤销恢复（Q8A）
        val snap = clusterer.snapshot()
        clusterer.reset()
        assertEquals(0, clusterer.speakerCount())
        clusterer.restore(snap)
        assertEquals(1, clusterer.speakerCount())
        assertEquals("Alex", clusterer.displayNameFor("A"))

        // 硬上限 6 位对方（Q4A）
        for (i in 2..6) {
            clusterer.assignSpeaker(basis(i), durationSec = 2.0f)
        }
        assertEquals(6, clusterer.speakerCount())
        val seventh = clusterer.assignSpeaker(basis(7), durationSec = 2.0f)
        assertTrue(seventh != null && clusterer.speakerCount() == 6)
    }
}
