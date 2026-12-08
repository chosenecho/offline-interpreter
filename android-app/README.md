# Android 原生全离线同传 App（Phase 0 + MVP 骨架）

对齐 [PRD-离线同声传译App.md](../PRD-离线同声传译App.md) v1.1 的 Android 12+（Kotlin + Jetpack Compose + C++/JNI）原生工程骨架。

## 已实现的核心模块
1. **强制音频路由锁死**：`audio/AudioRouteManager.kt` + `audio/AudioCaptureEngine.kt`
   - 录音强制绑定 `AudioDeviceInfo.TYPE_BUILTIN_MIC`（16 kHz PCM，零音频落盘）。
   - 播报走 `USAGE_MEDIA` + `AudioDeviceInfo.TYPE_BLUETOOTH_A2DP`，杜绝切回窄带 HFP。
   - 实时监听蓝牙耳机热插拔状态并在界面顶部诊断栏展示。
2. **CAM++ + LID 联合说话人裁决**：`ai/SpeakerDecisionEngine.kt` + `ai/VoiceprintStore.kt`
   - 严格实现 PRD 3.2 节双阈值灰区判定与未注册降级逻辑，本人声音只记字幕不播报。
3. **Hy-MT3-1.8B 官方 Prompt 与 JNI 桥接**：`ai/HyMtPromptBuilder.kt` + `ai/HyMtJniTranslator.kt` + `cpp/hy_mt_jni.cpp`
   - 对齐 ModelScope `Tencent-Hunyuan/Hy-MT3-1.8B` 无 `system_prompt` 官方模板与 2 轮/60 秒滑动上下文。
4. **全链路主调度与保护**：`ai/InterpretationPipeline.kt` + `service/TranslationForegroundService.kt`
   - 息屏保活前台服务（`microphone|mediaPlayback`）+ `PARTIAL_WAKE_LOCK` + 背压保护 + 机身高温自动降级 TTS。
5. **Jetpack Compose 三页 MVP 界面**：`ui/InterpreterApp.kt`
   - 实时双语字幕流（区分“我 / 对方”气泡）、5 秒本人声纹注册页、支持断点续传与 SHA-256 校验的离线模型管理中心。

---

## 在 Android Studio 中打开与接入真实推理库

1. 安装 **Android Studio**（内置 JDK 17、Android SDK API 35、NDK r26+ 与 CMake 3.22.1）。
2. 直接使用 Android Studio 打开本目录 `android-app/` 并 Sync Gradle（当前 Stub 状态下可直接编译安装到真机，先验证内置麦 + 蓝牙 A2DP 路由与息屏保活）。
3. **接入真实 `sherpa-onnx`（VAD + SenseVoice-Small + CAM++ + Kokoro/VITS）**：
   - 从 `k2-fsa/sherpa-onnx` Releases 下载 `sherpa-onnx-*.aar` 放入 `app/libs/`。
   - 按接口 `ai/AiInterfaces.kt` 替换 `ai/StubSherpaEngines.kt` 中的 4 个实现类。
4. **接入真实 `Hy-MT3-1.8B`（INT4 / AngelSlim 1.25-bit）**：
   - 将 `llama.cpp`（或 `MNN` / `AngelSlim` 端侧 Runtime）放入 `app/src/main/cpp/third_party/`，取消 `app/src/main/cpp/CMakeLists.txt` 中 `ENABLE_LLAMA_CPP` 注释并在 `hy_mt_jni.cpp` 中完成推理调用。
