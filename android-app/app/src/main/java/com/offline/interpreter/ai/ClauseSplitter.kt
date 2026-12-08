package com.offline.interpreter.ai

/**
 * 与 PC 端完全一致的标点子句流式切分器：
 * 将完整译文按标点切分为短子句，首子句合成后立刻推入蓝牙 A2DP AudioTrack 播放，
 * 大幅压低 MeloTTS 44.1kHz 的端到端首音延迟（TTFA）。
 */
object ClauseSplitter {

    private val splitRegex = Regex("(?<=[，。！？；,;!?、\\n])")

    fun splitForStreaming(text: String, minChars: Int = 6): List<String> {
        val raw = splitRegex.split(text.trim())
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        if (raw.isEmpty()) return emptyList()

        val merged = mutableListOf<String>()
        for (seg in raw) {
            if (merged.isNotEmpty() && merged.last().length < minChars) {
                merged[merged.lastIndex] = merged.last() + seg
            } else {
                merged.add(seg)
            }
        }
        if (merged.size > 1 && merged.last().length < 4) {
            val tail = merged.removeAt(merged.lastIndex)
            merged[merged.lastIndex] = merged.last() + tail
        }
        return merged
    }
}
