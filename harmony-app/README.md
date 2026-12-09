# 离线同传 · HarmonyOS

本目录是 HarmonyOS 7 / SDK 26.0.0 的 ArkUI 应用。识别、翻译和播报在本机处理；首次取得模型需要网络或本地模型文件。构建脚本面向 **Windows + DevEco Studio**。下列命令从仓库根目录执行。

## 实际运行路径

| 功能 | 当前实现与边界 |
| --- | --- |
| 语音识别 | Fun-ASR-MLT-Nano-2512：ONNX Runtime 编码器 + llama.cpp 加载 Qwen3 GGUF 解码器。不是 SenseVoice；也不能因为手机有 NPU 就把 ASR 标为 NPU。 |
| 翻译 | Hy-MT3-1.8B GGUF，通过同一版本的 llama.cpp 在 CPU 上运行。默认模型清单为 Q4_K_M。 |
| 断句、说话人 | Silero VAD、说话人分割与 CAM++。可选的、与设备匹配的 CAM++ OMC 走 NNRt；否则尝试 ONNX。以真机实际后端为准。 |
| 播报 | 目标语为中文或英文时，使用 sherpa_onnx 1.13.3 的离线 Kokoro。其他目标语显示字幕。不调用系统 TTS / Core Speech Kit。 |
| 音频路由 | 录音优先选择内置麦克风；播报创建媒体 AudioRenderer，**输出由系统选择**。不保证只走耳机，拔下耳机后有可能外放。 |

启动录音要求 ASR 和翻译引擎实际初始化成功；文件存在不等于可推理。Kokoro 不就绪时仍可使用字幕：打开应用、开始会话均不弹播报提示；实际触发播报而模型仍未就绪时，工作区才在**计时器下方**短暂显示「播报模型正在准备」。

## 从干净检出构建

准备 Git、DevEco Studio（包含 SDK 26.0.0 的 OHOS Native 工具链、Node、Hvigor、ohpm），将 `devecocli` 加入 PATH。第一次原生构建需要能访问上游 llama.cpp，ARM KleidiAI 依赖也由固定源码的 CMake 声明。Harmony 构建的镜像目录需要是可写的纯英文路径；可用 `-DevEcoRoot`、`-CacheRoot`（原生）或 `-ShadowRoot`（HAP/测试）指定目录。

```powershell
.\harmony-app\build_native_ohos.ps1            # 先编译 arm64-v8a 与 x86_64
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action lint
.\harmony-app\build_harmony.ps1 -Action run -Device "<设备标识>"
```

llama.cpp 精确版本在 [tools/llama-revision.txt](tools/llama-revision.txt)；它提供 Fun-ASR 混合 token / embedding batch 所需接口。缓存不是任意本地源码：缺少头文件、SHA 不符、工作区有未提交改动、下载/配置/编译/裁剪失败都会报错。所有选定 ABI 编译完成后才将库复制到 `entry/libs/<abi>/liboffline_ai_napi.so`。HAP 在 `entry/build/default/outputs/default/`；安装真机前在本地 DevEco 工程配置有效调试签名，不提交签名材料。

## 测试：三种证据分开记录

**1. 无设备宿主回归（Linux）**：安装 Python 3、Node 24+、Git、CMake 3.22.1+、C++17 编译器。运行下列入口，覆盖会话、音频/播报、识别/翻译管线、真实 C++ 后处理、构建门禁及随包语音资源。可用 `CMAKE`、`CXX` 指定命令；可选 `PWSH` 指定 PowerShell 7 运行包装脚本故障注入。宿主测试替换了设备/模型依赖，不能证明 HAP 能启动或能听见声音。

```sh
python3 harmony-app/tools/run_host_tests.py
```

**2. 官方 ArkTS 本地测试（Windows + DevEco）**：不需私人 Python 脚本，也不需要设备。脚本在专用镜像目录执行 `ohpm install`，调用 SDK 自带的 Hvigor 运行 `entry/src/test/List.test.ets` 注册的 Hypium 用例。旧报告会先清掉；命令失败、没有新报告、零用例、失败或跳过都不是通过。终端输出实际结果及 `entry/.test/default/intermediates/test/coverage_data/test_result.txt` 的完整路径。[华为本地测试说明](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ide-local-test/)

