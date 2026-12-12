# 离线同传 · HarmonyOS

HarmonyOS 7 (SDK 26.0.0) 原生离线同传应用。全部语音识别、声纹聚类、翻译与语音合成均在 `native-core/` C++17 引擎中完成，零云端上传、零录音落盘。

## 端侧后端
- **VAD**：Silero-VAD v5 (`silero-vad-v5/silero_vad.onnx`)
- **ASR**：Qwen3-ASR-0.6B（Kirin 9030 NNRt `qwen3_asr_encoder_2s.omc` / ORT INT8 + `qwen3-asr-0.6b-q8_0.gguf`）
- **声纹**：CAM++（Kirin 9030 NNRt `campplus_3s.omc` / ORT `3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`）
- **翻译**：Hy-MT3-1.8B (`hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf`)
- **播报**：Matcha-TTS 中英双语 + Vocos 16kHz (`matcha-zh-en/`)
- **音频路由**：优先锁定内置麦克风 + LIVE AEC（自动回退 MIC）；OHAudio 媒体流输出

## 构建、单测与推送模型
```powershell
.\harmony-app\build_native_ohos.ps1            # 编译 arm64-v8a & x86_64 liboffline_ai_napi.so
.\harmony-app\build_harmony.ps1 -Action build  # 构建 HAP（需本地 DevEco 调试签名）
.\harmony-app\build_harmony.ps1 -Action test   # 运行 Hypium ArkTS 本地单测
.\harmony-app\push_models_hdc.ps1              # 推送离线模型到设备沙箱
```
`llama.cpp` 锁定版本见 [tools/llama-revision.txt](tools/llama-revision.txt)。

## ArkUI 前端预览

在 DevEco Studio 中打开 `harmony-app` 工程，使用 Previewer 查看
`entry/src/main/ets/ui/ConversationPreviewPage.ets` 的 `@Preview` 组件。
该组件只使用本地示例和字幕视图，不加载 N-API 引擎，不需要模型、麦克风或网络。
整包运行仍需构建原生库。

- 应用内从空白主屏点「体验示例对话」，也可以从「设置 → 更多 → 高级选项」进入。观察英译中字幕、本人发言、暂停和继续，长按复制，清空后 3 秒内可撤销。示例不播报，不写入会话历史。
- 真机上点「开始听译」可按需授权和准备离线包。当前目录中的 Matcha-TTS 没有下载地址，需用 `push_models_hdc.ps1` 推送后在包管理页点「重新加载」。
- 开发时，真实会话由 `InterpreterWorkspace` 接入状态与播报回调，示例由 `ConversationPreview` 提供本地数据。两者共用 `TranscriptStreamView`。示例状态测试已注册在 `entry/src/test/List.test.ets`。
