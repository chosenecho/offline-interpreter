import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

from check_lint import main


class LintReportTest(unittest.TestCase):
    def check(self, text):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "lint.json"
            if text is not None:
                path.write_text(text, encoding="utf-8-sig")
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                return main(path)

    def report(self, *levels, **overrides):
        counts = {"issues": len(levels), "errors": levels.count("Error"),
                  "warnings": levels.count("Warning"), "suggestions": levels.count("Suggestion"),
                  "filesChecked": 1}
        counts.update(overrides)
        return json.dumps({"summary": counts, "issues": [{"severity": item} for item in levels]})

    def test_clean_and_non_blocking_findings(self):
        self.assertEqual(self.check(self.report()), 0)
        self.assertEqual(self.check(self.report("Warning", "Suggestion")), 0)

    def test_findings_fail_even_when_tool_succeeds(self):
        self.assertEqual(self.check(self.report("Error", "Warning")), 1)

    def test_reject_inconsistent_or_unknown_severity(self):
        for report in (self.report("Error", errors=0), self.report(errors=1),
                       self.report("Fatal"), self.report(issues=False)):
            self.assertEqual(self.check(report), 1)

    def test_missing_truncated_and_wrong_structure(self):
        for report in (None, "", "{", "[]", "{}", '{"issues": [], "summary": {}}'):
            self.assertEqual(self.check(report), 1)
