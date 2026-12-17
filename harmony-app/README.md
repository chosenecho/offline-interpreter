# HarmonyOS 构建指南

[项目首页](../README.md) · [使用与数据](../docs/usage.md) · [测试与验收](../docs/validation.md)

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
3. 使用新 HAR 验证 Release 模式候选包，执行[应用回归](../docs/validation.md)。候选包输出在 `harmony-app/entry/build/default/outputs/candidate/`。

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

发行构建的原生缓存默认使用短路径 `C:\Temp\oi-native`，避免 KleidiAI 源码路径超过 Windows 的 260 字符限制。可用 `-NativeCacheRoot` 指定其他短路径。

在仓库根目录执行以下命令。发行脚本要求未设置 `OI_ENGINE_ROOT`，从锁定提交重建 SDK，并检查实际 HAP 的备份配置和构建模式。输出位于 `harmony-app/entry/build/default/outputs/release/`，`provenance.json` 记录引擎提交、ABI、HAR 和 HAP 的 SHA-256。未配置签名时生成未签名包。签名后需重新记录最终分发文件的摘要。

```powershell
python -B -m unittest discover -s tools
.\harmony-app\build_harmony.ps1 -Release
```

发行版忽略启动参数触发的自动试听和基准回放，仅使用应用清单中的模型。调试版保留 HDC 联调所需的额外模型变体。首次使用或文件元数据变化时核对模型摘要，后续可复用应用内校验记录。点击「重新加载」强制重新校验清单中的文件。
