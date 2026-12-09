# 离线同传 · HarmonyOS

本目录是 HarmonyOS 7 / SDK 26.0.0 的 ArkUI 应用。识别、翻译和外语播报在本机处理；中文播报依赖系统可用音色。首次取得模型需要网络或本地模型文件。构建脚本面向 **Windows + DevEco Studio**。下列命令从仓库根目录执行。

## 实际运行路径

| 功能 | 当前实现与边界 |
| --- | --- |
| 语音识别 | Qwen3-ASR-0.6B：llama.cpp 加载 Q8_0 解码器及配套的 Q8_0 声音编码器（mmproj）。与旧 FunASR 的 GGUF、ONNX/OMC 不兼容。不据此宣称 NPU 加速或真机实时性能。 |
| 翻译 | Hy-MT3-1.8B GGUF，通过同一版本的 llama.cpp 在 CPU 上运行。默认模型清单为 Q4_K_M。 |
| 断句、说话人 | Silero VAD、说话人分割与 CAM++。可选的、与设备匹配的 CAM++ OMC 走 NNRt；否则尝试 ONNX。以真机实际后端为准。 |
| 播报 | 中文由系统 CoreSpeechKit 播报；英、日、韩、法、德、西、俄、葡、意、越语用本地 Supertonic 3。其他目标语仅显示字幕。 |
| 音频路由 | 录音优先选择内置麦克风；播报创建媒体 AudioRenderer，**输出由系统选择**。不保证只走耳机，拔下耳机后有可能外放。 |

启动录音要求 ASR 和翻译引擎实际初始化成功；文件存在不等于可推理。播报引擎不就绪时仍可使用字幕：打开应用、开始会话均不弹播报提示；实际触发播报而模型仍未就绪时，工作区才在**计时器下方**短暂显示「播报模型正在准备」。

## 从干净检出构建

准备 Git、DevEco Studio（包含 SDK 26.0.0 的 OHOS Native 工具链、Node、Hvigor、ohpm），将 `devecocli` 加入 PATH。第一次原生构建需要能访问上游 llama.cpp，ARM KleidiAI 依赖也由固定源码的 CMake 声明。Harmony 构建的镜像目录需要是可写的纯英文路径；可用 `-DevEcoRoot`、`-CacheRoot`（原生）或 `-ShadowRoot`（HAP/测试）指定目录。

```powershell
.\harmony-app\build_native_ohos.ps1            # 先编译 arm64-v8a 与 x86_64
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action lint
.\harmony-app\build_harmony.ps1 -Action run -Device "<设备标识>"
```

llama.cpp 精确版本在 [tools/llama-revision.txt](tools/llama-revision.txt)；ASR 需要其中的多模态音频接口（mtmd），只有通用文本 GGUF 后端不够。缓存不是任意本地源码：缺少头文件、SHA 不符、工作区有未提交改动、下载/配置/编译/裁剪失败都会报错。所有选定 ABI 编译完成后才将库复制到 `entry/libs/<abi>/liboffline_ai_napi.so`。HAP 在 `entry/build/default/outputs/default/`；安装真机前在本地 DevEco 工程配置有效调试签名，不提交签名材料。

## Hypium 与真机验收

**官方 ArkTS 本地测试（Windows + DevEco）**：不需私人 Python 脚本，也不需要设备。脚本在专用镜像目录执行 `ohpm install`，调用 SDK 自带的 Hvigor 运行 `entry/src/test/List.test.ets` 注册的 Hypium 用例。旧报告会先清掉；命令失败、没有新报告、零用例、失败或跳过都不是通过。终端输出实际结果及 `entry/.test/default/intermediates/test/coverage_data/test_result.txt` 的完整路径。[华为本地测试说明](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ide-local-test/)

```powershell
.\harmony-app\build_harmony.ps1 -Action test
```

