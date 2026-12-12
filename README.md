# 离线同传 · Offline Interpreter

面向 HarmonyOS 7 的中英同传应用。准备好本地模型后，可在手机上查看双语字幕、区分说话人、过滤本人声音并用耳机收听译音。

| 想做什么 | 入口 |
| --- | --- |
| 构建或调试鸿蒙 App | [应用构建指南](harmony-app/README.md) |
| 在自己的应用中接入同传 | [offline-interpreter-engine](https://github.com/chosenecho/offline-interpreter-engine) 提供 HarmonyOS HAR、Android AAR 和 C 接口 |
| 准备离线模型 | [模型来源和导出步骤](https://github.com/chosenecho/offline-interpreter-engine/blob/2246da851f2730ed886bc30f0049f54c1a9c9fcc/models/README.md) |

## 构建鸿蒙应用

在 Windows 上安装 Git、Python 3.10+ 和带 SDK 26 的 DevEco Studio。在本仓库根目录打开 PowerShell，运行以下命令。

```powershell
.\harmony-app\build_native_ohos.ps1 -Targets arm64-v8a
.\harmony-app\build_harmony.ps1 -Action build
.\harmony-app\build_harmony.ps1 -Action test
```

首次构建需要联网获取引擎源码和依赖，无需连接手机或准备模型。构建产物位于 `harmony-app/entry/build/default/outputs/default/`，安装前需要在本地配置签名。

## 两个仓库如何协作

本仓库维护 ArkUI 界面、会话管理、模型管理和 App 回放工具。识别、翻译、语音合成及原生音频处理由独立引擎维护。App 通过 [engine.lock.json](engine.lock.json) 固定 SDK 版本和完整提交号，构建时只将生成的 HAR 接入应用。支持[指定本地引擎或已有 HAR](harmony-app/README.md#本地联调)。

当前为开发预览阶段。耳机断连时是否会外放，以及手动重播中文时的发音问题仍待真机确认。需要确保隐私时请使用仅字幕模式。Android SDK 和示例在引擎仓库，本仓库目前提供鸿蒙 App。
