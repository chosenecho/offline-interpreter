# HarmonyOS 构建与验收

[产品与工程设计](../DESIGN.md) · [使用与数据](../README.md#首次准备) · [测试与验收](#应用测试与验收)

以下命令在应用仓库根目录的 Windows PowerShell 中运行。使用 Git、Python 3.10+、DevEco Studio 和 OpenHarmony Native SDK 26。默认安装路径为 `C:\Program Files\Huawei\DevEco Studio`，可用 `-DevEcoRoot` 覆盖。构建脚本在独立工程中执行 Hvigor。首次获取依赖需要联网，不需要手机或模型。

## 从锁定源码构建

```powershell
python -B tools/engine.py --fetch
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a -AdaptiveArm -CacheRoot C:\Temp\oi-native
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action test
```

原生构建读取 [engine.lock.json](../engine.lock.json)，生成 `harmony-app/entry/libs/offline-interpreter.har`。普通构建输出在 `harmony-app/entry/build/default/outputs/default/`。真机安装前在 DevEco Studio 配置本地签名，不提交签名材料。

- `-AdaptiveArm` 同时打包 ARM64 通用库和 KleidiAI 加速库。省略该选项使用通用 CPU 实现。
- 同时构建 x86_64 时省略 `-Targets`，后续构建和测试都传 `-Abi all`。
- Ninja 报路径超过 260 字符时缩短 `-CacheRoot`。应用构建路径含非 ASCII 字符时，用 `-ShadowRoot` 指定独立的短英文目录。

## 更新引擎

1. 将锁文件的 `revision` 改为审核过的完整提交号，核对该提交的 `harmony/sdk/oh-package.json5` 包名和版本。相同的版本号可能对应不同的源码。
2. 确认没有设置 `OI_ENGINE_ROOT`。运行 `python -B tools/engine.py --check-main` 核对主线，再按上节重新构建。引擎检出缓存位于用户目录的 `.cache/oi-engine/<提交号>`。
3. 使用新 HAR 验证 Release 模式候选包，执行[应用回归](#应用测试与验收)。候选包输出在 `harmony-app/entry/build/default/outputs/candidate/`。

```powershell
$har = (Resolve-Path .\harmony-app\entry\libs\offline-interpreter.har).Path
.\harmony-app\build_harmony.ps1 -Action test -CandidateHar $har
.\harmony-app\build_harmony.ps1 -Action build -CandidateHar $har
```

## 本地联调

选择一种方式准备 HAR，然后执行调试包构建和测试。回到锁定版本时重新从锁文件构建 HAR。

- **本地源码**。将 `OI_ENGINE_ROOT` 指向开发中的独立引擎目录。构建、模型检查和回放评分都会使用该目录。若只需覆盖一次构建，可使用 `-EngineRoot`。
- **已有 HAR**。用 `-HarPath` 接入可信的同版本包。脚本检查包名、版本、目标 ABI、原生库和声明。自行核对来源及哈希，版本号无法证明包来自某个提交。使用模型及回放工具前另运行 `python tools/engine.py --fetch`，或设置本地源码路径。

```powershell
$env:OI_ENGINE_ROOT = (Resolve-Path ..\offline-interpreter-engine).Path
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a
Remove-Item Env:OI_ENGINE_ROOT
```

已有可信的 ARM64 HAR 时，改用以下命令。

```powershell
.\harmony-app\build_native_ohos.ps1 -HarPath C:\SDK\offline-interpreter.har -Targets arm64-v8a
```

升级时同时检查锁文件中的版本和提交号，并重新生成 HAR。未设置本地覆盖时，脚本会拒绝有源码改动的缓存。引擎及 SDK 依赖的许可证见[第三方说明](https://github.com/chosenecho/offline-interpreter-engine/blob/main/THIRD_PARTY_NOTICES.md)。

## 导入开发模型

开发调试时也可以按锁定引擎目录中的 `models/README.md` 导出模型，保留清单中的相对路径。以下命令只做本地校验。

```powershell
python tools/engine.py --fetch
.\harmony-app\push_models_hdc.ps1 -ModelsRoot C:\Models\Interpreter -VerifyOnly
```

在已安装调试应用、已授权调试的设备上，可去掉 `-VerifyOnly` 并指定 `-TargetSerial` 推送模型。该操作会写入应用沙箱的同名文件，之后在模型管理页重新加载。可选的 NPU 转换文件由开发者单独准备。

模型来源见[引擎模型说明](https://github.com/chosenecho/offline-interpreter-engine/blob/main/models/README.md)。构建指定版本时，优先查阅锁定检出中的清单和说明。

## 发行构建

本地候选提交 `adf4cdd` 引入了 `-NativeCacheRoot`。先用 `(Get-Command ./harmony-app/build_harmony.ps1).Parameters.ContainsKey("NativeCacheRoot")` 确认当前检出支持此参数。支持时，原生缓存默认使用短路径 `C:\Temp\oi-native`，避免 KleidiAI 源码路径超过 Windows 的 260 字符限制。可用 `-NativeCacheRoot` 指定其他短路径。

在仓库根目录执行以下命令。发行脚本要求未设置 `OI_ENGINE_ROOT`，从锁定提交重建 SDK，并检查实际 HAP 的备份配置和构建模式。输出位于 `harmony-app/entry/build/default/outputs/release/`，`provenance.json` 记录引擎提交、ABI、HAR 和 HAP 的 SHA-256。未配置签名时生成未签名包。签名后需重新记录最终分发文件的摘要。

```powershell
python -B -m unittest discover -s tools
.\harmony-app\build_harmony.ps1 -Release
```

发行版忽略启动参数触发的自动试听和基准回放，仅使用应用清单中的模型。调试版保留 HDC 联调所需的额外模型变体。首次使用或文件元数据变化时核对模型摘要，后续可复用应用内校验记录。点击「重新加载」强制重新校验清单中的文件。

## 应用测试与验收

界面变更先查 [UI 回归表](../docs/ui-design/regression.md)。按变更选择测试。每次记录应用与引擎提交、HAR 和 HAP 摘要、样本版本、模型配置、设备及系统、预期与结果。将未运行的场景标为未测。不要提交原始音频、声纹、用户字幕、截图或设备日志。

### 本地回归

在应用仓库根目录执行。隔离测试需要 Node.js、MinGW g++ 和锁定的引擎源码。最后两条使用[已构建的 HAR](#从锁定源码构建)。

```powershell
python -B tools/check_ui_design.py
python -B -m unittest discover -s tools
python -B -m unittest discover -s tools/ui-validation
$engine = python -B tools/engine.py --fetch
.\tools\isolated\run.ps1 -EngineRoot $engine
python -B tools/eval_replay.py score --help
.\harmony-app\build_harmony.ps1 -Action test
.\harmony-app\build_harmony.ps1 -Action lint
```

### 合成文件回放

使用 [同传实验室](https://github.com/chosenecho/offline-interpreter-engine/blob/main/docs/interpreter-lab.md) 的单人、双人合成 PCM 和对应参考标注。文件回放无需打开麦克风。常规比较固定输入哈希、语音检测档位、播报开关和实时投送方式。

| 场景 | 核对重点 |
| --- | --- |
| 单人演讲 01 | 65 词逐词对齐，保持同一说话人，译文完整 |
| 双人对话 02 | 81 词逐词对齐，在累计第 11、25、40、54、67 词后换人。第 26–29 词 “That is great news.” 归 A |
| 时序与压力 | 分开统计实时、快放和模拟队列。单独列出注入延迟产生的超限，保留实际门禁结果 |

从应用工具检查调试包导出的指标。将下列文件名换成同一段示例的指标和参考文件。

```powershell
python -B tools/eval_replay.py --help
python -B tools/replay_latency.py 02.metrics.json --reference 02_two_speaker_dialog.ref.json
```

识别词流正确仍可能归错说话人。分别核对翻译段和最终字幕卡的换人位置。参考延迟从参考句尾算到覆盖该句的译文全部完成，不包括屏幕绘制或耳机出声。缺译和无法对齐的句子另计。真机和主机分开报告。

### 真机界面

在已准备好模型、无活动会话、耳边译首页前台的专用测试机执行。工具不安装、不唤醒、不切换应用。默认使用 PATH 或 DevEco Studio 自带 hdc，多设备加 `--target`。安全区断言适用于本机主显示器手势导航，找不到系统栏时停止。

```powershell
python -B -m unittest discover -s tools/ui-validation
python -B tools/ui-validation/capture.py --suite smoke
python -B tools/ui-validation/capture.py --suite history
python -B tools/ui-validation/capture.py list
python -B tools/ui-validation/capture.py --evidence home hit=btn_settings expect=设置 settings
```

使用 --evidence 时 smoke 保存设置、资源、示例和回看两帧。smoke 检查首页、设置和资源纵向位置，进入连续阅读，确认暂停、恢复、字号增长、原文切换、回看和追随。history 聚焦搜索框并检查焦点，返回后进入管理和回收站，再逐级返回。焦点断言无法证明键盘完全无遮挡，需目视确认。设备卡顿超过确认时限或一屏滚动不足时脚本会失败，先检查当前页面，再单步重跑。离线测试只验证工具行为。

默认仅在临时目录短暂读取应用树。使用 `--evidence` 才保留 PNG 和 JSON。截图覆盖整个显示器，请关闭通知并确保页面无私人内容。工具拒绝保存带输入框或历史标题的页面，检查前台窗口及音频状态，无法排除采集瞬间浮层。不要上传或提交原始材料。手动步骤包括 `hit=控件ID或白名单标题`、`expect=文本`、`absent=文本`、`up`、`down`、`back`、`wait=秒`、`latest`。每次输入都重新检查前台。设备离线或失焦后停止，先恢复正确页面再运行。

### 发行前检查

使用测试账号、合成对话和专用测试声纹，不要在真实用户资料上执行恢复或故障测试。

| 场景 | 验收标准 |
|---|---|
| 声纹删除 | 录入后删除，重启确认不再过滤本人。两份声纹文件和删除标记均不存在，历史对话保留。 |
| 部分删除 | 在测试构建模拟一份文件删除失败，确认出现重试提示且不加载残留声纹。重启后解除故障，确认删除完成。 |
| 系统备份与迁移 | 测试新备份、换机与旧版本备份恢复，分别记录对话、热词、设置和声纹是否出现。旧备份单独核对。 |
| 麦克风 | 授权期间取消、暂停后撤权、后台撤权再回前台、停止失败后重试。对照系统麦克风指示和实际音频采集状态。 |
| 离线模型 | 使用真实模型检查首次校验及缓存启动耗时，替换测试文件后点重新加载，确认校验失败和重新下载后的听译、播报。 |
| 发行入口 | 签名 Release 安装后确认正常启动，调试用自动试听与回放参数不起作用。 |

### 多会话

用两段可丢弃、目标语言不同的测试对话 A 和 B 验证。每段至少说出一句独有的短语，便于核对搜索和导出结果。

| 操作 | 预期结果 |
| --- | --- |
| 冷启动，开始 A，结束后再点「新建」 | 冷启动显示待听译首页。结束后保留 A 的字幕。新建不会把 A 的字幕带入新对话 |
| 正在听译 B 时打开 A，继续说话，再点「返回听译」 | 查看期间能看到收音状态，新增字幕只进入 B。暂停后重复操作，B 保持暂停 |
| 从 B 查看 A，分别尝试「更多操作 → 打开完整字幕与说话人设置」和「接着听译」 | 取消确认后 B 不受影响。确认后保存 B，前者打开 A 且不收音，后者向 A 追加字幕 |
| 搜索原文和译文，切换上一条、下一条 | 列表展示命中片段，打开后定位对应字幕。返回时保留搜索条件 |
| 收藏 A，在「管理」多选 A、B，分组并导出 | 收藏仅显示 A。分组可找到两条，导出的单个 Markdown 文件包含两段独立双语记录 |
| 结束听译后将测试对话移入回收站，重启并恢复 | 普通列表不再显示回收站内容。恢复后标题、收藏、分组和字幕仍在。永久删除仅用于可丢弃的测试记录 |

### 多语言

[验收矩阵](../docs/languages.csv) 覆盖中文、英语、日语、韩语、法语、德语、西班牙语、俄语、葡萄牙语、意大利语、泰语和越南语。自动识别是一种输入模式。播报能力按目标语言判断。例如，日译中需验证中文播报，中译日只验字幕。暂不增加其他语种的语音合成模型。同语种转写单独验收，不计入跨语种翻译方向。

#### 证据要求

| 项目 | 数量 | 每项需要的证据 |
| --- | ---: | --- |
| 自动检测 | 12 | 不锁定源语言，记录真实语音的检测结果、误判和跨句换语表现 |
| 指定语言识别 | 12 | 锁定源语言，核对参考文本、首尾漏字、数字、专名及多人发言归属 |
| 离线播报 | 2 | 中文、英语分别检查模型准备、耳机首音、发音、历史回放及断连保护 |
| 字幕与播报 | 22 | 译为中文或英语。验证字幕语义、说话人归属、时延、历史恢复、耳机自动播报和译文回放 |
| 仅字幕 | 110 | 译为其余十种语言。验证字幕语义、说话人归属、时延和历史恢复。无需语音包，不显示译文播放按钮，不触发自动播报 |

共 158 项，含 132 个独立翻译方向。正反向分别记录。切换到仅字幕语言后再切回中英，确认播报偏好不被改写。历史回放按该记录保存的目标语言判断。

验收状态使用待验收、通过、失败或阻塞。通过项填写应用构建、设备及报告路径。报告记录引擎提交、模型哈希、系统版本、断网条件、样本集版本、结果和复核人。仅在候选发布包上复测通过后标记通过。主机推理、菜单选项、模型声明和单次演示只能作为辅助证据。公开仓库不提交用户录音、声纹或真实会话。

质量阈值和语料覆盖须在正式跑分前确定。矩阵统计验收项，不代表语音样本数量。全量语言验收之外，仍需单独验证首次安装、数据升级、长时运行和发布许可。
