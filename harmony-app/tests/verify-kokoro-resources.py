#!/usr/bin/env python3
"""Check offline TTS release inputs (#6/#11). Optionally inspect a freshly built HAP.

python harmony-app/tests/verify-kokoro-resources.py [--hap path/to/entry.hap]
This does not download models and does not prove initialization or audible playback.
"""
import argparse
import hashlib
import io
import re
import sys
import zipfile
from pathlib import Path

MAIN = Path(__file__).resolve().parents[1] / "entry/src/main"
ASSET = "espeak-ng-data.zip"
MODELS = {"model.int8.onnx", "voices.bin", "tokens.txt", "lexicon-us-en.txt", "lexicon-zh.txt",
          "date-zh.fst", "number-zh.fst", "phone-zh.fst"}


def required_espeak_members(catalog):
    match = re.search(r"^const KOKORO_ESPEAK_REQUIRED_FILES: string\[\] = \[([^\]]*)\];", catalog, re.M)
    names = re.findall(r"'([^']+)'", match.group(1)) if match else []
    if not names or len(names) != len(set(names)):
        raise ValueError("missing or duplicate runtime eSpeak requirements")
    return names


def check_zip(payload, required_members):
    with zipfile.ZipFile(io.BytesIO(payload)) as z:
        duplicates = len(z.namelist()) != len(set(z.namelist()))
        if duplicates:
            raise ValueError("duplicate eSpeak paths")
        for name in required_members:
            if name not in z.namelist() or z.getinfo(name).file_size <= 0:
                raise ValueError(f"missing or empty eSpeak member at expected dataDir root: {name}")
        invalid = z.testzip()
        if invalid is not None:
            raise ValueError(f"invalid CRC in {invalid}")
        return len(z.infolist())


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--hap", type=Path, help="require the actual HAP to embed the validated eSpeak asset")
    args = cli.parse_args()
    catalog = (MAIN / "ets/download/OfflineModelManager.ets").read_text(encoding="utf-8")
    required_members = required_espeak_members(catalog)
    repo_asset = (MAIN / "resources/rawfile" / ASSET).read_bytes()
    count = check_zip(repo_asset, required_members)
    # Only check distributable input names, not whether a remote model presently downloads.
    resources = set(re.findall(r"relativePath:\s*'kokoro-tts/([^']+)'", catalog))
    if not MODELS.issubset(resources):
        raise ValueError(f"missing TTS model inputs in catalog: {sorted(MODELS - resources)}")
    imports = re.compile(r"""(?:from\s+|import\s*\(\s*|import\s*)["']@kit\.CoreSpeechKit["']""")
    for p in (MAIN / "ets").rglob("*.ets"):
        if imports.search(p.read_text(encoding="utf-8")):
            raise ValueError(f"superseded CoreSpeechKit dependency still present: {p.relative_to(MAIN)}")
    print(f"SOURCE: {len(MODELS)} catalog inputs, eSpeak ZIP: {len(required_members)} runtime-required files, {count} CRC-checked members; no production CoreSpeechKit imports")
    if args.hap is not None:
        with zipfile.ZipFile(args.hap) as pkg:
            choices = [n for n in pkg.namelist() if n.endswith("rawfile/" + ASSET)]
            if len(choices) != 1:
                raise ValueError(f"expected exactly one rawfile/{ASSET} in HAP; got {choices}")
            packed = pkg.read(choices[0])
            if hashlib.sha256(packed).digest() != hashlib.sha256(repo_asset).digest():
                raise ValueError("HAP eSpeak bytes differ from checked-in asset")
            print(f"HAP: {choices[0]} matches checked-in asset; device synthesis not tested")
    else:
        print("HAP: not supplied; packaging and device synthesis not tested")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        sys.exit(f"Kokoro asset check failed: {exc}")
