# 产品需求文档（PRD）：全离线同声传译 Android App（夹耳式耳机伴侣）

> **文档版本**：v1.3（已定型并发布自量化 `chosenecho/Hy-MT3-1.8B-GGUF` 的 `Hy-MT3-1.8B-imatrix-IQ2_M.gguf` 666 MB 权重，PC/Android 均已接入）  
> **目标平台**：Android 原生（Kotlin + C++/JNI，Android 12+ / API 31+）  
> **硬件前提**：零自研硬件 — 手机内置麦克风高清收音 + 市售任意夹耳式（或开放式）蓝牙耳机 A2DP 听译  
> **核心模型栈**：阿里 `SenseVoice-Small`（ASR/LID）+ 阿里 `3D-Speaker (CAM++)`（声纹分离）+ `Hy-MT3-1.8B-imatrix-IQ2_M.gguf`（666 MB 自量化验证）+ `MeloTTS (44.1kHz)` / `Matcha-TTS+Vocos`（TTS）

---

## 1. Executive Summary（执行摘要）

### Problem Statement（问题陈述）
跨语种讲座听讲与面对面交流中，现有硬件翻译耳机存在自研/购置成本高、蓝牙通话链路（HFP）音质差且易回声自激、以及强依赖云端网络导致隐私泄露和弱网断连等痛点；同时，在面对面沟通时，通用翻译工具无法区分“佩戴者本人”与“对方”，容易将用户自己的发言也重复翻译并回放进耳机，严重干扰正常交流。

### Proposed Solution（解决方案）
构建一款 **100% 纯离线运行的 Android 原生听译 App**，配合用户自备的市售夹耳式蓝牙耳机使用：手机通过内置麦克风采集环境人声，利用阿里开源 `SenseVoice-Small` 与 `3D-Speaker (CAM++)` 联合实现多语种整句识别与本人声纹过滤，仅将**对方/外部发言**交由端侧 `HY-MT3-1.8B (INT4)` 翻译为目标语言，并通过 `Kokoro-82M`（及轻量 `VITS` 兜底）经蓝牙 A2DP 通道播报至用户耳机，同时在屏幕呈现区分角色的实时双语字幕。

### Success Criteria（可量化验收 KPI）
1. **端到端整句翻译延迟**：在目标基线机型（骁龙 8 Gen 2 / 天玑 8300，12 GB+ RAM）上，自说话人停顿被 VAD 判定句尾起至耳机播放译文首音，P50 延迟 **≤ 2.5 秒**，P95 延迟 **≤ 3.5 秒**。
2. **本人声音过滤准确率（Own-Voice Suppression）**：完成 5 秒声纹注册后，安静及常规室内（≤ 60 dB）环境下，本人发言误触发播报率 **≤ 5%**，对方发言漏播率 **≤ 5%**。
3. **纯离线运行稳定性**：在飞行模式（完全断网）+ 手机息屏放桌场景下，连续听译 **≥ 60 分钟** 无崩溃（Crash Rate = 0）、无 OOM 闪退、进程保活成功率 **100%**。
4. **整句识别与翻译可用度**：中/英/日/韩/粤 5 语种标准测试集上，ASR 字符错误率（CER/WER）**≤ 12%**，翻译核心语义完整达标率（人工评测 ≥ 4/5 分）**≥ 85%**。
5. **音频路由隔离率**：连接市售主流夹耳式蓝牙耳机启动听译后，强制保持“手机内置麦采集 + 蓝牙 A2DP 输出”成功率 **100%**（绝不回退至 HFP 窄带通话模式）。

---

## 2. User Experience & Functionality（用户体验与功能需求）

### 2.1 User Personas（目标用户画像）
- **Persona A — 跨语种学习/参会者（单人听译）**：需要听外语讲座、国际会议、外语课程或线上会议。习惯佩戴轻便透气的夹耳式耳机，将手机息屏放在桌面收音，一边听现场原声一边听耳机里的中文整句译文。
- **Persona B — 涉外沟通/旅行者（面对面单向听译）**：与外语母语者 1v1 交流（如出国旅行、日常外企沟通），自身具备基础口语表达能力或无需外放翻译，只需戴着耳机精准听懂对方外语，同时不希望自己开口说话时耳机里回放干扰语音。

### 2.2 User Stories & Acceptance Criteria（用户故事与验收标准）

