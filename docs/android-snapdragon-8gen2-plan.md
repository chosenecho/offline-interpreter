# Android 骁龙 8 Gen 2 端侧听译方案

> 适用：Snapdragon 8 Gen 2（SM8550 / Hexagon HTP v73）。这是首发选型与落地方案，不是已跑通的实现或性能报告。具体零售机、系统版本、RAM 和首发播报语言待确认。

## 首发技术栈

| 环节 | 选型 | 执行位置 |
| --- | --- | --- |
| 录音、切段 | 原生 AudioRecord，16 kHz 单声道；现有 Silero VAD | ARM CPU。停顿仅是候选边界，不以流式字幕为目标。 |
| 语音识别 | 五语 SenseVoice-Small INT8，sherpa-onnx + Qualcomm QAIRT/QNN | 声学图走 HTP v73；前后处理留 CPU。支持普通话、粤语、英语、日语、韩语。若运行库、模型或设备不匹配，整段切回同模型 CPU，不把回退当作 NPU 成功。 |
| 本人过滤 | CAM++ 声纹特征 + 现有匹配与聚类 | ARM CPU，可与 ASR 并行；保留既有短句降级，不将声纹失败等同于本人。 |
| 翻译 | 腾讯官方 Hy-MT3-1.8B Q4_K_M GGUF（约 1.35 GB 权重）+ llama.cpp JNI | ARM CPU 首发，按官方翻译模板生成，不再把 IQ2_M 作为默认选型。保留原模型包作为兼容回退，不承诺 Q8_0 或 NPU 一定更快。 |
| 播报 | 按目标语路由；普通话/英语沿用 MeloTTS + 原生 AudioTrack | CPU 首发。粤语使用独立 VITS；日、韩可共用 Supertonic 3 相应语言包。未集成或未验证的语言只提供字幕，不用别的语种代替。 |

流程：收音 → VAD 提出边界 → 按段识别 → 根据转写决定提交或短暂保留未完语义 → Hy-MT3 → 目标语播报。长音频可拆成多个 ASR 片段，但翻译前仍可合并未尽的文本。上一段翻译时继续收音，控制队列积压，不在同一 HTP 上默认同时运行多模型。

## 落地顺序

1. **先接五语 HTP。** 保留 Kotlin 与音频服务；使用与所选 sherpa-onnx/QAIRT 版本匹配的应用包和 v73 stub/skel。初次可用 sherpa 文档的通用模型库形式；若改用预编译 context binary，只用 SM8550 和对应 SDK 生成的产物，不挪用 SM8850 的 `model.bin`。按设备和初始化结果选择后端，并记录实际运行位置与 CPU 回退原因。
2. **不要被定长输入截断。** 优先准备约 5 秒和 15 秒的输入规格，短段选能放下完整音频的最小规格。超过最大规格时在合适停顿处分段，或交 CPU 完整识别；翻译仍等待意思完整，不按 NPU 输入长度强制播报。
3. **先锁翻译权重，再选择卸载。** 固定官方 Q4_K_M 的源修订与 SHA-256，常驻模型、复用会话，跨段上下文按提示窗口整理。仅在兼容的目标机和新版 llama.cpp 上尝试 `ggml-hexagon` / HTP v73，不因此新建 Genie/LiteRT 翻译链。确认实际卸载而不只看 `HTP0` 出现；端到端有利才升为默认。不要逐 token 跨 CPU/HTP 搬运上下文。
4. **单独保留 MLT 升级路径。** Fun-ASR-MLT-Nano-2512 的声学编码器、Transformer 适配器和检查点自带的 Qwen3-0.6B 解码器是一个模型体系。社区 sherpa-onnx 拆图是 CPU 动态 INT8，不是 HTP 包。需要多语覆盖或热词时，从原权重为声学编码器和适配器导出定长图，静态量化并编译到 QNN；词嵌入、采样和该模型自己的解码暂留 ARM。不能把首发 SenseVoice 的图换名当 MLT 编码器。

## 首发验收

- 在目标零售机断网跑通一段完整录听译；诊断记录机型、系统、模型版本、实际后端和回退原因。用少量代表性片段覆盖五个输入语种、一条超规格音频，以及已承诺的输出语言。验证不静默截断、不串语种。
- 同时记录自然语音结束到耳机**实际可听首音**、VAD 确认到实际首音；现有 PRD 的 P50 ≤ 2.5 s / P95 ≤ 3.5 s 对应后者，不能用首个 PCM 或 `AudioTrack.play()` 替代，未测不宣称达标。
- 用无敏感内容验证无耳机与中途断开时不外放；持续运行检查热状态、回退与丢段。模型资源锁定版本、校验值和授权，不用在线服务兜底。

## 依据

- [仓库现有 Android 主链路](https://github.com/chosenecho/offline-interpreter/blob/0c3b121efaeb5659f90b9a73dad74996dc36291c/android-app/app/src/main/java/com/offline/interpreter/ai/InterpretationPipeline.kt)
- [sherpa-onnx：运行库与模型库格式](https://k2-fsa.github.io/sherpa/onnx/qnn/run-executables-on-your-phone.html) · [QNN 定长和芯片匹配规则](https://k2-fsa.github.io/sherpa/onnx/qnn/models.html) · [五语示例](https://k2-fsa.github.io/sherpa/onnx/android/apk-qnn-simulate-streaming-asr-cn.html)
- [腾讯官方 Hy-MT3 模型卡](https://huggingface.co/tencent/Hy-MT3-1.8B) · [官方 GGUF](https://huggingface.co/tencent/Hy-MT3-1.8B-GGUF/tree/main) · [llama.cpp 骁龙后端](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/snapdragon/README.md)
- [MLT 官方配置](https://huggingface.co/FunAudioLLM/Fun-ASR-MLT-Nano-2512/blob/main/config.yaml) · [社区 CPU 拆图模型卡](https://huggingface.co/luigi000/fun-asr-mlt-nano-onnx-int8-1024) · [离线播报 Android 示例](https://k2-fsa.github.io/sherpa/onnx/tts/apk-engine.html) · [Supertonic 3 语言表](https://huggingface.co/Supertone/supertonic-3)
