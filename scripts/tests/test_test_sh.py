"""Exercise scripts/test.sh .xctestrun provenance, skip-build, and local env tuning."""
import os
import pathlib
import plistlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/test.sh"


class TestShTests(unittest.TestCase):
    def run_test_sh(self, args=(), extra_env=None, *, pre_xctestruns=(), build_writes_xctestrun=None):
        """Run scripts/test.sh with stubbed xcodebuild/xcrun and an isolated HOME."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            home = tmp_path / "home"
            dd = home / "Library/Developer/Xcode/DerivedData/whitenoise-ios-stub"
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            with (dd / "info.plist").open("wb") as f:
                plistlib.dump({"WorkspacePath": str(ROOT / "whitenoise-ios.xcodeproj")}, f)
            for name in pre_xctestruns:
                (products / name).write_text("stub", encoding="utf-8")

            log_file = tmp_path / "invocations.log"
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()

            write_line = ""
            if build_writes_xctestrun:
                target = products / build_writes_xctestrun
                write_line = f'if [ "$1" = "build-for-testing" ]; then touch "{target}"; fi\n'

            fake_xcodebuild = bin_dir / "xcodebuild"
            fake_xcodebuild.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "xcodebuild|OS=%s|GATE=%s|%s\\n" '
                '"${TEST_RUNNER_OS_ACTIVITY_MODE:-}" "${TEST_RUNNER_WN_TEST_GATE_CORES:-}" "$*" '
                f'>> "{log_file}"\n'
                f"{write_line}"
                'if [ "$1" = "test-without-building" ]; then echo "Test run with 1 tests in 1 suite passed after 0.01s"; fi\n',
                encoding="utf-8",
            )
            fake_xcodebuild.chmod(fake_xcodebuild.stat().st_mode | stat.S_IXUSR)

            fake_xcrun = bin_dir / "xcrun"
            fake_xcrun.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "xcrun|%s\\n" "$*" >> "{log_file}"\n',
                encoding="utf-8",
            )
            fake_xcrun.chmod(fake_xcrun.stat().st_mode | stat.S_IXUSR)

            env = {
                "PATH": f"{bin_dir}:/usr/bin:/bin",
                "HOME": str(home),
                "WN_TEST_DESTINATION": "platform=iOS Simulator,id=STUB-UDID",
                "WN_TEST_RESULT_BUNDLE": str(tmp_path / "TestResults.xcresult"),
            }
            if extra_env:
                env.update(extra_env)

            res = subprocess.run(
                [str(SCRIPT), *args],
                capture_output=True,
                text=True,
                env=env,
                cwd=ROOT,
                check=False,
            )
            invocations = log_file.read_text(encoding="utf-8").splitlines() if log_file.exists() else []
            return res, invocations

    def test_stale_default_derived_data_is_cleared_and_falls_back_to_project(self):
        # Simulates Xcode writing to a custom DerivedData path while a stale
        # Staging .xctestrun still sits in ~/Library/Developer/Xcode/DerivedData.
        res, invocations = self.run_test_sh(
            pre_xctestruns=("Whitenoise (Staging)_iphonesimulator27.2-arm64.xctestrun",),
            build_writes_xctestrun=None,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        test_lines = [l for l in invocations if "test-without-building" in l]
        self.assertEqual(len(test_lines), 1)
        self.assertNotIn("-xctestrun", test_lines[0])
        self.assertIn("-project whitenoise-ios.xcodeproj", test_lines[0])

    def test_fresh_staging_xctestrun_is_reused_and_local_env_defaults_applied(self):
        res, invocations = self.run_test_sh(
            pre_xctestruns=("Whitenoise (Production)_iphonesimulator27.2-arm64.xctestrun",),
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        test_lines = [l for l in invocations if "test-without-building" in l]
        self.assertEqual(len(test_lines), 1)
        self.assertIn("OS=disable|GATE=8|", test_lines[0])
        self.assertIn("Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun", test_lines[0])

    def test_skip_build_ignores_production_xctestrun_and_fails_before_booting_simulator(self):
        res, invocations = self.run_test_sh(
            extra_env={"WN_TEST_SKIP_BUILD": "1"},
            pre_xctestruns=("Whitenoise (Production)_iphonesimulator27.2-arm64.xctestrun",),
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("no Staging .xctestrun found", res.stderr)
        self.assertEqual(invocations, [])

    def test_ci_does_not_receive_local_env_defaults(self):
        res, invocations = self.run_test_sh(
            extra_env={"CI": "true"},
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        build_lines = [l for l in invocations if "build-for-testing" in l]
        test_lines = [l for l in invocations if "test-without-building" in l]
        self.assertEqual(len(build_lines), 1)
        self.assertEqual(len(test_lines), 1)
        self.assertIn("OS=|GATE=|", test_lines[0])
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", build_lines[0])
        self.assertNotIn("-packageCachePath", build_lines[0])
        self.assertNotIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build_lines[0])

    def test_local_run_enables_shared_caches_and_opt_out_disables_them(self):
        res, invocations = self.run_test_sh(
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        build_lines = [l for l in invocations if "build-for-testing" in l]
        self.assertEqual(len(build_lines), 1)
        self.assertIn("-packageCachePath", build_lines[0])
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build_lines[0])
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", build_lines[0])

        res_off, inv_off = self.run_test_sh(
            extra_env={"WN_TEST_LOCAL_CACHE": "0", "WN_TEST_INDEX_STORE": "1"},
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res_off.returncode, 0, res_off.stderr)
        build_off = [l for l in inv_off if "build-for-testing" in l]
        self.assertEqual(len(build_off), 1)
        self.assertNotIn("-packageCachePath", build_off[0])
        self.assertNotIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build_off[0])
        self.assertNotIn("COMPILER_INDEX_STORE_ENABLE=NO", build_off[0])


if __name__ == "__main__":
    unittest.main()