#### Story 1：离线模型按需下载与管理
> **As a** 用户，**I want to** 先安装轻量 App 再按需下载所需离线模型，**so that** 我不用初次下载上 GB 的巨型安装包，且可随时管理本地存储空间。

**Acceptance Criteria**:
- 初始安装包（APK）体积 **≤ 80 MB**（不含大型 AI 权重）。
- 首次启动进入“模型管理中心”，清晰展示各模块体积、校验状态与必要性：
  - 必选核心包：`Silero-VAD`（< 5 MB）、`SenseVoice-Small INT8`（~230 MB）、`3D-Speaker CAM++`（~30 MB）、`HY-MT3-1.8B INT4`（~1.0 GB）。
  - 按需语音包：`Kokoro-82M`（中/英/日/韩，~100–160 MB）、`VITS-粤语`（~40 MB）。
- 支持断点续传、SHA-256 完整性校验、Wi-Fi 提醒及单个模型删除重下；所有必选模型就绪前，“开始听译”按钮置灰并引导下载。

#### Story 2：5 秒本人声纹注册与管理
> **As a** 使用者，**I want to** 通过朗读一段 5 秒短句录入我的声纹，**so that** App 能认出是我自己在说话，避免把我自己的话翻译播报进耳机。

**Acceptance Criteria**:
- 引导页提供一段固定中文/英文提示语，录音时长 **4–6 秒**；若环境信噪比过低或有效人声 < 3 秒，给出明确重录提示。
- 在本地通过 `CAM++` 提取声纹 Embedding 向量（≤ 2 KB）并持久化存储在 App 私有目录，原始注册录音立即销毁。
- 支持随时“重新录入声纹”、“关闭/开启本人声纹过滤”以及“调整匹配灵敏度（宽松/标准/严格）”。
- **未注册降级路径**：若用户跳过声纹注册，系统自动降级为基于 `SenseVoice` 语种识别（LID）的过滤模式（即说出与“目标听译语言”一致的语句时默认不播报）。

#### Story 3：一键开启全离线整句听译（前台 & 息屏）
> **As a** 佩戴夹耳式蓝牙耳机的用户，**I want to** 把手机放桌上（甚至息屏）一键开启听译，**so that** 对方每说完一句外语，我的耳机就能清晰播报完整通顺的译文。

**Acceptance Criteria**:
- 用户可选择**目标听译语言**（默认中文，支持中/英/日/韩/粤互选），源语言默认设为“自动识别（中/英/日/韩/粤）”。
- 点击“开始听译”后，强制锁定音频路由：**输入源 = 手机内置麦克风（16 kHz / 16-bit PCM）**，**输出源 = 已连接的蓝牙耳机 A2DP 媒体通道**（若未连接蓝牙耳机，弹窗提示连接或确认改用有线/听筒）。
- 严格执行**整句精准切分**：VAD 检测到持续静音 **≥ 800 ms** 判定句尾；若发言人连续不停顿超过 **15 秒**，触发安全兜底强制切分（在最近能量低谷处切段），防止队列卡死。
- 当 `CAM++` 声纹（或降级 LID）判定说话人为**本人**：跳过翻译和 TTS 播报，仅将 ASR 原文标记为“我”展示在字幕流中。
- 当判定说话人为**对方**：将完整句文本送入 `HY-MT3-1.8B` 翻译，译文生成后立刻送入 TTS 合成并通过 A2DP 队列顺序播报至耳机（新译文排队播放，不互相打断重叠）。
- **息屏保活**：启动听译后常驻 Android 前台通知栏（显示“离线听译中”与快捷暂停/停止按钮），手机锁屏或切换至后台 App 后听译持续稳定运行。

#### Story 4：实时双语字幕流
> **As a** 用户，**I want to** 在手机屏幕上实时看到区分“我”和“对方”的原文与译文气泡，**so that** 我在漏听或遇到专有名词时可以随时扫一眼屏幕核对。

**Acceptance Criteria**:
- 对话流以聊天气泡形态实时滚动：
  - **对方气泡（左对齐）**：显示语种标签（如 `EN` / `JA`）+ 原文 + 高亮译文，译文正在生成时展示加载态占位。
  - **本人气泡（右对齐）**：显示“我”标签 + 原文（不显示译文、不触发播报）。
