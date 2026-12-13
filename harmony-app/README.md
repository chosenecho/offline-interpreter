# 耳边译 · HarmonyOS

本目录包含 HarmonyOS 7 应用。ArkTS 通过 `entry/libs/offline-interpreter.har` 调用[离线同传引擎](https://github.com/chosenecho/offline-interpreter-engine)。以下 PowerShell 命令在 App 仓库根目录执行。

## 自动播报与手动播放

「自动播报」控制新译文是否自动朗读。关闭后或暂停听译时，仍可点对方字幕右侧的 ▶ 从头播放整条译文，点译文可单句重播。播放时当前字幕高亮，点 ■ 停止。手动播放不会恢复收音或打开自动播报。设置中点音色名称进行选择，点右侧 ▶ 仅试听。

应用通过 `allowReplayWhilePaused` 显式开启暂停期间的重播。SDK 默认仍会拦截。更新引擎后请重新构建 HAR，确保包含返回请求结果的重播和试听接口。若锁定提交仅存在于本地，可运行 `./harmony-app/build_native_ohos.ps1 -EngineRoot ../offline-interpreter-engine`。

## 从源码构建

安装 Git、Python 3.10+、DevEco Studio 和 OpenHarmony Native SDK 26。脚本默认使用 `C:\Program Files\Huawei\DevEco Studio`，可通过 `-DevEcoRoot` 更改。将 Python 放入 PATH 或为构建 HAR 的脚本指定 `-Python`。

```powershell
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action test
```

第一次运行会按 [engine.lock.json](../engine.lock.json) 下载指定提交到用户目录下的 `.cache/oi-engine/<提交号>`，再由引擎构建脚本获取 llama.cpp 和 ONNX Runtime。默认使用通用 CPU 配置。需要双 ABI 时省略 `-Targets`，构建 App 时传入 `-Abi all`。仅在确认 ARM64 设备支持 dotprod、FP16、i8mm 和 BF16 时使用 `-KleidiAI`。

构建脚本在独立临时工程中执行 Hvigor。源路径含非 ASCII 字符时可指定纯英文路径作为 `-ShadowRoot`。安装到真机前请在 DevEco Studio 配置自己的调试签名，不要提交签名材料。

## 隐私与发行验收

应用关闭系统备份与恢复，范围包括对话、声纹、热词、设置和模型。换机时需自行保存需要的对话、重新录入声纹和安装模型。此选项不会清理历史备份、剪贴板或已导出的文件。删除声纹不删除历史对话。删除请求成功写入后，应用会先处理未完成的删除，再决定是否载入声纹。若无法写入请求，请在本次使用期间重试，直至显示成功。

在仓库根目录执行以下命令。发行脚本要求未设置 `OI_ENGINE_ROOT`，从锁定提交重建 SDK，并检查实际 HAP 的备份配置和构建模式。输出位于 `harmony-app/entry/build/default/outputs/release/`，`provenance.json` 记录引擎提交、ABI、HAR 和 HAP 的 SHA-256。未配置签名时生成未签名包。签名后需重新记录最终分发文件的摘要。

```powershell
python -B -m unittest discover -s tools
.\harmony-app\build_harmony.ps1 -Release
```

发行版忽略启动参数触发的自动试听和基准回放，仅使用应用清单中的模型。调试版保留 HDC 联调所需的额外模型变体。首次使用或文件元数据变化时核对模型摘要，后续可复用应用内校验记录。点击「重新加载」强制重新校验清单中的文件。

### 真机验收清单

使用测试账号、合成对话和专用测试声纹，不要在真实用户资料上执行恢复或故障测试。

| 场景 | 验收标准 |
|---|---|
| 声纹删除 | 录入后删除，重启确认不再过滤本人。两份声纹文件和删除标记均不存在，历史对话保留。 |
| 部分删除 | 在测试构建模拟一份文件删除失败，确认出现重试提示且不加载残留声纹。重启后解除故障，确认删除完成。 |
| 系统备份与迁移 | 测试新备份、换机与旧版本备份恢复，分别记录对话、热词、设置和声纹是否出现。旧备份单独核对。 |
| 麦克风 | 授权期间取消、暂停后撤权、后台撤权再回前台、停止失败后重试。对照系统麦克风指示和实际音频采集状态。 |
| 离线模型 | 使用真实模型检查首次校验及缓存启动耗时，替换测试文件后点重新加载，确认校验失败和重新下载后的听译、播报。 |
| 发行入口 | 签名 Release 安装后确认正常启动，调试用自动试听与回放参数不起作用。 |

## Q4 与 ARM 自适应验收

引擎使用独立仓库的候选源码。先在引擎目录执行 `python tools/check_models.py out/models --quantize /path/to/llama-quantize --tts`，或按清单提供已验证的 Q4。App 保留现有 Q8，优先选用通过摘要校验的 Q4。只有 Q8 的旧目录仍可用。应用内下载源目前提供 Q8。对旧版误命名的 Q4，遇到相同文件名已存在时不会覆盖。可在离线资源页检查当前位宽和已加载的解码后端。

在 App 仓库根目录构建候选，候选制品与正式发布目录分开。自适应包内包含通用库和优化库。普通发行构建先比对远端 main 源码树，锁定的 SDK 支持 AdaptiveArm 时使用该选项。尚未合入上游的 SDK 变更只能通过候选流程验证。

~~~powershell
$env:OI_ENGINE_ROOT = (Resolve-Path ..\offline-interpreter-engine).Path
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a -AdaptiveArm
$har = (Resolve-Path .\harmony-app\entry\libs\offline-interpreter.har).Path
.\harmony-app\build_harmony.ps1 -Action test -CandidateHar $har
.\harmony-app\build_harmony.ps1 -CandidateHar $har
.\harmony-app\push_models_hdc.ps1 -ModelsRoot ..\offline-interpreter-engine\out\models -VerifyOnly
Remove-Item Env:OI_ENGINE_ROOT
~~~

## 本地联调

选择一种方式准备 HAR，然后重新执行上面的 App 构建和测试命令。

- **本地源码**。将 `OI_ENGINE_ROOT` 指向开发中的独立引擎目录。构建、模型检查和回放评分都会使用该目录。若只需覆盖一次构建，可使用 `-EngineRoot`。
- **已有 HAR**。用 `-HarPath` 接入可信的同版本包。脚本检查包名、版本、目标 ABI、原生库和声明。自行核对来源及哈希，版本号无法证明包来自某个提交。使用模型及回放工具前另运行 `python tools/engine.py --fetch`，或设置本地源码路径。

```powershell
$env:OI_ENGINE_ROOT = (Resolve-Path ..\offline-interpreter-engine).Path
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a
Remove-Item Env:OI_ENGINE_ROOT

# 已有可信的 ARM64 HAR 时可直接执行这条命令
.\harmony-app\build_native_ohos.ps1 -HarPath C:\SDK\offline-interpreter.har -Targets arm64-v8a
```

升级时同时检查锁文件中的版本和提交号，并重新生成 HAR。未设置本地覆盖时，脚本会拒绝有源码改动的缓存。引擎及 SDK 依赖的许可证见[第三方说明](https://github.com/chosenecho/offline-interpreter-engine/blob/main/THIRD_PARTY_NOTICES.md)。

## 准备模型

首次打开，在首页点「一键下载全部模型」。已安装部分模型时，点「下载缺少的资源」。也可从「设置 → 离线资源」单独下载。未检测到 Wi-Fi 时会先提示流量消耗。下载不需要麦克风权限。建议保持应用在前台，等待全部组件就绪后再开始听译。

首次准备或进入「设置 → 离线资源」时可以选择首选下载源。默认使用 ModelScope。选择 Hugging Face 后，人声检测、说话人区分、翻译和中英播报优先使用 Hugging Face，下载或校验失败时回退到 ModelScope。听写始终使用 [ModelScope 上的项目转换权重](https://www.modelscope.cn/models/chosenecho/qwen3-asr-0.6b-hybrid)。偏好在重启后保留，切换来源不重新下载已安装的模型。

五个组件使用十个文件，Q4 约 1.97 GiB，Q8 约 2.19 GiB，另需运行缓存空间。应用安装包不包含权重。每个新下载文件均按引擎清单检查长度和 SHA-256，再从临时目录移入模型目录。重试会复用校验通过的完整文件。中英播报包有备用下载地址，无需电脑导入。

开发调试时也可以按锁定引擎目录中的 `models/README.md` 导出模型，保留清单中的相对路径。以下命令只做本地校验。

```powershell
python tools/engine.py --fetch
.\harmony-app\push_models_hdc.ps1 -ModelsRoot C:\Models\Interpreter -VerifyOnly
```

在已安装调试应用、已授权调试的设备上，可去掉 `-VerifyOnly` 并指定 `-TargetSerial` 推送模型。该操作会写入应用沙箱的同名文件，之后在模型管理页重新加载。可选的 NPU 转换文件由开发者单独准备。

## 多会话真机验收

用两段可丢弃、目标语言不同的测试对话 A 和 B 验证。每段至少说出一句独有的短语，便于核对搜索和导出结果。

| 操作 | 预期结果 |
| --- | --- |
| 冷启动，开始 A，结束后再点「新建」 | 冷启动显示待听译首页。结束后保留 A 的字幕。新建不会把 A 的字幕带入新对话 |
| 正在听译 B 时打开 A，继续说话，再点「返回听译」 | 查看期间能看到收音状态，新增字幕只进入 B。暂停后重复操作，B 保持暂停 |
| 从 B 查看 A，分别尝试「更多操作 → 打开完整字幕与说话人设置」和「接着听译」 | 取消确认后 B 不受影响。确认后保存 B，前者打开 A 且不收音，后者向 A 追加字幕 |
| 搜索原文和译文，切换上一条、下一条 | 列表展示命中片段，打开后定位对应字幕。返回时保留搜索条件 |
| 收藏 A，在「管理」多选 A、B，分组并导出 | 收藏仅显示 A。分组可找到两条，导出的单个 Markdown 文件包含两段独立双语记录 |
| 结束听译后将测试对话移入回收站，重启并恢复 | 普通列表不再显示回收站内容。恢复后标题、收藏、分组和字幕仍在。永久删除仅用于可丢弃的测试记录 |

回收站保留本机文件，直到用户确认永久删除。导出的文件由用户自行管理，不随应用内记录删除。

## 回放测试

`python tools/eval_replay.py --help` 列出生成、传输、回放及评分命令。评分逻辑来自同一版本引擎。使用 `slice-hearing` 时必须通过 `--source` 指定有权使用的音频。请勿提交录音、字幕、声纹、设备日志或模型缓存。
