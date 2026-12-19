# 开发入口

先读[产品与工程设计](DESIGN.md)和[版本记录](CHANGELOG.md)，再核对工作区、应用配置及引擎锁。行为、架构或持久化约定改变时，同步更新设计中的决策、理由和验收方法。面向用户的变化和依赖升级记入未发布区。构建与测试命令只维护在 [HarmonyOS 指南](harmony-app/README.md)。发布前按设计中的版本规则核对产物，避免提交本地签名配置。

# HarmonyOS UI

修改耳边译页面、资源、交互或显示文案前，先读 [设计规范](docs/ui-design/README.md)，按[回归表](docs/ui-design/regression.md)找到所有调用入口。优先复用 `ets/ui/theme` 与 `ets/ui/components`。变更已有决策时同步说明理由与验收方法。

从仓库根目录运行 `python tools/check_ui_design.py` 和 `python -B -m unittest discover -s tools -p test_ui_design.py`。另记构建、真机覆盖与未测项，静态通过不能证明屏幕效果。
