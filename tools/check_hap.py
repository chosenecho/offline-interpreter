"""Verify packaged privacy policy before publishing a HarmonyOS build."""
import argparse
import json
from pathlib import Path
from zipfile import ZipFile


def check_hap(path: Path, release: bool = False, adaptive: bool = False) -> None:
    with ZipFile(path) as package:
        if adaptive:
            for lib in ("liboffline_ai_napi.so", "liboffline_ai_kleidi.so"):
                if package.getinfo("libs/arm64-v8a/" + lib).file_size <= 0:
                    raise ValueError(f"Missing ARM backend: {lib}")
        manifest = json.loads(package.read("module.json"))
        config = json.loads(package.read("resources/base/profile/backup_config.json"))
    if config.get("allowToBackupRestore") is not False:
        raise ValueError("System backup and restore must be disabled")
    extensions = [item for item in manifest["module"]["extensionAbilities"] if item["type"] == "backup"]
    if len(extensions) != 1 or extensions[0].get("exported") is not False:
        raise ValueError("Expected a single non-exported backup extension")
    bindings = [item.get("resource") for item in extensions[0]["metadata"]
                if item.get("name") == "ohos.extension.backup"]
    if bindings != ["$profile:backup_config"]:
        raise ValueError("Backup extension must use the checked policy")
    if release and (manifest["app"].get("debug") is not False or manifest["app"].get("buildMode") != "release"):
        raise ValueError("Expected a non-debug release package")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hap", type=Path)
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--adaptive", action="store_true")
    args = parser.parse_args()
    check_hap(args.hap, args.release, args.adaptive)
