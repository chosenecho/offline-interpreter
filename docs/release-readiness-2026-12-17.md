# 鸿蒙上架准备检查

检查日期为 2026-12-17。应用基线为 ccf3747，引擎主线及新锁定版本为 b4cae294cdb09d6abd43f44c874150a12372597b。本次修改纳入本地 Git 提交，未推送远端或提交市场审核。

## 引擎与构建

旧锁定版本为 befffe1c0084cbcd6bd930ae06fcdd89f37b29cc。到当前主线的两个提交仅修改文档，原生和 SDK 源码未变。SDK 包版本仍为 0.1.0-alpha，用完整提交号识别源码。engine.lock.json 已更新，远端主线检查 sameTree 为 true。

首次发布构建因 KleidiAI 路径超过 260 字符失败。应用构建脚本增加 NativeCacheRoot 参数，默认 C:\Temp\oi-native。重试从锁定源码完成 ARM64 通用与 KleidiAI 构建和 Release HAP 打包。

产物为 harmony-app/entry/build/default/outputs/release/entry-default-signed.hap，大小 28,249,689 字节。CLI 已使用当前华为账号登录态生成本地签名材料并完成 `SignHap`。同时保留了未签名包作为构建副产物。

签名 HAP SHA-256 为 C226950608258BBD5171BAE7C6D32DB63366A3A7E89728D5DC9CFE9E60137331。

HAR SHA-256 为 4F9C8A5F35AE290EF49EABF2D28C9BD1B24350DC642B9459D1D2D66E43E7929F。版本记录保存在同目录 provenance.json。

签名配置由 `devecocli signature generate --product default` 写入后完成本地 Release 构建。证书、p12、p7b 和加密密码保存在用户目录 `C:\Users\ChosenEcho\.ohos\config`，没有纳入仓库。签名包尚未上传市场，未验证真机安装。

## 自动验证

| 检查 | 本次结果 |
| --- | --- |
| 应用 tools unittest | 34 通过 |
| UI 验证工具 unittest | 16 通过 |
| UI 设计静态检查 | 通过 |
| 应用隔离逻辑及说话人 C++ 测试 | 通过，使用新锁定源码 |
| Hvigor test | 65 通过，无失败和忽略 |
| Lint | 无错误，1 个组件性能警告及 1 个启动图标建议，仅检查 2 个文件 |
| 引擎 Python tests | 60 项，1 项跳过，其余通过 |
| 引擎 lab / lab_device | 7 / 5 通过 |
| 引擎 native CTest（关闭模型推理） | WSL Ubuntu 24.04 Release 构建成功，6/6 测试目标通过，0 失败，耗时 4.30 秒 |
| 真机和签名 Release | 真机验证按本次发布范围豁免，当前产物仍为未签名包 |

### C++ 测试环境修复与复现

Windows MinGW 缺少 POSIX `dlfcn.h`。改用 WSL Ubuntu 24.04，从已配置的 Ubuntu 软件源安装 CMake 3.28.3 和 Ninja 1.11.1，以及包管理器解析的依赖。未修改引擎源码，也未改变测试断言。

在 WSL 中运行下列命令可复现。构建类型为 Release，测试目标使用项目既有的 `-UNDEBUG` 保持断言启用。

```sh
cmake -S /mnt/c/WorkSpace/project/offline-interpreter-engine   -B /tmp/oi-native-acceptance-1217 -G Ninja   -DENABLE_LLAMA_CPP=OFF -DOFFLINE_AI_BUILD_TESTS=ON   -DCMAKE_BUILD_TYPE=Release
cmake --build /tmp/oi-native-acceptance-1217 --parallel 6
ctest --test-dir /tmp/oi-native-acceptance-1217 --output-on-failure
```

通过的目标为 `native_core_unit_tests`、`core_logic_unit_tests`、`property_based_tests`、`sdk_c_api`、`replay_driver` 和 `ohos_output_simulation`。日志位于 WSL `/tmp/oi-native-acceptance-1217.log` 和 `/tmp/oi-native-acceptance-1217-ctest.log`。这些属于主机逻辑测试，模型推理关闭，不能证明真实模型推理或真机音频通过。

提交前再次运行应用 tools 34 项、UI 验证工具 16 项、UI 设计静态检查和引擎远端主线检查，全部通过。

构建还存在 ArkTS 可抛异常处理等警告。静态测试和打包不能证明真实语音质量、麦克风权限、后台音频、声纹删除、备份恢复和多语言矩阵通过。

## 市场草稿

应用为耳边译，包名 com.offline.interpreter。保持准备提交状态，没有执行提交审核。

- 全球 200 个国家或地区及新地区已选。境外分发及数据出境授权原先已勾选，本次没有重新接受协议。
- 保留中文介绍、一句话简介及隐私政策和隐私权利网址。更新审核说明，解释无登录、约 2.2GB 模型下载、本地推理及免费无内购。重新载入后确认保存。
- 清除应用内资费“其它”误选。
- 完成内容分级问卷。无应用预置的受限内容、社交、支付、任意网页访问及地理位置功能。个人信息处理选是。结果为中国及其他区域 3+、巴西 AL，非仅面向儿童，已在当前和历史问卷中核验。
- 隐私标签从不收集改为涉及，声明应用功能使用声纹、音频、录音、文字信息和搜索词。仅申报数据类别，没有上传实际录音或声纹。此为对本地处理的保守申报，平台对纯本地处理是否属于收集仍需核对。没有勾选广告、分析、第三方披露和跨境传输用途，模型下载请求的网络元数据仍需单独审查。
- APP 类型按默认 ModelScope 下载源暂存为服务器在中国大陆。应用无自建推理服务器，同时存在 Hugging Face 备选，服务器分类仍需按平台口径确认。此前临时选过境外，最终已修正并重新载入核验。备案按用户决定暂不处理。
- 联系方式保留后台已有值，由用户自行处理。未填证件号或备案主体资料。个人主办类型尝试填写后未持久化。

## 尚未满足的发行条件

1. 在华为后台选择并上传已签名的最终分发包。签名构建已完成，当前签名 HAP 摘要已记录。
2. 真机回归和当前候选版本的真实模型验证。本次按用户决定将真机验证作为范围外事项，不能据此证明真实模型推理、音频权限和后台音频行为。
3. 市场截图已由用户上传。仍需在后台为当前未签名候选包选择最终发布包，并确认截图与候选版本一致。
4. AI 文本和音频生成已声明，后台要求 AI 标识材料和相关资质。仓库资料不能证明已具备所需资质或完成标识合规。
5. 备案不作为本次发布准备的阻塞项，按用户决定暂不处理。联系人和后台主体信息由用户处理。若华为后台在提交前强制要求备案或主体材料，仍需按平台要求补齐。
6. 引擎 MIT 不覆盖所有模型和依赖。THIRD_PARTY_NOTICES.md 中模型转换、CAM++ 镜像、Matcha/Vocos、声线、词典及运行时转分发审查仍开放，不能宣称全球分发授权已全部核实。
7. 全球分发目前以默认中文商店资料为主。英语本地化尚未填写，不影响本次按用户决定形成发布准备结论。

因此，本次完成了最新引擎接入、自动化验证、未签名构建和市场草稿字段。按用户决定，真机验证、截图准备和备案不再阻塞当前准备结论。正式提交前仍需完成发行签名、选择最终包，并处理 AI 资质与模型及依赖的全球分发授权。
