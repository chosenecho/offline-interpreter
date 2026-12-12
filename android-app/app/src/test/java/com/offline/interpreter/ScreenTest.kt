package com.offline.interpreter

import android.graphics.Bitmap
import android.view.View
import androidx.activity.ComponentActivity
import androidx.core.view.drawToBitmap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "zh-rCN-w412dp-h892dp-xxhdpi")
class ScreenTest {
    @get:Rule val rule = createAndroidComposeRule<ComponentActivity>()

    private fun capture(name: String) {
        rule.waitForIdle()
        val image = rule.runOnIdle { rule.activity.findViewById<View>(android.R.id.content).drawToBitmap() }
        val folder = File("build/screenshots").apply { mkdirs() }
        File(folder, "$name.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    @Test fun preview() {
        val session = Session()
        rule.setContent { Interpreter(session, false) }
        capture("home")
        rule.onNodeWithText("体验示例对话").performClick()
        rule.runOnIdle { repeat(19) { session.tick() } }
        rule.onNodeWithText("请问，哪趟列车去机场？").assertExists()
        capture("conversation")
        rule.onNodeWithText("暂停播放").performClick()
        rule.onNodeWithText("继续播放").assertExists()
        rule.onNodeWithText("双语").performClick()
        rule.onNodeWithText(sample[0].source).assertDoesNotExist()
        rule.onNodeWithContentDescription("清空字幕").performClick()
        rule.onNodeWithText("撤销").performClick()
        rule.onNodeWithText("到那儿需要多长时间？").assertExists()
        rule.onNodeWithText("结束").performClick()
        rule.onNodeWithText("开始听译").assertExists()
    }

    @Test fun setupLanguageAndCopyMenu() {
        val session = Session()
        rule.setContent { Interpreter(session, false) }
        rule.onNodeWithText("开始听译").performClick()
        rule.onNodeWithText("实时听译尚未接入").assertIsDisplayed()
        rule.onAllNodesWithText("体验示例对话").onLast().performClick()
        rule.onNodeWithContentDescription("选择语言").performClick()
        rule.onNodeWithText("日语").performClick()
        rule.onNodeWithText(sample.first().translations.getValue(Language.Japanese))
            .performTouchInput { longClick() }
        rule.onNodeWithText("复制原文").assertIsDisplayed()
        rule.onNodeWithText("复制译文").performClick()
        rule.onNodeWithContentDescription("设置").performClick()
        rule.onNodeWithText("大号字幕").assertIsDisplayed()
    }

    @Test fun night() {
        val session = Session().apply { start(); repeat(19) { tick() } }
        rule.setContent { Interpreter(session, true) }
        capture("night")
    }
}