**真机验收**：下列操作只在有权限的测试机上进行，使用非敏感语音。保存源码提交、设备/系统版本、实际后端和结果；没有运行的项不得标为通过。

- **播报与离线重启**：在「设置 → 离线语音与翻译包」下载「多语种离线语音包（Supertonic 3）」。下载完成后在「设置 → 播报音色」试听英文，再断网冷启动重试。单独验证中文系统音色；不把外语模型文件就绪当作中文系统播报就绪。
- **计时器提示与路由**：备齐 ASR/翻译但不下载 Supertonic，目标语选英文。进入会话只显示正常字幕；触发自动或手动英文播报时，计时器下方才显示「播报模型正在准备」。补齐模型并确认引擎就绪后再验证自动播报、手动打断、播完后下一句、连接和拔下耳机等情况下的实际路由。
- **全流程模型**：在「设置 → 离线语音与翻译包」下载「多语种听写（Qwen3-ASR-0.6B）」和翻译包。只有下面两份 ASR 文件都到位，才会标为已下载。首次录音授权后用非敏感语句确认能看到转录和译文；HAP 打包成功不能替代上机验收。

### Qwen3-ASR 资产（应用下载或调试侧载）

来源：[ggml-org 发布的固定 GGUF 版本](https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF/tree/b98bf4381df3b400b929dcaff0dc83b6dafe221b)。以下两份合计 1,019,142,080 字节。应用内下载会核对 SHA-256 后再移入模型目录；启动时只检查文件长度，不每次重算近 1 GB 的摘要。

| 文件 | 字节 | SHA-256 |
| --- | ---: | --- |
| `Qwen3-ASR-0.6B-Q8_0.gguf` | 804749536 | `05c9e10cecb37f6fc0cac0e786195dba82f12c15021f0b8a09473dbf3b6f090d` |
| `mmproj-Qwen3-ASR-0.6B-Q8_0.gguf` | 214392544 | `3b5e371a03e7d14bc1b5a66f38ff3c5eec3a99b3f96deb72b3814da9adafb16d` |

离线侧载时，将两份原名文件放在开发机同一目录。启动已安装的调试版后执行：

```powershell
.\harmony-app\push_models_hdc.ps1 -OnlyAsr -TargetSerial "<序列号>" -QwenAsrDir "D:\models\qwen3-asr-0.6b"
```

脚本在开发机校验两份文件再传到应用的 `files/models/qwen3-asr-0.6b/b98bf4381df3b400b929dcaff0dc83b6dafe221b/`，不覆盖翻译、TTS 或旧 FunASR 缓存。重开模型页后即可看到识别包状态。

### 可选：生成 CAM++ 声纹模型的麒麟 OMC

[保留的转换脚本](tools/convert_to_kirin9030_omc.sh) 只转换 CAM++，不转换 Qwen3-ASR。使用 Linux/WSL2 和华为 CANN 9.2.0 Mobile Station；在仓库根目录运行以下命令，将路径换成自己的 CAM++ ONNX 目录及输出目录：

```bash
bash harmony-app/tools/convert_to_kirin9030_omc.sh "/path/to/campp-model" "/path/to/omc-output"
```

如需指定输入文件可设 `CAMPP_ONNX`。生成 `campp/campplus_3s.omc` 后，可以在 Windows 调试侧载命令中用 `-OmcDir` 指向 `omc-output` 本身。不要加 `-OnlyAsr`，该选项只侧载 Qwen3-ASR。是否实际走 NNRt 以设备后端为准；未准备 OMC 仍可用 CAM++ ONNX。

## 历史性能记录

旧 FunASR 的独立 Mate 80 基准和导出、转换工具已移除。既有数据仅作为[旧版架构文档](./鸿蒙端侧后端产品与架构设计文档.md)第七节中的历史记录，不代表 Qwen3-ASR 的速度、准确率或 NPU 能力。当前版本请以[真机验收](#hypium-与真机验收)为准。
