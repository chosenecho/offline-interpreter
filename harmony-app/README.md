# 离线同传 · HarmonyOS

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

按锁定引擎目录中的 `models/README.md` 导出模型，保留清单中的相对路径。完整 CPU 模型约 2.36 GB，另需缓存空间。应用构建不包含权重。以下命令只做本地校验。

```powershell
python tools/engine.py --fetch
.\harmony-app\push_models_hdc.ps1 -ModelsRoot C:\Models\Interpreter -VerifyOnly
```

在已安装调试应用、已授权调试的设备上，可去掉 `-VerifyOnly` 并指定 `-TargetSerial` 推送模型。该操作会写入应用沙箱的同名文件，之后在模型管理页重新加载。可选的 NPU 转换文件由开发者单独准备。

## 回放测试

`python tools/eval_replay.py --help` 列出生成、传输、回放及评分命令。评分逻辑来自同一版本引擎。使用 `slice-hearing` 时必须通过 `--source` 指定有权使用的音频。请勿提交录音、字幕、声纹、设备日志或模型缓存。