- 支持用户向上滑动回看当前会话内容（上滑暂停自动滚底，提供“回到底部”悬浮按钮）。
- 支持一键清空当前屏幕会话或暂停/恢复拾音。

### 2.3 Non-Goals（MVP 明确不做项）
为防止范围蔓延、保护首版交付周期，以下内容明确排除在 MVP 之外：
- **不做硬件/固件研发**：不开发定制蓝牙耳机、不写蓝牙私有 BLE 录音协议。
- **不接任何云端 API**：无联网翻译、无云端 ASR/TTS 回退、无账号登录系统。
- **不做面对面双向外放 / 双人分声道**：MVP 仅支持“使用者本人戴耳机单向听译”，不支持手机扬声器外放外语给对方，也不支持 A2DP 左/右声道一人一只耳机分轨。
- **不做极速逐词边说边译**：不做意群实时改写（Local Agreement），专注整句精准翻译体验。
- **不包含增值辅助模块（留作 v1.1）**：术语表自定义干预、历史对话持久化存档与 Markdown/TXT 导出、多人圆桌（3 人以上 Speaker A/B/C 聚类标注）。
- **不做跨平台与低端机兼容**：MVP 不支持 iOS，不承诺适配 8 GB 及以下内存 Android 设备。

---

## 3. AI System Requirements（端侧 AI 系统规格）

### 3.1 端侧模型清单与资源预算

| 模块 | 选定模型 | 推理引擎 | 磁盘占用 | 峰值内存（RAM） | 职责与输入/输出 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **VAD 端点检测** | `Silero-VAD v5` | `sherpa-onnx` (CPU) | ~2 MB | ~15 MB | 输入 16 kHz PCM 32 ms 帧；输出语音起止边界（静音 ≥ 800 ms 切句，上限 15 s） |
| **声纹分离** | 阿里 `3D-Speaker (CAM++)` | `sherpa-onnx` (CPU) | ~28 MB | ~40 MB | 输入整句音频（取前 1.5–4 s 有效人声）；输出 192/512 维声纹向量，与注册向量算余弦相似度 |
| **多语种 ASR** | 阿里 `SenseVoice-Small (INT8)` | `sherpa-onnx` (CPU/NNAPI) | ~230 MB | ~320 MB | 输入完整单句音频；输出带标点原文 + 语种标签（`zh/en/ja/ko/yue`） |
| **核心翻译** | **`Hy-MT3-1.8B-imatrix-IQ2_M.gguf`**<br>（ModelScope `chosenecho/Hy-MT3-1.8B-GGUF`） | `llama.cpp` JNI (`hy_mt_jni.cpp`) | **666 MB** | **~0.9–1.0 GB** | 基于 FLORES-200 多语种 imatrix 校准；2-bit 黄金甜蜜点，实测英/日/韩/粤/中五语种准确，PC Vulkan 单句推理仅 **248 ms** |
| **主力 TTS** | **`MeloTTS` (`vits-melo-tts-zh_en`, FP32)** | `sherpa-onnx` (CPU) | ~170 MB | ~260 MB | 44.1 kHz 温润自然音色、自带中英混读与多音字消歧；采用**标点子句流式合成**，首短句出音后立刻播报，消除长句等待 |
| **极速/高温兜底 TTS** | **`Matcha-TTS + Vocos-22kHz` (FP32)** | `sherpa-onnx` (CPU) | ~123 MB | ~160 MB | 实测 CPU 上 RTF 仅 **0.041**（9 秒音频合成仅 384 ms），用于机身高温降级或极致低延迟模式兜底 |
| **整机合计** | — | — | **~1.09 GB（必选）** | **~1.6–1.8 GB** | 12 GB+ 机型极度充裕，且凭借 `IQ2_M` 仅 666 MB 的体积，已天然具备向下兼容 8 GB 机型的余量 |

