"""Run with python -B -m unittest discover -s tools."""
import json
from io import BytesIO
import unittest
from zipfile import ZipFile

from check_hap import check_hap


def package(*, enabled=False, exported=False, profile="$profile:backup_config", debug=False):
    data = BytesIO()
    manifest = {
        "app": {"debug": debug, "buildMode": "debug" if debug else "release"},
        "module": {"extensionAbilities": [{
            "type": "backup", "exported": exported,
            "metadata": [{"name": "ohos.extension.backup", "resource": profile}],
        }]},
    }
    with ZipFile(data, "w") as archive:
        archive.writestr("module.json", json.dumps(manifest))
        archive.writestr("resources/base/profile/backup_config.json",
                         json.dumps({"allowToBackupRestore": enabled}))
    return data


class PackagePolicy(unittest.TestCase):
    def test_release_policy(self):
        check_hap(package(), release=True)

    def test_adaptive_requires_both_libraries(self):
        with self.assertRaises(KeyError):
            check_hap(package(), release=True, adaptive=True)
        data = package()
        with ZipFile(data, 'a') as archive:
            for lib in ('napi', 'kleidi'):
                archive.writestr('libs/arm64-v8a/liboffline_ai_' + lib + '.so', b'fixture')
        check_hap(data, release=True, adaptive=True)

    def test_backup_requires_explicit_false(self):
        for value in (True, None, "false", 0):
            with self.subTest(value=value), self.assertRaises(ValueError):
                check_hap(package(enabled=value))

    def test_backup_extension_is_private(self):
        with self.assertRaises(ValueError):
            check_hap(package(exported=True))

    def test_profile_binding(self):
        with self.assertRaises(ValueError):
            check_hap(package(profile="$profile:other"))

    def test_debug_not_accepted_for_release(self):
        check_hap(package(debug=True))
        with self.assertRaises(ValueError):
            check_hap(package(debug=True), release=True)
