# HarmonyOS UI

修改耳边译页面、资源、交互或显示文案前，先读 [设计规范](docs/ui-design/README.md)，按[回归表](docs/ui-design/regression.md)找到所有调用入口。优先复用 `ets/ui/theme` 与 `ets/ui/components`。变更已有决策时同步说明理由与验收方法。

从仓库根目录运行 `python tools/check_ui_design.py` 和 `python -B -m unittest discover -s tools -p test_ui_design.py`。另记构建、真机覆盖与未测项，静态通过不能证明屏幕效果。