> *注（`Hy-MT3-1.8B` 架构与 `AngelSlim 1.25-bit` 选型原则）*：
> 1. 根据 ModelScope 官方 `config.json`，`Hy-MT3-1.8B` 基于 `HunYuanDenseV1ForCausalLM`（`hidden_size=2048`、`32` 层、`16` Query Head / `4` KV Head GQA、`vocab_size=120818`、`tie_word_embeddings=true`），KV Cache 极小，非常适合手机端部署。
> 2. 使用腾讯官方压缩库 **`AngelSlim`** 进行 **1.25-bit 超低比特量化**时，由于词表 Embedding（约 247M 参数）通常需保留较高精度，整包体积预计可压至 **450–600 MB**（相比 INT4 省约 50% 内存与下载流量）。
> 3. **准入门槛（Phase 0 必测）**：仅当 1.25-bit 权重满足两个条件时设为默认档——① 具备 Android ARM CPU/GPU 原生低比特解包算子（实测解码速度不劣于 INT4/Q4_K_M）；② 在官方 `TransRubric` 评测上对比 BF16/INT4 质量损失 **≤ 3 分（满分 100）**。否则默认采用 `INT4 / Q4_K_M` 稳定档。

### 3.2 说话人判定逻辑（CAM++ + LID 联合决策）
每当 VAD 切出一条完整语音段 $S$，并行执行 `CAM++` 声纹比对与 `SenseVoice-Small` 识别：
1. **已注册本人声纹**：
   - 计算余弦相似度 $sim = \cos(v_S, v_{\text{user}})$。
   - 若 $sim \ge \theta_{\text{high}}$（默认 `0.55`）→ 判定为 **本人**（忽略翻译播报，仅显示原文气泡）。
   - 若 $\theta_{\text{low}} \le sim < \theta_{\text{high}}$（灰区 `0.40–0.55`，常见于短句 < 1.2s 或距离变化）→ 结合 `SenseVoice` 的语种标签 `LID` 辅助裁决：若 `LID == 目标听译语言` 则判为本人，否则判为对方。
   - 若 $sim < \theta_{\text{low}}$ → 判定为 **对方**（触发翻译与耳机播报）。
2. **未注册本人声纹（降级模式）**：
   - 若 `LID == 目标听译语言` → 判为无需翻译（仅记原文气泡）；
   - 若 `LID != 目标听译语言` → 判为对方（触发翻译与耳机播报）。

### 3.3 翻译 Prompt 与上下文窗口规范（对齐 Hy-MT3 官方模板）
- **无默认 System Prompt**：遵循 `Hy-MT3-1.8B` 官方规范，直接通过 `user` 消息输入翻译指令：
  - **无上下文默认模板**：
    `将以下文本翻译为 {target_lang}，注意只需要输出翻译后的结果，不要额外解释：\n\n{source_text}`
  - **带对话上下文模板（推荐主用）**：
    `【背景信息】\n{last_2_turns_context}\n\n请结合背景信息将以下文本翻译为 {target_lang}，注意只需要输出翻译后的结果，不要额外解释。\n\n【待翻译文本】\n{source_text}`
- **上下文记忆**：维护最近 **2 轮（最多 200 tokens）** 的对话滑动历史，保持代词指代与话题一致性；超过 60 秒无新对话自动清空上下文防串题。
- **推理参数**：官方基线为 `temperature=0.7, top_p=0.6, top_k=20, repetition_penalty=1.05`；面向端侧同传稳定性，Phase 0 将同步对比低温确定性档（`temperature=0.1–0.3`）与官方默认档，单句限制 `max_new_tokens=256`。

### 3.4 Evaluation Strategy（AI 质量与性能评测方案）
在进入内测前，必须通过以下离线自动化基准测试集验收：
1. **声纹分离评测集**：录制 50 段真实双人对话（含安静室、60 dB 咖啡厅底噪、中英夹杂、短句“OK/对的”），验证本人误播率 ≤ 5%、对方漏播率 ≤ 5%。
2. **多语种听译与量化对比评测集**：准备中/英/日/韩/粤各 30 句（共 150 句，含日常对话与技术演讲长句），结合官方开源的 **`TransRubric`** 自动评分套件与人工抽检：
   - `SenseVoice-Small` CER/WER ≤ 12%，语种识别准确率 ≥ 95%；
   - 对 `Hy-MT3-1.8B` 的 **BF16 基线 vs INT4 (Q4_K_M) vs AngelSlim 1.25-bit** 做横向打分，目标选定档位 `TransRubric` 均分相对 BF16 降幅 ≤ 3 分（满分 100），人工 5 分制打分 ≥ 4 分占比 ≥ 85%。
