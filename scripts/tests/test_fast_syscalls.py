"""Exercise .xctestrun patching in scripts/patch-xctestrun-fasttest.py."""
import importlib.util
import pathlib
import shutil
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/patch-xctestrun-fasttest.py"
SPEC = importlib.util.spec_from_file_location("patch_xctestrun_fasttest", SCRIPT)
PATCHER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PATCHER)


class FastSyscallsPatcherTests(unittest.TestCase):
    def test_patches_v1_xctestrun_without_clobbering_existing_dylibs(self):
        plist = {
            "__xctestrun_metadata__": {"FormatVersion": 1},
            "whitenoise-iosTests": {
                "TestHostPath": "__TESTROOT__/Debug-Staging-iphonesimulator/whitenoise-ios.app",
                "TestingEnvironmentVariables": {
                    "DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib",
                },
                "EnvironmentVariables": {
                    "DYLD_INSERT_LIBRARIES": "/usr/lib/libRPAC.dylib",
                },
            },
        }
        PATCHER.patch_xctestrun_plist(plist, "/cache/wn-sim-fasttest.dylib")
        # Idempotent on repeated patching.
        PATCHER.patch_xctestrun_plist(plist, "/cache/wn-sim-fasttest.dylib")
        target = plist["whitenoise-iosTests"]
        self.assertEqual(
            target["TestingEnvironmentVariables"]["DYLD_INSERT_LIBRARIES"],
            "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:/cache/wn-sim-fasttest.dylib",
        )
        self.assertEqual(
            target["EnvironmentVariables"]["DYLD_INSERT_LIBRARIES"],
            "/usr/lib/libRPAC.dylib:/cache/wn-sim-fasttest.dylib",
        )

    def test_patches_v2_xctestrun_configurations(self):
        plist = {
            "TestConfigurations": [
                {
                    "Name": "Default",
                    "TestTargets": [
                        {
                            "BlueprintName": "whitenoise-iosTests",
                            "TestingEnvironmentVariables": {
                                "DYLD_INSERT_LIBRARIES": "/usr/lib/libXCTestBundleInject.dylib",
                            },
                        }
                    ],
                }
            ]
        }
        PATCHER.patch_xctestrun_plist(plist, "/cache/wn-sim-fasttest.dylib")
        env = plist["TestConfigurations"][0]["TestTargets"][0]["TestingEnvironmentVariables"]
        self.assertEqual(
            env["DYLD_INSERT_LIBRARIES"],
            "/usr/lib/libXCTestBundleInject.dylib:/cache/wn-sim-fasttest.dylib",
        )

    def test_interposer_c_source_typechecks_cleanly(self):
        source = ROOT / "scripts/lib/wn-sim-fasttest.c"
        self.assertTrue(source.is_file())
        if not shutil.which("clang"):
            self.skipTest("clang not available")
        res = subprocess.run(
            ["clang", "-fsyntax-only", "-Wall", "-Wextra", "-Werror", str(source)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)


if __name__ == "__main__":
    unittest.main()
