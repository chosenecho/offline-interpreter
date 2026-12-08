# Offline Interpreter — 全离线端侧同声传译系统

> **手机内置麦克风收音 + 任意开放式/骨传导/夹耳式蓝牙耳机 A2DP 高清播报**，端侧 100% 离线运行的全链路同声传译方案。Android 为一等公民参考实现，同时包含用于算法与量化评测的 PC 端原型（`pc-poc`）及完整产品与交互设计文档。

---

## 核心特性

- **全离线 5 模型端侧链路（零云端、零录音落盘）**
  - **Silero-VAD**：整句语音端点检测（尾静音 800 ms / 最长 15 s 切句）
  - **SenseVoice-Small (INT8)**：多语种语音识别（ASR）与语种识别（LID）
  - **3D-Speaker CAM++**：192 维端侧声纹提取，支持 **5 秒本人声纹过滤**（本人发言仅记字幕不播报）与 **零延迟在线多说话人聚类**
  - **Hy-MT3-1.8B (`IQ2_M`, 666 MB)**：基于 `llama.cpp` JNI 的端侧多语种翻译，支持 ARM64 `i8mm + KleidiAI` / 通用双内核自动调度与 Flash Attention
  - **MeloTTS / Matcha**：按子句流式合成，机身高温自动降级轻量合成，支持 `0.9x / 1.05x / 1.2x` 三档语速调节
- **强制音频路由锁死（防回落 HFP 窄带）**
  - 录音强制绑定手机内置麦克风（16 kHz PCM），耳机仅走 `USAGE_MEDIA` + A2DP 通道播报译文；未连接耳机时自动静默切换为「仅字幕模式」，杜绝公放社死。
- **在线多会话人识别（2~6 位对方）**
  - 复用现有并行 CAM++ 声纹向量（`< 1 ms` 增量），单人静默显示「对方」，第 2 位不同声纹开口后自动回溯刷新 6 色色标（`说话人 A ~ F`）。
  - 轻点气泡角色标签支持 **自定义改名** 与 **一键合并纠错**（融合声纹质心），并自动将说话人角色注入 Hy-MT3 短期滑动上下文提升代词指代准确度。
- **防误触与现场听译体验**
  - 听译中主按钮支持 **0.65 秒长按填充进度 + 震动停止**（防误触）；听译中屏幕自动常亮，支持手动息屏后前台服务保活与通知栏盲操。
  - 内置 **全链路 6 阶段实时耗时打点** 与 **一键离线性能测速**（输出 VAD / 队列 / ASR / CAM++ / 翻译 Prefill & Decode & tok/s / TTS 首子句 / TTFA）。

---

## 目录结构

```text
.
├── android-app/               # Android 12+ 原生应用（Kotlin + Jetpack Compose + C++/JNI）
│   ├── app/src/main/cpp/      # Hy-MT3-1.8B llama.cpp JNI 桥接与精确耗时导出
│   ├── app/src/main/java/     # 音频路由、全链路调度、在线多说话人聚类、Compose UI
│   ├── app/src/test/          # 核心逻辑单元测试（声纹裁决、聚类、Prompt 清洗、SoC 调度）
│   ├── build_native_jni.ps1   # 一键交叉编译 x86_64 / arm64-v8a / arm64-v8a-i8mm 原生库
│   └── setup_native_deps.ps1  # 拉取 llama.cpp 与 sherpa-onnx AAR 依赖指引
├── harmony-app/               # HarmonyOS 7.0 (26.0.0+) 纯血鸿蒙原生应用（ArkTS V2 + HDS + C++ N-API）
│   ├── entry/src/main/cpp/    # 统一 N-API 引擎（llama.cpp KleidiAI/AVX2 + CANNKit LLM + MindSpore NNRt）
│   ├── entry/src/main/ets/    # CoreSpeechKit NPU TTS、AudioDeviceEnhanceManager 单流硬锁、HDS ArkUI V2
│   ├── entry/src/test/        # Hypium 本地单元测试
│   ├── build_native_ohos.ps1  # 交叉编译 arm64-v8a + x86_64 双架构 liboffline_ai_napi.so
│   ├── build_harmony.ps1      # 镜像构建 HAP / 运行单测 / CodeLinter / 启动运行脚本
│   ├── push_models_hdc.ps1    # 通过 hdc 将 pc-poc/models 权重直推至模拟器/真机沙箱
│   └── tools/convert_onnx_to_ms.sh # MindSpore Lite NNRt (.ms) 麒麟 NPU 转换脚本
├── pc-poc/                    # Windows/Python 端侧链路与量化评测原型
├── PRD-离线同声传译App.md      # 产品需求文档（架构、音频路由、声纹算法、性能指标）
├── 交互方案设计.md             # UI/UX 交互定稿设计文档
└── 同声传译耳机方案草案.md      # 硬件形态与端侧算力选型调研草案
```

---

## Android 快速构建指南

### 1. 环境要求
- Android Studio（JDK 17+，Android SDK API 35/36/37，NDK r26+，CMake 3.22.1+，Ninja）
- 真机要求：Android 12+（`minSdk = 31`），推荐 8GB~12GB+ 内存的 ARM64 机型

### 2. 准备原生推理依赖（大体积二进制不纳入 Git）
1. **下载 `sherpa-onnx` Android AAR**（用于 Silero-VAD / SenseVoice / CAM++ / MeloTTS）：
   - 从 [k2-fsa/sherpa-onnx Releases](https://github.com/k2-fsa/sherpa-onnx/releases) 下载 `sherpa-onnx-*.aar` 放入 `android-app/app/libs/`。
2. **编译 `Hy-MT3-1.8B` 的 `llama.cpp` JNI 原生库**（生成 `libhy_mt_jni.so` 与旗舰 `libhy_mt_jni_i8mm.so`）：
   ```powershell
   # 克隆 llama.cpp 到本机纯英文缓存目录（避免 Windows CMake 中文路径问题）
   git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "$env:USERPROFILE\.cache\offline-interpreter-native\llama.cpp"

   # 交叉编译 x86_64 + arm64-v8a 通用 + arm64-v8a i8mm+KleidiAI 三套原生库
   powershell -ExecutionPolicy Bypass -File android-app\build_native_jni.ps1
   ```
   > 也可不放置 `.aar`/`.so`，直接打开工程以 Stub 模式编译运行 UI 与音频路由验证。

### 3. 运行单元测试与打包 APK
```powershell
cd android-app
.\gradlew.bat testDebugUnitTest assembleDebug
```
安装 APK 后，首次打开 App 按 3 步引导通过内置模型管理中心直连下载离线模型包（总计约 1.09 GB），下载完成后即可断网全离线使用。

---

## PC 端原型（`pc-poc`）

详见 [pc-poc/README.md](pc-poc/README.md)，支持在桌面端快速测试整条语音/声纹/翻译/TTS 管线及 `Q4_K_M` / `IQ2_M` 量化对比。
