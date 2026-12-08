# Android 天玑 8300 端侧听译方案

> 适用：Dimensity 8300（MT6897 / NPU 780 / Mali-G615）。这是首发选型与落地方案，不代表已编译或实测。具体零售机、系统版本、RAM、NP7 工具权限和首发播报语言待确认。

## 首发技术栈

| 环节 | 选型 | 执行位置 |
| --- | --- | --- |
| 录音、切段 | 原生 AudioRecord，16 kHz 单声道；现有 Silero VAD | ARM CPU。VAD 提出候选边界，识别后再判断语义是否可独立翻译；不把停顿等同于句末。 |
| 语音识别 | Fun-ASR-MLT-Nano-2512 Q4_K_M GGUF + transcribe.cpp Android ARM64 集成 | ARM CPU 首发。整段识别普通话、粤语、英语、日语、韩语；这是第三方移植路线，不代表可直接复用现成 Android 二进制。正视语言标签和时间戳接口差异：保留显式源语言选择，不把文字脚本猜测当可信语种标签。 |
| 本人过滤 | 保留 CAM++ 声纹特征和现有匹配接口 | ARM CPU。如果声纹不可用且没有可信的语言标签，不套用依赖 LID 的降级规则，不凭此将片段判为本人。 |
| 翻译 | 腾讯官方 Hy-MT3-1.8B Q4_K_M GGUF（约 1.35 GB 权重）+ llama.cpp ARM64 / JNI | CPU 首发，可启用兼容的 ARM 优化内核。保留最短必要上下文；不把改量化当成已验证的质量或速度收益。Mali Vulkan 只作可选后端，不算作 NPU。 |
| 播报 | 按目标语路由；普通话/英语沿用 MeloTTS + 原生 AudioTrack | CPU 首发。粤语用独立 VITS；日、韩可共用 Supertonic 3 相应语言包。未集成或未验证的输出语言只提供字幕，不用别的语种代替。 |

保留 Kotlin/Compose、前台服务和既有播放顺序。模型按版本固定并校验 SHA-256；内存许可时让 ASR 和翻译权重常驻，限制重负载并发，避免两个解码器争抢带宽。在 8300 上优先投入可移植的声学 NPU 子图，不把能否加速 Hy-MT3 当作首发前提。

## NPU 版本：NP7 / Neuron 只卸载最适合的子图

1. **先确认部署条件。** 拿到适配 MT6897 的 NeuroPilot 7 转换器与 Neuron runtime；确认目标公开固件允许普通应用加载和调用，并核对运行库、模型制品的分发条款。不要求 root，不假定已拿到企业/OEM 权限。
2. **以原始 MLT 权重导出编码图。** 对 `SenseVoiceEncoderSmall` 设固定时长规格，优先把音频适配器一起编译；算子或精度不合适时，把适配器留 CPU。先尝试经过校准的 INT8，不能保持识别质量则使用支持的更高精度或退回 CPU。对齐前处理、特征长度、padding/mask、输出维度；按能容纳完整音频的规格选图，无法容纳则交 CPU，不静默截断。一次输入声学特征、一次取回结果，不逐算子跨设备搬运。
3. **后接原检查点自己的解码。** 保留 MLT 的 Qwen3 解码与 KV 缓存、词嵌入和采样在 ARM。集成时必须提供并核对外部声学向量接口，不假定 transcribe.cpp 已暴露它，也不将社区动态 INT8 ONNX 或 GGUF 直接当作 Neuron 制品。NPU 初始化或执行失败，由 CPU 重做同一段，确保最终只提交和播报一次。
4. **不押注 8300 的 LLM NPU。** Hy-MT3 属于 Hunyuan dense 架构；没有 MT6897 上完整的模型与缓存算子兼容证据，不把 NP9 的 Qwen3 示例或 W4A16 当成可用部署包。

**工具链边界：** 联发科对 MT6897 的答复指向 **NP7**；公开版功能有限，官方列出的完整 Basic/Premium 需要 NDA。Google LiteRT 的支持表虽列有 MT6897，但其后续项目问题中明确回复当时不支持该芯片的 NPU 加速。未确认对方已支持目标机前，不把 LiteRT 写成可交付替代方案。拿不到可分发的 NP7 路径，就按 CPU 版发布。

## 首发验收

- 装好模型后断网，从录音跑到字幕和已承诺语言的播报。少量样本覆盖五种输入语言、句内停顿、无耳机和耳机中途断开。未验证的播报语种不列入首发承诺。
- 仅当目标公开固件报告 Neuron 子图实际在 NPU 执行、识别质量无明显回退，而且语义段结束到耳机可听首音有收益，才在该机型启用。区分自然语音结束与 VAD 确认两个起点，不用首个 PCM 代替实际首音。不达条件则保留 CPU 版，不宣称 NPU 已经跑通或 PRD 时延达标。

## 依据

- [仓库现有 Android 实现（固定修订）](https://github.com/chosenecho/offline-interpreter/tree/0c3b121efaeb5659f90b9a73dad74996dc36291c/android-app) · [天玑 8300 规格](https://www.mediatek.com/products/smartphones/mediatek-dimensity-8300)
- [联发科 MT6897 工具链答复](https://genio-community.mediatek.com/t/does-neuropilot-8-np8-support-npu-inference-on-the-dimensity-8300-mt6897/2935) · [NeuroPilot 权限分级](https://neuropilot-developer.mediatek.com/resources/public/latest/en/docs/readme) · [LiteRT 支持表](https://developers.google.com/edge/litert/next/mediatek) · [项目后续答复](https://github.com/google-ai-edge/LiteRT/issues/6886)
- [Fun-ASR-MLT 官方模型](https://huggingface.co/FunAudioLLM/Fun-ASR-MLT-Nano-2512) · [第三方 GGUF 移植与量化](https://github.com/handy-computer/transcribe.cpp/blob/main/docs/models/fun-asr-mlt-nano-2512.md) · [腾讯官方 Hy-MT3 GGUF](https://huggingface.co/tencent/Hy-MT3-1.8B-GGUF/tree/main) · [llama.cpp Android](https://github.com/ggml-org/llama.cpp/blob/master/docs/android.md)
- [sherpa-onnx 离线 Android 语音包](https://k2-fsa.github.io/sherpa/onnx/tts/apk-engine.html) · [Supertonic 3 语言表](https://huggingface.co/Supertone/supertonic-3)
