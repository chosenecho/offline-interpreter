package com.offline.interpreter

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

enum class Language(val label: String, val nativeName: String) {
    Chinese("中文", "简体中文"), English("英语", "English"), Japanese("日语", "日本語"),
    Korean("韩语", "한국어"), Cantonese("粤语", "廣東話")
}

data class Caption(
    val source: String,
    val language: Language,
    val second: Int,
    val translations: Map<Language, String> = emptyMap()
) {
    val self get() = translations.isEmpty()
}

private fun line(second: Int, en: String, zh: String, ja: String, ko: String, yue: String) =
    Caption(en, Language.English, second, mapOf(
        Language.Chinese to zh, Language.English to en, Language.Japanese to ja,
        Language.Korean to ko, Language.Cantonese to yue
    ))

// Local fixture only. New captions enter the screen through the same immutable model.
val sample = listOf(
    line(0, "Excuse me, which train goes to the airport?", "请问，哪趟列车去机场？",
        "すみません、空港行きの電車はどれですか？", "실례합니다. 어느 열차가 공항에 가나요?", "唔該，邊班車去機場？"),
    Caption("坐三号线就行。你是几点的航班？", Language.Chinese, 4),
    line(8, "My flight leaves at half past three.", "我的航班下午三点半起飞。",
        "飛行機は午後3時半に出発します。", "비행기는 오후 세 시 반에 출발해요.", "我班機下晝三點半起飛。"),
    line(13, "How long does it take to get there?", "到那儿需要多长时间？",
        "そこまでどれくらいかかりますか？", "거기까지 얼마나 걸리나요?", "去嗰度要幾耐？"),
    Caption("大概四十分钟，下一班车马上就到。", Language.Chinese, 18),
    line(22, "Great, that gives me plenty of time. Thanks!", "太好了，时间很充裕。谢谢！",
        "よかった、時間は十分ありますね。ありがとう！", "다행이네요. 시간은 충분하겠어요. 감사합니다!", "太好喇，仲有好多時間。唔該晒！")
)

class Session {
    var elapsed by mutableIntStateOf(0)
        private set
    var active by mutableStateOf(false)
        private set
    var paused by mutableStateOf(false)
        private set
    var clearedThrough by mutableIntStateOf(-1)
        private set
    private var previousCut = -1
    var undoToken by mutableIntStateOf(0)
        private set
    var canUndo by mutableStateOf(false)
        private set
    val finished get() = elapsed >= sample.last().second + 3
    val visible get() = sample.filter { it.second in (clearedThrough + 1)..elapsed }
    fun start() {
        elapsed = 0
        active = true
        paused = false
        clearedThrough = -1
        canUndo = false
    }
    fun end() {
        active = false
        canUndo = false
    }
    fun toggle() {
        if (finished) start() else paused = !paused
    }
    fun tick() {
        if (active && !paused && !finished) elapsed++
    }
    fun clear() {
        if (visible.isEmpty()) return
        previousCut = clearedThrough
        clearedThrough = elapsed
        undoToken++
        canUndo = true
    }
    fun undo() {
        if (canUndo) clearedThrough = previousCut
        canUndo = false
    }
    fun expire(token: Int) {
        if (token == undoToken) canUndo = false
    }
}
