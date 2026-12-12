# 离线同传 · Android 前端

![首页、示例会话和深色模式](preview/overview.png)

用 Android Studio 打开本目录。需要 JDK 17 或 21、Android SDK Platform 35、Build Tools 34.0.0。最低运行版本为 Android 8.0（API 26）。

```sh
./gradlew :app:assembleDebug :app:testDebugUnitTest
```

调试包在 `app/build/outputs/apk/debug/app-debug.apk`。首次构建和测试需联网获取依赖。应用自身不申请网络或麦克风权限。

## 预览

点「体验示例对话」播放本地文本。顶部可选中文、英语、日语、韩语或粤语，选择英语时仅显示一次英文。轻点或长按字幕可复制，清空后 3 秒内可撤销。底部可暂停、切换单语和双语、结束。设置中可调大字号。应用跟随系统切换深浅色。

`ScreenTest` 使用 Robolectric API 35 原生图形模式，将 Compose 界面截图输出到 `app/build/screenshots/`。截图包含应用内容，不含系统状态栏和导航栏。

## 对接说明

当前只实现交互和预置字幕。「开始听译」展示引擎状态并提供示例入口。尚未连接 JNI、采集音频、运行模型或进行语音播报。

`Session.kt` 用时间轴驱动六句预置数据。`Transcript.kt` 负责显示、追随最新字幕和复制。后续接入引擎时可由 `InterpreterModel` 持有真实会话，将原文、译文、角色和时间映射为字幕列表。当前示例使用整秒作为唯一键，接入流式字幕时需改用引擎的稳定记录 ID。
