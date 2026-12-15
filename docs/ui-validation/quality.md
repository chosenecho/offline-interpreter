# HarmonyOS 静态检查与隔离回归 · 2026-12-15

本轮针对 [113C 补充回归](regression-extra.md) 之后的工作树。使用独立目录运行 DevEco Lint、Hypium 和本地模拟，未操作手机。这里的结果不改变旧签名包的验证结论。

## 修订前后

| 项目 | 113C 时的基线 | 本轮 |
| --- | --- | --- |
| Lint 错误、警告、建议 | 8、2、1 | 0、1、1 |
| Hypium | 56 项 | 65 项全通过，无失败、错误或忽略 |
| 行 | 880/1993，44.15% | 946/2043，46.30% |
| 函数 | 199/454，43.83% | 208/460，45.22% |
| 分支 | 388/995，38.99% | 424/1017，41.69% |

覆盖率来自开启 coverage 的 Hypium 独立复跑。下述 Node 和 C++ 检查不计入覆盖率。新增 9 项 Hypium 覆盖文件与目录筛选、重名、缺包和校验失败、启动参数、回放与录入互斥、权限拒绝、保存失败后的标题回滚和并发删除重试。

## Lint 为何曾经显示成功

DevEco CLI 在报告 8 项 Error 时仍以 0 退出。两处调用 HAR 异步初始化方法，另六处等待卸载、核心或语音初始化的 Promise。最小对照用相同依赖和规则，分别检查以下写法。

- 对 `Promise<void> | null` 字段判空后直接等待，或先赋给自动推断的局部变量再判空，均触发 `await-thenable`。直接等待 HAR 的异步方法也触发。
- 将同一个返回值赋给明确声明的非空 `Promise<T>` 再等待，检查通过。对照组 `await 1` 仍报错。结果指向检查器对联合类型收窄和外部返回类型的识别局限。没有改规则、插入类型断言或删除等待。
- 导出 Markdown 时复用日期对象，每条记录调用 setTime，保留每条各自的时间。剩余一条 VoiceprintEnrollSheet 组件建议级别为 Warning，启动图尺寸为 Suggestion。构建器自身另有 ArkTS 异常处理告警，未计入 Lint 统计。

`build_harmony.ps1 -Action lint` 安装工程依赖后，为每次调用生成唯一的 JSON 报告，保留目录内已有文件。检查器核对逐条级别和汇总。CLI 非零、报告缺失或损坏、统计矛盾、未知级别、任何 Error 都会让命令失败。原始 8 错误报告实测退出 1，新报告退出 0。独立单测另覆盖清洁报告、警告与建议、无文件、截断内容和伪造的零错误汇总。

## 调试回放边界

仅调试包的启动参数 `replayFile` 为完整的单个 .pcm 或 .wav 文件名时可附加 `replayVadPreset`。只接收 FAST、BALANCED、LONG。没有该参数时保留原有文件名、无歧义的主文件名和 all 用法。忽略隐藏项、目录和无法读取属性的项。精确指定 a.pcm 不会误选 a.pcm.wav，缺少扩展名且匹配多个文件时拒绝运行。

预设只临时传给引擎，在清理路径重新推送应用当前设置，不写偏好。锁定版本 CoreSession::update_config 在预设变化时调用 set_preset，run_replay_file 中的 VadEndpoint::reset 清除缓冲并保留预设。宿主测试验证调试开关、参数拒绝、重复启动、异常和成功返回后的配置回推。请求参数本身不能证明某次真机运行的实际切分阈值。

**批量回放预检**。指标路径按去掉扩展名的主文件名生成。all 模式和空筛选遇到 a.pcm 与 a.wav 共存时，整批在开始第一项之前拒绝运行。Hypium 覆盖了同名、目录排除和精确选取。隔离测试检查了回放调用次数及现有指标、摘要文件内容均未变。单独指定完整文件名仍能运行。跨次对照请使用不同的主文件名，成功回放仍会覆盖原有 latest_summary.json。

**空闲卸载**。回放会暂时取消卸载定时器。引擎在这期间唤醒时，加载完成回调会跳过定时。清理回放锁后，应用根据当前可见性恢复空闲卸载，前台 90 秒，后台 10 秒。隔离测试用可控计时器验证了正常完成、缺文件、切换后台后运行失败、清理异常和应用销毁，触发后台回调后还检查了卸载调用。没有实际等待或测量真机内存。

## 复现

Windows PowerShell 7，在应用仓库根目录执行。使用已装 DevEco CLI、Node 24、Python、MinGW g++ 和同级引擎 Git 仓库。工具不下载模型，ohpm 可能获取工程依赖。

~~~powershell
$root = Join-Path $env:TEMP ("ear-quality-" + [guid]::NewGuid().ToString('N'))
./harmony-app/build_harmony.ps1 -Action lint -ShadowRoot "$root/lint"
./harmony-app/build_harmony.ps1 -Action test -ShadowRoot "$root/test"
python -B tools/check_ui_design.py
python -B -m unittest discover -s tools -p 'test_*.py'
python -B -m unittest discover -s tools/ui-validation
pwsh -NoProfile -File tools/isolated/run.ps1
git diff --check HEAD
~~~

覆盖率按[补充回归的复跑说明](regression-extra.md)在 test/project 中使用 hvigorw 复跑。Lint 报告位于 `lint/lint-report-<随机标识>.json`，命令输出完整路径。本机本轮根目录为 C:/Temp/ear-quality-1215，baseline.json 与 probe.json 对应旧版及最小对照。

仓库内 [run.ps1](../../tools/isolated/run.ps1) 已包含[原临时验证](isolated.md)中的关键路径。脚本从工作树读取实际 ArkTS 函数，移除类型及装饰器，再注入内存文件系统、权限、网络任务和引擎边界。函数被移动或改名时，取段断言可能需要维护。8 组宿主测试和锁定引擎的 1 组 C++ 说话人测试均通过。后者从本地 Git 归档指定源码，使用独立临时目录，不修改引擎仓库。没有实际网络传输、录音、模型推理、系统弹窗或 ArkUI 渲染。结果不证明真实听译、翻译保真度或发行签名通过。
