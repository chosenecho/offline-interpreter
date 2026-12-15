# HarmonyOS 补充回归 · 2026-12-15

检查对象为基于 `0153cf2` 的工作树和 arm64-v8a 调试包 `113c045f1ab1557ff2ccaf41301ec15585091adcfa1e982e52d9e4efc569ead9`。独立测试目录中的 AppScope、entry/src 共 68 份文件与工作树逐字节一致。测试使用本地 HAR。构建成功和单测结果不代表发行包、权限、录音或真机读屏已通过。

## 离线结果

| 检查 | 结果 |
| --- | --- |
| Hypium | entry 全部 56 项通过，失败、错误、忽略均为 0。开启覆盖率再跑一次结果相同。行 880/1993（44.15%）、函数 199/454（43.83%）、分支 388/995（38.99%）。 |
| Python | tools 下 15 项、tools/ui-validation 下 11 项通过。覆盖打包规则、引擎候选版本、UI 检查器和采集工具的离线用例。 |
| UI 设计 | 检查器通过。每套主题检查 19 对颜色，最小比值均为 accent 对 playing_highlight_bg，浅色 4.713、深色 5.814。补测 ink_muted 对 surface_elevated、settings_bg、playing_highlight_bg，accent 对 surface_elevated、settings_bg，canvas_bg 对 danger_solid，最小值分别为 4.772 和 6.220。未计透明合成、系统色和 Canvas。 |
| 包 | check_hap.py 与 check_har.ps1 通过，HAP ZIP 校验无损坏。HAR 内 arm64-v8a 的 libc++_shared、liboffline_ai_napi、libonnxruntime 和声明与 HAP 对应内容逐字节相同。HAP 内 configuration.json 为 followSystem，上限 3.2。 |
| Lint | **未通过**。命令退出码为 0，实际有 8 个错误、2 个警告、1 个建议。使用相同 HAR 对 HEAD 的独立归档复测，数量、规则及涉及语句相同。安装依赖后在工作树副本复跑结果相同。 |

8 条 await-thenable 分别位于 NativeCoreSessionBridge.ets 的 304、316 行和 InterpreterState.ets 的 396、402、601、647、1076、1078 行。前两处 HAR 类型声明返回 Promise，后六处等待的字段声明为 `Promise<void> | null`。应先核查 lint 类型解析，直接移除 await 可能改变执行次序。SessionUtils.ets 第 103 行有日期复用警告，VoiceprintEnrollSheet.ets 的组件警告从第 5 行移至第 6 行。module.json5 第 60 行有启动图标尺寸建议。

## 真机证据复核

113C 的 1280 × 2832 px 竖屏截图及对应布局树均保留在本机。以下数据仅适用于这组测量。布局树能证明节点边界，不能代替朗读顺序和手势测试。

- 系统标准档切至大字档，首页标题框高 135 → 155 px，「开始听译」68 → 78 px，设置首行 72 → 83 px，字幕预览 95 → 109 px。实际增长约 15%，系统分段器「标准」文字高仍为 63 px。
- HDS 标题底边 y332，资源页首选下载源起于 y388，示例页操作起于 y360。大字时部分资源说明只剩一个字换到下一行，未见裁字。暂停按钮文字 y2529–2617 在按钮 y2475–2671 内。
- 回看时新字幕 2 → 6 条，9 个文本节点及坐标不变。两帧列表区域 [0,542][1280,2116] 的 RGB 像素完全一致。提示文字 y2176–2238 在列表下方。
- 语言末项越南语所在按钮底边 y2677，末个音色 Vale 的选择与试听按钮底边分别为 y2719、y2678，均位于内容底边 y2734 以内。
- 源码抽查首页侧栏、设置、录音入口、更多、暂停确认、回放、选择项及开关的读屏名称。首页侧栏和设置按钮、示例更多、末项试听均为 154 × 154 px，即 44 × 44 vp。系统标题返回和系统面板关闭控件的可见节点为 140 × 140 px，未测系统额外响应区。
- 浅色特大档 5 的首页标题高 196 px，开始听译高 98 px，设置首行高 105 px，字幕预览高 137 px，约为标准档的 1.45 倍。分段器「标准」依旧为 63 px。设置与资源列表末项可见，示例问句 y2339–2444，继续、确认按钮均为 y2475–2671，文字完整。此档不能代替 2 倍或 3.2 倍实测。
- 深色大字档 3 另核对环境、资源管理、语速、声纹说明、指南首尾、高级、示例更多和暂停确认，未见图文重叠。声明末段 738 字符和 113C 包原文末尾逐字相同，位置 y797–2622，距列表底部 112 px。

## 复跑

从仓库根目录使用 PowerShell 7。两次构建使用不同的仓库外临时目录。将 `$hap` 指向待验签名调试包。

```powershell
$root = Join-Path $env:TEMP ("ear-regression-" + [guid]::NewGuid().ToString('N'))
./harmony-app/build_harmony.ps1 -Action test -ShadowRoot "$root/test"
./harmony-app/build_harmony.ps1 -Action lint -ShadowRoot "$root/lint"
python -B tools/check_ui_design.py
python -B -m unittest discover -s tools -p 'test_*.py'
python -B -m unittest discover -s tools/ui-validation -p 'test_*.py'
./harmony-app/check_har.ps1 -Path harmony-app/entry/libs/offline-interpreter.har -Targets arm64-v8a
python -B tools/check_hap.py $hap
git diff --check HEAD
```

覆盖率使用 DevEco SDK 自带的 hvigorw，在已装好依赖的 `$root/test/project` 中运行 `hvigorw test -p module=entry@default -p coverage=true`，读取 `entry/.test/default/outputs/test/reports/coverageReport.json` 的 summary。基线通过 `git archive HEAD harmony-app engine.lock.json` 解包至独立目录，放入同一份 HAR 后重复 lint。检查报告正文和汇总，不能只看退出码。
