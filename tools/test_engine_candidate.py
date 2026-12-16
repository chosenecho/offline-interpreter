import contextlib
import io
import unittest
from unittest.mock import patch

import engine


class CandidateTests(unittest.TestCase):
    def check(self, parents, allow=True, same=False, chain=(), warn=False):
        def git(_, op, *args):
            if op == "rev-parse":
                if args[0].endswith("^{tree}"):
                    return "same" if same else args[0]
                return "main"
            if op == "rev-list":
                return parents
            return ""

        self.output = io.StringIO()
        with patch.object(engine, "git", side_effect=git), contextlib.redirect_stdout(self.output):
            return engine.compare_main(4 if allow else None, chain, warn_on_drift=warn)

    def test_drift_warning(self):
        with patch.dict(engine.LOCK, {"repository": "test"}, clear=True):
            self.assertEqual(self.check("", allow=False, warn=True), "main")
            self.assertIn("::warning file=engine.lock.json::", self.output.getvalue())
            self.check("", allow=False, same=True, warn=True)
            self.assertNotIn("::warning", self.output.getvalue())

    def test_warning_does_not_bypass_candidate_checks(self):
        with patch.dict(engine.LOCK, {"candidatePr": 4}):
            for allow in (True, False):
                with self.subTest(allow=allow), self.assertRaises(SystemExit):
                    self.check("different main", allow=allow, warn=True)

    def test_pinned_chain(self):
        valid = f"{engine.REVISION} second\nsecond first\nfirst main"
        chain = ("second", "first")
        self.assertEqual(self.check(valid, chain=chain), "main")
        for invalid in (valid.replace("second", "other"), valid.replace("main", "old"),
                        valid + " extra", valid.splitlines()[0]):
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                self.check(invalid, chain=chain)
        with self.assertRaises(SystemExit):
            self.check(valid, chain=chain, allow=False)

    def test_exact_candidate_only(self):
        valid = engine.REVISION + " main"
        self.assertEqual(self.check(valid), "main")
        with self.assertRaises(SystemExit):
            self.check(valid, allow=False)
        for invalid in ["different main", engine.REVISION + " old", valid + " other"]:
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                self.check(invalid)

    def test_same_tree_after_merge(self):
        self.assertEqual(self.check("", allow=False, same=True), "main")