3. **端到端性能与烤机基准**：在骁龙 8 Gen 2（12 GB RAM）真机上跑 60 分钟循环测试音频，记录每段耗时分布（目标：VAD 句尾 → ASR ≤ 300 ms → 翻译 ≤ 1000 ms → TTS 首包 ≤ 400 ms → 播放起音 ≤ 2.5 s P50 / ≤ 3.5 s P95），同时监控 SoC 温度与掉电速率（目标每小时耗电 ≤ 20%）。

---

## 4. Technical Specifications（技术架构规格）

### 4.1 总体软件架构与线程数据流

```text
[UI Layer - Jetpack Compose]
  ├── 主界面：实时双语字幕流、目标语选择、启停/暂停控制、蓝牙状态栏
  ├── 声纹页：5 秒录音注册、灵敏度滑块
  └── 模型页：下载进度、磁盘占用、SHA-256 校验与清理
           ▲ (StateFlow / SharedFlow)
           │
[Foreground Service - TranslationService] (foregroundServiceType="microphone|mediaPlayback")
  ├── AudioCaptureThread (高优先级)
  │     └── AudioRecord (锁死 TYPE_BUILTIN_MIC, 16kHz PCM) → RingBuffer
  ├── VadWorker (单线程)
  │     └── Silero-VAD 切分整句 AudioSegment (静音>=800ms / 最大15s)
  ├── RecognitionWorker (协程/线程池, 并行)
  │     ├── CAM++ (sherpa-onnx JNI) → SpeakerScore
  │     └── SenseVoice-Small (sherpa-onnx JNI) → Text + LID
  ├── TranslationWorker (单线程严格保序 + 限长队列)
  │     └── HY-MT3-1.8B INT4 (llama.cpp / MNN JNI, GPU/NPU 加速) → TranslatedText
  └── TtsPlaybackWorker (单线程顺序消费)
        └── Kokoro-82M / VITS (sherpa-onnx JNI) → AudioTrack (USAGE_MEDIA → 蓝牙 A2DP)
```

### 4.2 关键 Android 系统集成点
1. **强制音频路由锁死（核心防坑）**：
   - **录音端**：遍历 `AudioManager.getDevices(GET_DEVICES_INPUTS)` 找到 `AudioDeviceInfo.TYPE_BUILTIN_MIC`，调用 `AudioRecord.setPreferredDevice(builtInMic)`，并选用 `MediaRecorder.AudioSource.UNPROCESSED`（或 `VOICE_RECOGNITION` 禁用系统自动切换蓝牙 SCO）。
   - **播放端**：`AudioTrack` 配置 `AudioAttributes.USAGE_MEDIA` + `CONTENT_TYPE_SPEECH`，严禁调用 `startBluetoothSco()` 或将 `AudioManager.mode` 设为 `MODE_IN_COMMUNICATION`，确保蓝牙始终维持在高质量 **A2DP** 通道。
   - **设备热插拔监听**：注册 `AudioDeviceCallback`，蓝牙耳机断开时自动暂停播报并在通知栏/界面提示，重连后自动恢复。
2. **后台保活与功耗控制**：
   - 使用 `ForegroundService`（声明 `FOREGROUND_SERVICE_MICROPHONE` 与 `FOREGROUND_SERVICE_MEDIA_PLAYBACK` 权限）+ `PARTIAL_WAKE_LOCK`（仅在翻译会话激活期间持有，停止即释放）。
   - **VAD 零空转休眠**：静音期间仅运行极低功耗的 `Silero-VAD`（CPU 占用 < 2%），`HY-MT3-1.8B` 与 `TTS` 完全不占用算力，大幅延缓手机发热。
   - **背压保护（Backpressure）**：若发言人语速极快导致翻译队列积压超过 3 句，界面提示“语速过快”并可丢弃过期超过 10 秒的音频播报（但保留文字字幕），防止延迟越滚越大。
3. **高温降级机制**：
   - 监听 Android `PowerManager.OnThermalStatusChangedListener`：当机身温度达到 `THERMAL_STATUS_MODERATE / SEVERE` 时，自动将 TTS 从 `Kokoro-82M` 降级为更轻量的 `VITS`，并限制翻译推理线程数以防系统强杀进程。

