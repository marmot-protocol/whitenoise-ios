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
                with (products / name).open("wb") as f:
                    plistlib.dump({"whitenoise-iosTests": {"TestHostPath": "stub"}}, f)

            log_file = tmp_path / "invocations.log"
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()

            write_line = ""
            if build_writes_xctestrun:
                stub_plist = tmp_path / "stub_xctestrun.plist"
                with stub_plist.open("wb") as f:
                    plistlib.dump({"whitenoise-iosTests": {"TestHostPath": "stub"}}, f)
                target = products / build_writes_xctestrun
                write_line = (
                    'if [ "$1" = "build-for-testing" ]; then '
                    f'cp "{stub_plist}" "{target}"; '
                    'fi\n'
                )

            copied_dir = tmp_path / "seen_xctestruns"
            copied_dir.mkdir()
            fake_xcodebuild = bin_dir / "xcodebuild"
            fake_xcodebuild.write_text(
                "#!/usr/bin/env bash\n"
                'copied=""\n'
                'prev=""\n'
                'for arg in "$@"; do\n'
                '  if [ "$prev" = "-xctestrun" ] && [ -f "$arg" ]; then\n'
                f'    copied="{copied_dir}/seen_$$.plist"\n'
                '    cp "$arg" "$copied"\n'
                '  fi\n'
                '  prev="$arg"\n'
                'done\n'
                f'printf "xcodebuild|OS=%s|GATE=%s|PLIST=%s|%s\\n" '
                '"${TEST_RUNNER_OS_ACTIVITY_MODE:-}" "${TEST_RUNNER_WN_TEST_GATE_CORES:-}" "$copied" "$*" '
                f'>> "{log_file}"\n'
                f"{write_line}"
                'if [ "$1" = "test-without-building" ]; then echo "Test run with 1 tests in 1 suite passed after 0.01s"; fi\n',
                encoding="utf-8",
            )
            fake_xcodebuild.chmod(fake_xcodebuild.stat().st_mode | stat.S_IXUSR)

            fake_xcrun = bin_dir / "xcrun"
            fake_xcrun.write_text(
                "#!/usr/bin/env bash\n"
                'if [ "$1" = "--sdk" ]; then echo "/fake/sdk"; exit 0; fi\n'
                f'printf "xcrun|%s\\n" "$*" >> "{log_file}"\n',
                encoding="utf-8",
            )
            fake_xcrun.chmod(fake_xcrun.stat().st_mode | stat.S_IXUSR)

            for tool, body in (
                ("clang", '#!/usr/bin/env bash\nout=""; while [ $# -gt 0 ]; do if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi; done; touch "$out"\n'),
                ("codesign", "#!/usr/bin/env bash\nexit 0\n"),
            ):
                p = bin_dir / tool
                p.write_text(body, encoding="utf-8")
                p.chmod(p.stat().st_mode | stat.S_IXUSR)

            env = {
                "PATH": f"{bin_dir}:/usr/bin:/bin",
                "HOME": str(home),
                "WN_TEST_DESTINATION": "platform=iOS Simulator,id=STUB-UDID",
                "WN_TEST_RESULT_BUNDLE": str(tmp_path / "TestResults.xcresult"),
                "WN_TEST_FAST_SYSCALLS": "0",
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
            raw_invocations = log_file.read_text(encoding="utf-8").splitlines() if log_file.exists() else []
            invocations = []
            for line in raw_invocations:
                if line.startswith("xcodebuild|") and "|PLIST=" in line:
                    parts = line.split("|", 4)
                    plist_path = parts[3].removeprefix("PLIST=")
                    injected = ""
                    if plist_path and pathlib.Path(plist_path).is_file():
                        with pathlib.Path(plist_path).open("rb") as f:
                            payload = plistlib.load(f)
                        injected = (
                            payload.get("whitenoise-iosTests", {})
                            .get("TestingEnvironmentVariables", {})
                            .get("DYLD_INSERT_LIBRARIES", "")
                        )
                    line = f"{parts[0]}|{parts[1]}|{parts[2]}|DYLD={injected}|{parts[4]}"
                invocations.append(line)
            leftover_fasttest = [p.name for p in products.glob(".wn-fasttest-*")]
            self.assertEqual(leftover_fasttest, [], f"leaked temp xctestrun files: {leftover_fasttest}")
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

    def test_local_run_enables_shared_caches(self):
        res, invocations = self.run_test_sh(
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        build_lines = [l for l in invocations if "build-for-testing" in l]
        self.assertEqual(len(build_lines), 1)
        self.assertIn("-packageCachePath", build_lines[0])
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build_lines[0])
        self.assertIn("SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES", build_lines[0])
        self.assertIn("CLANG_ENABLE_PREFIX_MAPPING=YES", build_lines[0])
        self.assertIn("CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES", build_lines[0])
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=8000000000", build_lines[0])
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", build_lines[0])

    def test_local_run_cache_and_index_store_opt_out(self):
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

    def test_fast_syscalls_patches_xctestrun_raises_gate_and_cleans_up(self):
        # Truly unset/empty local WN_TEST_FAST_SYSCALLS defaults to 1, patches a
        # temp .xctestrun with the interposer dylib, raises local gate to 32,
        # and removes the temp file on exit (asserted inside run_test_sh).
        res, invocations = self.run_test_sh(
            extra_env={"WN_TEST_FAST_SYSCALLS": ""},
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        test_lines = [l for l in invocations if "test-without-building" in l]
        self.assertEqual(len(test_lines), 1)
        self.assertIn("OS=disable|GATE=32|DYLD=", test_lines[0])
        self.assertIn("wn-sim-fasttest-", test_lines[0])
        self.assertIn(".wn-fasttest-", test_lines[0])

    def test_fast_syscalls_preserves_explicit_user_gate_override(self):
        # Explicit user gate override is preserved even when fast_syscalls=1.
        res_ovr, inv_ovr = self.run_test_sh(
            extra_env={"WN_TEST_FAST_SYSCALLS": "1", "TEST_RUNNER_WN_TEST_GATE_CORES": "12"},
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res_ovr.returncode, 0, res_ovr.stderr)
        test_ovr = [l for l in inv_ovr if "test-without-building" in l]
        self.assertIn("OS=disable|GATE=12|DYLD=", test_ovr[0])

    def test_ci_leaves_fast_syscalls_off_by_default(self):
        # CI leaves fast syscalls off by default and exits 0 cleanly with empty cleanup_files.
        res_ci, inv_ci = self.run_test_sh(
            extra_env={"CI": "true", "WN_TEST_FAST_SYSCALLS": ""},
            build_writes_xctestrun="Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun",
        )
        self.assertEqual(res_ci.returncode, 0, res_ci.stderr)
        test_ci = [l for l in inv_ci if "test-without-building" in l]
        self.assertNotIn(".wn-fasttest-", test_ci[0])
        self.assertIn("DYLD=|", test_ci[0])


if __name__ == "__main__":
    unittest.main()
