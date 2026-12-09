#!/usr/bin/env python3
"""No SDK, device or weights needed. Linux host: Python 3, Node 24+, git, CMake, C++17."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

APP = Path(__file__).resolve().parents[1]
CPP = APP / 'entry/src/main/cpp'
HOST = APP / 'tests/host'


def run(*args):
    command = [str(a) for a in args]
    print('+', ' '.join(command), flush=True)
    subprocess.run(command, cwd=APP, check=True)


def main():
    run('node', '--test', *sorted((APP / 'tests').glob('*.test.cjs')), *sorted(HOST.glob('*.cjs')))
    run(sys.executable, APP / 'tests/verify-kokoro-resources.py')
    run(sys.executable, APP / 'tools/tests/test_build_gates.py')
    run(sys.executable, APP / 'tools/tests/test_powershell_wrappers.py')
    with tempfile.TemporaryDirectory() as tmp:
        for name, sources in [('funasr-prompt', []), ('segmenter-overlap', [CPP / 'segmenter_engine.cpp'])]:
            exe = Path(tmp) / name
            run(os.environ.get('CXX', 'c++'), '-std=c++17', HOST / (name+'.test.cpp'), *sources, '-ldl', '-o', exe)
            run(exe)
    print('Host checks passed. No HAP, Hypium or device inference has been exercised.')


if __name__ == '__main__':
    main()