### 4.3 Security & Privacy（安全与隐私合规）
- **100% 本地闭环**：应用权限仅申请 `RECORD_AUDIO`、`BLUETOOTH_CONNECT`、`POST_NOTIFICATIONS`、`FOREGROUND_SERVICE*`；除“模型管理中心”下载公开模型文件外，**听译运行期间零网络请求**。
- **零音频落盘**：麦克风实时音频仅存于内存环形缓冲区，处理完毕即覆写释放，绝不写入本地录音文件。
- **声纹数据保护**：本人声纹仅以不可逆数学向量（Embedding）形式加密存储于 Android App 私有沙盒（`Context.filesDir`），支持一键彻底清除。

---

## 5. Risks & Roadmap（风险分析与迭代路线图）

### 5.1 Phased Rollout（分阶段交付路线）

| 阶段 | 周期估算 | 核心交付目标 | 里程碑验收标准 |
| :--- | :--- | :--- | :--- |
| **Phase 0：端侧核心跑通（PoC）** | 第 1–2 周 | 在 Android 真机跑通 `sherpa-onnx`（VAD+SenseVoice+CAM+++Kokoro）与 `HY-MT3-1.8B INT4` JNI 推理，完成 A2DP + 内置麦路由验证 | 真机实测单句端到端延迟 ≤ 3.5 s，确认不触发 HFP 切换 |
| **Phase 1：MVP 完整版（v1.0）** | 第 3–6 周 | 完成模型下载中心、5 秒声纹注册、整句精准听译流水线、实时双语字幕流、息屏前台服务保活与全套基准测试 | 达成第 1 节全部 5 项 KPI，完成 60 分钟飞行模式息屏烤机 |
| **Phase 2：体验增强版（v1.1）** | 第 7–10 周 | 接入 HY-MT 原生**术语表干预**、本地会话历史存档与 Markdown 导出、新增“极速意群档”开关、扩展支持 8 GB RAM 机型降级适配 | 专业术语翻译准确率提升 ≥ 20%，8 GB 机型可稳定运行 30 分钟 |
| **Phase 3：多场景扩展（v2.0）** | 后续规划 | 增加面对面双向交互（手机外放门控 / 夹耳式 L-R 分声道模式）、多人会议 3+ 角色分离纪要、iOS 版本 | 支持多模式自由切换 |

### 5.2 Technical Risks & Mitigation（核心技术风险与对策）

| 风险项 | 严重度 | 触发原因 | 缓解与兜底策略 |
| :--- | :---: | :--- | :--- |
| **部分定制安卓 ROM 强行劫持蓝牙录音至 HFP** | 高 | 华为/小米/三星部分机型在蓝牙连接时，对 `AudioRecord` 自动路由策略不一致 | 优先使用 `setPreferredDevice(TYPE_BUILTIN_MIC)` + `UNPROCESSED` 音源；增加音频诊断页实时展示当前生效的 Input/Output 设备名称，并提供手动切换音源兜底 |
| **短句声纹分离误判（如对方/自己说“OK/嗯/谢谢”）** | 中高 | 语音 < 1 秒时 `CAM++` 提取的声纹特征区分度明显下降 | 引入“相似度灰区 + `SenseVoice` 语种标签联合裁决”；对 < 0.8 秒的极短填充词默认降低触发门槛避免误播 |
| **连续运行 30 分钟后 SoC 过热降频导致延迟突破 4 秒** | 中高 | `HY-MT3-1.8B` 高频调用手机 GPU/大核 CPU 产热集中 | 依赖整句 VAD 停顿实现间歇推理（非连续满载）；接入 `ThermalStatus` 监听器自动将 TTS 降级为轻量 VITS 并动态调整线程亲和性 |
| **国产安卓系统后台强杀前台服务（息屏断连）** | 中 | 息屏后系统省电策略回收大内存（> 2 GB）前台服务 | 引导用户在首次使用时将 App 加入“电池优化白名单”；前台服务绑定持久化通知并做好状态恢复 |
| **`Hy-MT3-1.8B` 1.25-bit 端侧算子缺失或精度退化** | 中高 | `AngelSlim` 1.25-bit 若缺乏 Android ARM 原生低比特解包 Kernel，反量化计算可能比 INT4 更慢；且 1.8B 极低比特量化在日韩/长句上有漏译风险 | Phase 0 第一周同时构建 `AngelSlim 1.25-bit` 与 `INT4 (Q4_K_M)` 双权重，在真机实测 `llama.cpp / MNN` 吐字速度（TPS）并用 `TransRubric` 对比打分；1.25-bit 不达标则无缝切回 INT4 保底档 |
