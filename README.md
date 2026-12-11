# Offline Interpreter — 全离线端侧同声传译系统（HarmonyOS + C++17）

全链路 100% 离线运行的端侧同声传译系统，核心流式语音管线由跨平台 C++17 `native-core/` 驱动，HarmonyOS 7 (`harmony-app/`) 仅保留极薄的 ArkUI V2 壳层与 OHAudio/NNRt 适配。

## 核心管线
- **人声端点**：Silero-VAD v5（ONNX Runtime，双阈迟滞 + 慢语速自适应静音宽限）
- **流式听写**：Qwen3-ASR-0.6B（Kirin 9030 NPU `.omc` 2s 声学编码器 / ORT INT8 回退 + `llama.cpp` Q8_0 解码器）
- **声纹与多说话人**：3D-Speaker CAM++（Kirin 9030 NPU `.omc` 3s / ORT 回退，本人声纹过滤 + 零延迟在线多说话人聚类）
- **离线翻译**：Hy-MT3-1.8B Q4_K_M（`llama.cpp` KleidiAI / AVX2，纯直译 Prompt + Prefix KV 缓存复用）
- **离线播报**：Matcha-TTS 中英双语 + Vocos 16kHz 声码器（ONNX Runtime，0-underrun 流式 OHAudio 渲染与 2.2s 热保持）

## 目录结构
```text
.
├── native-core/               # 跨平台 C++17 核心引擎（VAD / ASR / CAM++ / MT / Matcha-TTS / 调度器）
│   └── tests/                 # 单元测试 + P1–P18 确定性种子属性测试（ASan/UBSan + TSan）
├── harmony-app/               # HarmonyOS 7 原生应用（ArkUI V2 + OHAudio/NNRt N-API 桥接）
│   ├── build_native_ohos.ps1  # 交叉编译 arm64-v8a + x86_64 liboffline_ai_napi.so
│   ├── build_harmony.ps1      # 镜像构建 HAP / Hypium 本地单测 / Lint / 运行
│   └── push_models_hdc.ps1    # 通过 hdc 将离线权重直推至设备沙箱
└── tools/eval_replay.py       # 端侧回放基准评测脚本（WER / DER / 连贯性 / TTS 连续性 / 功耗）
```

## 构建与测试
```powershell
.\harmony-app\build_native_ohos.ps1
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action test
python tools\eval_replay.py run --filter all --target-lang zh --enable-tts
```
