# 离线同传 — HarmonyOS 7.0 原生版（`harmony-app`）

> 面向 **HarmonyOS 7.0 (`compatibleSdkVersion = 26.0.0`, `phone` / `tablet` / `2in1`)** 的 100% 纯血鸿蒙原生离线同声传译应用，全面利用麒麟 NPU 能力，1:1 对齐 Android v2.1 交互与核心算法。

## 核心架构与 NPU 加速

1. **统一 C++ N-API 原生引擎（`liboffline_ai_napi.so`）**
   - 全部重计算与 NPU 推理在 `napi_create_async_work` 原生后台线程执行，零阻塞 120Hz ArkUI 渲染。
   - **翻译双轨**：主力跑 `Hy-MT3-1.8B (imatrix-IQ2_M, 666 MB)`（`llama.cpp` ARM64 `dotprod+fp16+KleidiAI` / x86_64 `AVX2+FMA`）；同时通过 `dlopen("libcann_llm_engine.so")` 真实桥接华为 **`CANNKit LLM Engine`**（检测到 `SystemCapability.AI.CANN.LLMEngine` 与 `hy-mt3-1.8b/cann/context.json` 时自动切换 CANN NPU LLM）。
   - **声纹 & ASR 双轨**：C++ 实现 80-dim Mel Fbank / LFR / SenseVoice CTC 解码并链接 **`libmindspore_lite_ndk.so`**，优先绑定 `OH_AI_NNRTDEVICE_ACCELERATOR`（麒麟 NPU）；未放置 `.ms` 模型或无 NPU 时自动回退 **`sherpa_onnx@1.13.3`**（原生自带 `arm64-v8a` + `x86_64`）。
2. **中 / 英系统离线 NPU 语音合成（免下载 160 MB）**
   - 目标语为中文 / 英文时直接调用 **`@kit.CoreSpeechKit`** 离线 NPU TTS，通过 `onData` 接管 16 kHz PCM 流，统一交由自有 `AudioRenderer` 播报；日 / 韩等语种按需在模型中心下载 `Kokoro-82M INT8`。
3. **HarmonyOS 26.0.0 单流音频硬锁与原生系统能力**
   - `@kit.AudioKit` **`AudioDeviceEnhanceManager`**：录音流硬锁 `DeviceType.MIC`（内置麦）、播报流硬锁 `STREAM_USAGE_MUSIC` + `DeviceType.BLUETOOTH_A2DP`，杜绝切回 HFP 窄带与公放社死。
   - `@kit.BackgroundTasksKit`（`audioRecording` + `audioPlayback` 长时任务）+ `@kit.AVSessionKit`（锁屏播控）+ `window.setWindowKeepScreenOn` + `@kit.SensorServiceKit`（0.65 秒长按防误触停止震动）+ `@ohos.thermal`（`WARM` 降 NNRt/线程档位、`HOT` 切高温仅字幕保护）。
4. **100% 纯原生 ArkUI V2 + HarmonyOS Design**
   - `@ComponentV2` / `@ObservedV2` / `@Trace` + **`@kit.UIDesignKit`**（`HdsNavigation` `NavigationMode.Auto` 自动适配手机单栏与折叠屏/平板/Kirin X90 左右分栏、`HdsNavDestination`、`bindSheet`、`SymbolGlyph`、`$r('sys.color.*')` 深浅色语义色板）。

---

## 构建、单元测试与运行指南

### 1. 编译双架构原生库 `liboffline_ai_napi.so`
```powershell
powershell -ExecutionPolicy Bypass -File harmony-app\build_native_ohos.ps1
```
将在 `entry/libs/arm64-v8a/` 与 `entry/libs/x86_64/` 下生成裁剪后的 `liboffline_ai_napi.so`。

### 2. 构建 HAP / 运行单元测试 / 代码静态检查
由于 Windows 下 Hvigor 不允许工程路径包含中文字符，提供了自动镜像到纯英文缓存目录的包装脚本：
```powershell
# 编译打包 HAP
powershell -ExecutionPolicy Bypass -File harmony-app\build_harmony.ps1 -Action build

# 运行 ArkTS Hypium 单元测试
powershell -ExecutionPolicy Bypass -File harmony-app\build_harmony.ps1 -Action test

# 运行 DevEco CodeLinter 静态检查
powershell -ExecutionPolicy Bypass -File harmony-app\build_harmony.ps1 -Action lint
```

### 3. 启动模拟器并推送本地离线模型（免重复下载）
```powershell
# 首次启动模拟器前需接受华为模拟器许可协议（只需一次）
devecocli emulator license
devecocli emulator start "Mate 90 Pro"

# 若需要自动签名安装到真机/模拟器，先在终端登录华为账号并生成调试签名
devecocli auth login
powershell -ExecutionPolicy Bypass -File harmony-app\build_harmony.ps1 -Action run

# 将本机 pc-poc/models/ 已有离线模型直推到模拟器沙箱
powershell -ExecutionPolicy Bypass -File harmony-app\push_models_hdc.ps1
```

### 4. 可选：将 ONNX 模型转为麒麟 NPU 专用 `.ms` 格式
在 Linux 环境安装 MindSpore Lite `converter_lite` 后执行：
```bash
bash harmony-app/tools/convert_onnx_to_ms.sh pc-poc/models ./ms_models
```
将生成的 `campplus.ms` 与 `sensevoice.ms` 推送至设备沙箱对应目录后，App 重载即可自动走 `MindSpore NNRt` 麒麟 NPU 推理。
