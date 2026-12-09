"""Native configuration gates. Runs on any host with CMake and a C++17 toolchain; no OHOS SDK."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
SRC = APP / "entry/src/main/cpp"
CMAKE = os.environ.get("CMAKE", "cmake")


class NativeGateTests(unittest.TestCase):
    def test_missing_llama_is_a_configure_failure_only_when_enabled(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for flag in ["ON", "OFF"]:
                proc = subprocess.run(
                    [CMAKE, "-S", str(SRC), "-B", str(root / flag),
                     f"-DENABLE_LLAMA_CPP={flag}", f"-DLLAMA_CPP_DIR={root / 'missing'}"],
                    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                if flag == "ON":
                    self.assertNotEqual(0, proc.returncode, proc.stdout)
                    self.assertIn("LLAMA_CPP_DIR", proc.stdout)
                else:
                    self.assertEqual(0, proc.returncode, proc.stdout)

    def test_wrong_cached_checkout_fails_before_link(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dep = root / "llama"
            subprocess.run(["git", "init", "-q", str(dep)], check=True)
            (dep / "include").mkdir()
            (dep / "include/llama.h").write_text("// dummy\n")
            (dep / "CMakeLists.txt").write_text("add_library(llama INTERFACE)\n")
            subprocess.run(["git", "-C", str(dep), "add", "CMakeLists.txt", "include/llama.h"], check=True)
            subprocess.run(["git", "-C", str(dep), "-c", "user.name=Fixture", "-c",
                            "user.email=fixture@example.invalid", "commit", "-qm", "fixture"], check=True)
            proc = subprocess.run([CMAKE, "-S", str(SRC), "-B", str(root / "build"),
                                   "-DENABLE_LLAMA_CPP=ON", f"-DLLAMA_CPP_DIR={dep}"],
                                  text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertNotEqual(0, proc.returncode, proc.stdout)
            self.assertIn("Expected pinned llama.cpp", proc.stdout)


if __name__ == "__main__":
    unittest.main()