```powershell
.\harmony-app\build_harmony.ps1 -Action test
```

**3. 真机验收**：下列操作只在有权限的测试机上进行，使用非敏感语音。保存源码提交、设备/系统版本、实际后端和结果；没有运行的项不得标为通过。

- **首装 Kokoro**：新装 HAP，不手工拷贝 TTS 资源。在「设置 → 离线语音与翻译包」下载「离线语音播报包（Kokoro）」。该包需 `model.int8.onnx`、`voices.bin`、`tokens.txt`、中/英两份 lexicon、`date-zh.fst`、`number-zh.fst`、`phone-zh.fst`；eSpeak 音素数据由 HAP 内的 `rawfile/espeak-ng-data.zip` 解至 `models/kokoro-tts/espeak-ng-data/`。下载完成标记不等于引擎已加载。在「设置 → 更多 → 高级选项」查看播报后端，再到「设置 → 播报音色」分别试听中、英文并确认真有声音。
- **旧包升级、离线重启**：在保留旧三文件语音包的测试安装上覆盖安装新 HAP。缺词典、FST 时不应认定引擎已就绪；在 App 中补下载，不从开发机推 TTS 资源。完全关闭 App、断网、重开，再次试听中英文；打开自动播报并触发一条翻译，核实音序与字幕。单独验证缺少/无法解压 eSpeak 时不会误报就绪，恢复完整资源后能重新初始化。可用 `python harmony-app/tests/verify-kokoro-resources.py --hap <实际HAP路径>` 辅查打包资源；不能替代听感验收。
- **计时器提示与路由**：仅备齐可用 ASR/翻译，故意暂不安装 Kokoro。开会话不弹提示、字幕正常；触发一条中/英文自动播报或手动重播时在计时器下方出现「播报模型正在准备」，而非启动页常驻横幅。关闭自动播报不应因字幕生成而提示；选择不支持播报的目标语时同样不提示。准备就绪后验证自动播报、手动打断、播完后下一句；分别在系统扬声器、连接耳机和播放过程中拔出耳机三种情况下，用非敏感样句记录实际路由。
- **全流程模型**：Fun-ASR 清单目前没有这两个文件的下载 URL。可自行准备 `encoder_adaptor.int8.onnx` 和 `funasr-qwen3-0.6b-q8_0.gguf`，将其放入应用的 `files/models/funasr-mlt-nano/`；调试安装可用 `push_models_hdc.ps1 -TargetSerial "<序列号>" -FunAsrOutDir "<明确的本机路径>" -OmcDir ""`。Hy-MT3 在模型页下载。首次录音授权后说一个已知句子，同时检查非空转录和合理的译文，不能用 HAP 打包成功替代此项。

## Mate 80 基准：当前源代码 + 实际模型

需要可用的 HDC、足够的设备临时空间、**OHOS arm64** 的 `libonnxruntime.so`、真实模型与至少一个 **16 kHz、单声道、PCM16** 的有声 WAV。不要提供私人对话；结果文件会记录转录文本。用自己的文件路径替换示例：

```powershell
.\harmony-app\tools\run_mate80_bench.ps1 `
  -TargetSerial "<hdc list targets 中的设备>" `
  -EncoderOnnx "D:\models\encoder_adaptor.int8.onnx" `
  -AsrGguf "D:\models\funasr-qwen3-0.6b-q8_0.gguf" `
  -MtGguf "D:\models\Hy-MT3-1.8B-Q4_K_M.gguf" `
  -CamppOnnx "D:\models\3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx" `
  -OrtSo "D:\ohos-arm64\libonnxruntime.so" -Wav @("D:\fixtures\sample.wav")
```

脚本用本次检出的 Fun-ASR、翻译和 CAM++ 生产实现重编 `bench_mate80`，不采用预存基准二进制；推到独立测试目录，远端核对 SHA-256 后运行探测、ASR、翻译和 CAM++（ONNX 路径），最后清理自己的目录。不安装 HAP，不修改应用模型。非空转录/翻译、非空声纹及程序退出码是最低门槛，不代表模型准确率达标。每次日志单独保存在 `harmony-app/build/bench-results/`，包含代码修订/修改状态、输入摘要、实际后端、分阶段耗时。不要把无设备时的主机探测当作 Mate 80 性能。
