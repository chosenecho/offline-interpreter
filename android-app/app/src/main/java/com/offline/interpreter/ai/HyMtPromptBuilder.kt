package com.offline.interpreter.ai

import com.offline.interpreter.model.Language
import java.util.ArrayDeque

/**
 * 对齐 ModelScope Tencent-Hunyuan/Hy-MT3-1.8B 官方 Prompt 规范与 PRD 3.3 / v2.1 多人上下文滑动窗口：
 * - 无默认 system_prompt；
 * - 维护最近 2 轮、<=260 字符、60 秒超期清空的对话背景；
 * - Q12A：多人场景下注入 [说话人 A] / [我] 角色前缀以提升代词指代准确度，并在后处理自动清洗偶发复读的角色前缀。
 */
class HyMtPromptBuilder(
    private val maxTurns: Int = 2,
    private val maxChars: Int = 260,
    private val expireMs: Long = 60_000L
) {
    companion object {
        private val GENERIC_SPEAKER_PREFIX =
            Regex("^\\s*(?:[\\(\\[【]\\s*(?:说话人\\s*[A-F]|我|对方)\\s*[\\)\\]】]|(?:说话人\\s*[A-F]|译文|翻译结果))\\s*[:：]?\\s*")
    }

    private data class Turn(
        val source: String,
        val target: String?,
        val speakerLabel: String?,
        val tsMs: Long
    )

    private val history = ArrayDeque<Turn>()

    @Synchronized
    fun buildPrompt(
        sourceText: String,
        targetLang: Language,
        nowMs: Long = System.currentTimeMillis(),
        currentSpeakerLabel: String? = null
    ): String {
        val bg = buildBackground(nowMs)
        val src = sourceText.trim()
        return if (bg.isNotEmpty()) {
            val speakerHint = currentSpeakerLabel?.takeIf { it.isNotBlank() }?.let { "（当前发言：$it）" } ?: ""
            "【背景信息】\n$bg\n\n" +
                "请结合背景信息将以下文本翻译为${targetLang.displayName}$speakerHint，" +
                "注意只需要输出翻译后的结果，不要输出说话人标签或额外解释。\n\n" +
                "【待翻译文本】\n$src"
        } else {
            buildDirectPrompt(src, targetLang)
        }
    }

    fun buildDirectPrompt(sourceText: String, targetLang: Language): String =
        "将以下文本翻译为${targetLang.displayName}，" +
            "注意只需要输出翻译后的结果，不要额外解释：\n\n${sourceText.trim()}"

    @Synchronized
    fun recordTurn(
        source: String,
        target: String?,
        nowMs: Long = System.currentTimeMillis(),
        speakerLabel: String? = null
    ) {
        val cleanSrc = source.trim()
        if (cleanSrc.isEmpty()) return
        val cleanTarget = target?.trim()?.takeIf { it.isNotEmpty() }
        history.addLast(Turn(cleanSrc, cleanTarget, speakerLabel?.trim()?.takeIf { it.isNotEmpty() }, nowMs))
        while (history.size > maxTurns) {
            history.removeFirst()
        }
    }

    /** Q12A：剥离 1.8B 小模型偶发复读的说话人标签前缀（如 `[说话人 A]：` 或 `[Alex]:`）。 */
    fun sanitizeOutput(rawOutput: String, currentSpeakerLabel: String? = null): String {
        var cleaned = rawOutput.trim()
        cleaned = GENERIC_SPEAKER_PREFIX.replaceFirst(cleaned, "").trim()
        val label = currentSpeakerLabel?.trim()?.takeIf { it.isNotEmpty() }
        if (label != null) {
            val escaped = Regex.escape(label)
            val customPrefix = Regex("^\\s*(?:[\\(\\[【]\\s*$escaped\\s*[\\)\\]】]|$escaped)\\s*[:：]\\s*")
            cleaned = customPrefix.replaceFirst(cleaned, "").trim()
        }
        return cleaned
    }

    @Synchronized
    fun clear() {
        history.clear()
    }

    private fun buildBackground(nowMs: Long): String {
        val last = history.peekLast() ?: return ""
        if (nowMs - last.tsMs > expireMs) {
            history.clear()
            return ""
        }
        val sb = StringBuilder()
        for (turn in history) {
            val prefix = turn.speakerLabel?.let { "[$it] " } ?: ""
            val block = if (turn.target != null) {
                "${prefix}原文：${turn.source}\n译文：${turn.target}"
            } else {
                "${prefix}发言：${turn.source}"
            }
            if (sb.length + block.length > maxChars && sb.isNotEmpty()) break
            if (sb.isNotEmpty()) sb.append('\n')
            sb.append(block)
        }
        return sb.toString()
    }
}
