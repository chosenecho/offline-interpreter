# 耳边译 · Offline Interpreter

耳边译是 HarmonyOS 7 上的离线听译应用。首次使用先下载模型，之后可以断网识别语音、翻译字幕和区分说话人。目标语言为中文或英语时支持语音播报。其他语言的验证范围见[多语言验收矩阵](docs/languages.csv)。

## 从这里开始

| 任务 | 文档 |
| --- | --- |
| 下载模型、查看字幕、回放和管理记录 | [使用与本地数据](docs/usage.md) |
| 构建调试包、更新引擎、验证候选包和发行包 | [HarmonyOS 构建指南](harmony-app/README.md) |
| 修改界面或交互 | [设计规范](docs/ui-design/README.md) · [按改动选择回归场景](docs/ui-design/regression.md) |
| 跑自动化测试、复核说话人归属、安排真机验收 | [测试与验收](docs/validation.md) |
| 在其他应用接入 HarmonyOS HAR、Android AAR 或 C 接口 | [独立引擎](https://github.com/chosenecho/offline-interpreter-engine) · [同传实验室](https://github.com/chosenecho/offline-interpreter-engine/blob/main/docs/interpreter-lab.md) |

## 仓库边界

本仓库维护 ArkUI、会话与资源管理、应用构建和回放工具。识别、说话人聚类、翻译、语音合成以及原生音频处理在独立引擎中维护。[engine.lock.json](engine.lock.json) 是应用构建选用引擎版本的依据。更新锁文件后需要重新构建 HAR。

应用仍处于开发预览阶段。未验证当前设备的耳机断连行为前，涉及隐私的场合建议使用仅字幕模式。
