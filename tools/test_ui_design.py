"""Regression examples for check_ui_design.py, runnable via unittest discovery."""
import json
from pathlib import Path
import tempfile
import unittest

from check_ui_design import MAIN, SPEAKERS, check, luminance, source_errors, theme_errors


class DesignChecks(unittest.TestCase):
    def test_checkout(self):
        self.assertEqual(check(), [])

    def test_comments_and_labels_are_not_attributes(self):
        code = """Text('https://example.com/.fontFamily(foo)') // .fontFamily('A')
                  /* top: 68, $r('app.color.unknown') */
                  Text(".backgroundColor('#FAFAFA')")
                  .backgroundColor('#33000000').fontColor($r('app.color.ink'))
                  .padding({ top: 16 })"""
        self.assertEqual(source_errors(code, {"ink"}), [])

    def test_multiline_attributes(self):
        cases = {
            ".fontFamily /* note */ \n ('Sans')": "system-font",
            ".padding({ top :\n72, left: 16 })": "title-inset",
            '.fontColor(["#FFff1122"])': "opaque-color",
            ".backgroundColor('#FAFAFA')": "opaque-color",
            ".fontColor($r( 'app.color.typo' ))": "missing color typo",
            ".mode(NavigationMode.Auto)": "auto-navigation",
        }
        for code, rule in cases.items():
            with self.subTest(code=code):
                self.assertIn(rule, source_errors(code, set())[0])

    def test_ellipsis_belongs_to_the_same_view(self):
        valid = """Text('B').textOverflow({ overflow: TextOverflow.Ellipsis })
                   .fontColor($r('app.color.ink')).maxLines( 1 )"""
        self.assertEqual(source_errors(valid, {"ink"}), [])
        self.assertEqual(source_errors("Text('A')\n.maxLines(1)\n" + valid, {"ink"}),
                         ["2: single-line-overflow"])

    def test_broken_dark_variant_and_nested_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for mode in ("base", "dark"):
                rel = Path("resources") / mode / "element/color.json"
                entries = json.loads((MAIN / rel).read_text(encoding="utf-8"))["color"]
                if mode == "dark":
                    entries = [item for item in entries if item["name"] != "speaker_0"]
                    entries.append(entries[0])
                (root / rel).parent.mkdir(parents=True)
                (root / rel).write_text(json.dumps({"color": entries}), encoding="utf-8")
            for folder in ("ui/components", "pages"):
                path = root / "ets" / folder / "Demo.ets"
                path.parent.mkdir(parents=True)
                path.write_text("Text('X').fontFamily('Sans')", encoding="utf-8")
            errors = check(root)
            self.assertIn("dark: duplicate color name", errors)
            self.assertIn("missing theme variant for speaker_0", errors)
            self.assertEqual(sum("system-font" in e for e in errors), 2)

    def test_palette_regression(self):
        self.assertEqual(luminance("#000000"), 0)
        self.assertAlmostEqual(luminance("#FFFFFF"), 1)
        palette = dict.fromkeys((*SPEAKERS, "ink_muted", "accent", "success", "action_fill"), "#FFFFFF")
        palette.update(dict.fromkeys(("canvas_bg", "surface_card", "success_soft", "playing_highlight_bg"), "#101112"))
        self.assertEqual(theme_errors(palette), [])
        palette["speaker_1"] = "#0A59F7"
        self.assertTrue(any("speaker_1/canvas_bg" in error for error in theme_errors(palette)))
        palette["speaker_1"] = "#33FFFFFF"
        self.assertTrue(any("expected opaque" in error for error in theme_errors(palette)))
        del palette["success"]
        self.assertTrue(any("missing contrast pair success/" in error for error in theme_errors(palette)))
