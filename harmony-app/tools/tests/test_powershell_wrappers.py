"""Linux only: run the real PowerShell entry points with synthetic vendor CLIs. Not Hypium/device evidence."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
PWSH = os.environ.get("PWSH") or shutil.which("pwsh")


@unittest.skipUnless(PWSH and sys.platform.startswith("linux"), "optional: Linux with PowerShell 7")
class WrapperFailureTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app, self.sdk, self.bin = [self.root / s for s in ["app", "sdk", "bin"]]
        for p in [self.app / 'tools', self.sdk / 'sdk', self.bin]:
            p.mkdir(parents=True)
        for name in ['build_harmony.ps1', 'build_native_ohos.ps1', 'tools/llama-revision.txt', 'tools/bench_mate80.cpp']:
            shutil.copyfile(APP / name, self.app / name)
        (self.app / 'entry/src/main/cpp').mkdir(parents=True)
        (self.app / 'entry/src/main/cpp/placeholder.h').touch()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", USERPROFILE=str(self.root))

    def stub(self, path, script):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\nset -eu\n' + script + '\n')
        path.chmod(0o755)

    def ps(self, name, *args, **env):
        return subprocess.run([PWSH, '-NoProfile', '-File', str(self.app / name), '-DevEcoRoot', str(self.sdk), *args],
                              env=dict(self.env, **env), text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def test_hypium_exit_and_fresh_nonempty_results_required(self):
        self.stub(self.bin / 'robocopy', 'exit 1')  # ordinary successful copy on Windows
        self.stub(self.bin / 'ohpm', '[ "$1" = install ]')
        self.stub(self.sdk / 'tools/hvigor/bin/hvigorw.js', 'exit 1')  # only the node stub is launched
        self.stub(self.sdk / 'tools/node/node.exe', '''
[ "$(basename "$1")" = hvigorw.js ] && [ "$2" = test ] && [ "$4" = module=entry@default ] || exit 18
f=entry/.test/default/intermediates/test/coverage_data/test_result.txt
mkdir -p "$(dirname "$f")"
case "$MODE" in
pass) echo 'Tests run: 2, Failure: 0, Error: 0, Pass: 2, Ignore: 0' > "$f";;
fail) echo 'Tests run: 2, Failure: 1, Error: 0, Pass: 1, Ignore: 0' > "$f";;
zero) echo 'Tests run: 0, Failure: 0, Error: 0, Pass: 0, Ignore: 0' > "$f";;
none) : ;;
error) exit 19 ;;
esac''')
        # Same shadow: a missing new report must not reuse the preceding green report.
        for mode in ['pass', 'none', 'fail', 'zero', 'error']:
            with self.subTest(mode=mode):
                r = self.ps('build_harmony.ps1', '-Action','test','-ShadowRoot',str(self.root / 'shadow'), MODE=mode)
                self.assertEqual(mode == 'pass', r.returncode == 0, r.stdout)

    def test_fetch_and_second_abi_failures_preserve_preexisting_outputs(self):
        native = self.sdk / 'sdk/default/openharmony/native'
        self.stub(native / 'build-tools/cmake/bin/ninja.exe', 'exit 99')
        self.stub(native / 'llvm/bin/llvm-strip.exe', '[ -s "$2" ]')
        (native / 'build/cmake').mkdir(parents=True)
        (native / 'build/cmake/ohos.toolchain.cmake').touch()
        self.stub(native / 'build-tools/cmake/bin/cmake.exe', '''
if [ "$1" = "--build" ]; then
  case "$2" in *x86_64) exit 22;; esac
  echo candidate > "$2/liboffline_ai_napi.so"
else
  while [ "$1" != -B ]; do shift; done
  mkdir -p "$2"
fi''')
        self.stub(self.bin / 'git', '''
case " $* " in
  *" fetch "*) exit 21 ;;
  *" rev-parse HEAD "*) echo "$PIN" ;;
esac''')
        pin = (self.app / 'tools/llama-revision.txt').read_text().strip()
        cache = self.root / 'cache'
        outputs = [self.app / 'entry/libs' / abi / 'liboffline_ai_napi.so' for abi in ['arm64-v8a','x86_64']]
        for p in outputs:
            p.parent.mkdir(parents=True)
            p.write_text('previous-success')
        for scenario in ['failed-fetch','failed-second-abi']:
            with self.subTest(scenario=scenario):
                if scenario == 'failed-second-abi':
                    header = cache / ('llama-'+pin) / 'include/llama.h'
                    header.parent.mkdir(parents=True)
                    header.touch()
                r = self.ps('build_native_ohos.ps1', '-CacheRoot',str(cache), PIN=pin)
                self.assertNotEqual(0, r.returncode, r.stdout)
                self.assertIn('failed (21)' if scenario == 'failed-fetch' else 'failed (22)',r.stdout)
                for p in outputs:
                    self.assertEqual('previous-success',p.read_text())


if __name__ == '__main__':
    unittest.main()
