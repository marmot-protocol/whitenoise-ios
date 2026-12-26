"""Exercise shard partitioning and simulator selection in scripts/test-sharded.py."""
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/test-sharded.py"
SPEC = importlib.util.spec_from_file_location("test_sharded", SCRIPT)
SHARDED = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SHARDED)


class TestShardingTests(unittest.TestCase):
    def test_format_swift_testing_func_id(self):
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", ""), "foo()")
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", "afterSending sends: Bool"), "foo(afterSending:)")
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", "_ value: Int, flag: Bool"), "foo(_:flag:)")
        self.assertEqual(
            SHARDED.format_swift_testing_func_id("foo", "pair: (Int, String), map: [String: Int]"),
            "foo(pair:map:)",
        )

    def test_build_shards_preserves_lossless_catchall_invariant(self):
        explicit, catchall_skips = SHARDED.build_shards(ROOT / "whitenoise-iosTests", 4)
        self.assertEqual(len(explicit), 3)
        # Explicit shards must be non-empty and pairwise disjoint.
        seen = set()
        for shard in explicit:
            self.assertGreater(len(shard), 0)
            for item in shard:
                self.assertNotIn(item, seen, f"duplicate shard item: {item}")
                seen.add(item)
        # Catch-all skip list must equal the exact union of explicit shards.
        self.assertEqual(set(catchall_skips), seen)
        self.assertEqual(len(catchall_skips), len(seen))
        # AppStateBootstrapTests must be split across explicit shards (not kept monolithic).
        for shard in explicit:
            asb_items = [item for item in shard if "/AppStateBootstrapTests/" in item]
            self.assertGreater(len(asb_items), 10)

    def test_select_simulators_prefers_newest_runtime_and_booted_first(self):
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 16", "udid": "OLD-1", "isAvailable": True, "state": "Booted"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone 18 Pro", "udid": "NEW-S1", "isAvailable": True, "state": "Shutdown"},
                    {"name": "iPhone 17", "udid": "NEW-B1", "isAvailable": True, "state": "Booted"},
                    {"name": "iPhone Air", "udid": "NEW-S2", "isAvailable": True, "state": "Shutdown"},
                    {"name": "iPad Pro", "udid": "IPAD", "isAvailable": True, "state": "Booted"},
                ],
            }
        }
        selected = SHARDED.select_simulators(payload, 2)
        self.assertEqual([s["udid"] for s in selected], ["NEW-B1", "NEW-S1"])

    def test_find_staging_xctestrun_ignores_production_and_picks_newest(self):
        with tempfile.TemporaryDirectory() as tmp:
            products = pathlib.Path(tmp)
            prod = products / "Whitenoise (Production)_iphonesimulator27.3-arm64.xctestrun"
            prod.write_text("prod", encoding="utf-8")
            self.assertIsNone(SHARDED.find_staging_xctestrun(products))

            older = products / "Whitenoise (Staging)_iphonesimulator27.2-arm64.xctestrun"
            newer = products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun"
            older.write_text("old", encoding="utf-8")
            newer.write_text("new", encoding="utf-8")
            os.utime(older, (1000, 1000))
            os.utime(newer, (2000, 2000))
            self.assertEqual(SHARDED.find_staging_xctestrun(products), newer)

    def _sim_payload(self, count: int) -> str:
        return json.dumps({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": f"iPhone 17 #{i}", "udid": f"SIM-{i}", "isAvailable": True, "state": "Booted"}
                    for i in range(count)
                ]
            }
        })

    def test_main_runs_explicit_and_catchall_shards_and_cleans_temp_xctestrun(self):
        with tempfile.TemporaryDirectory() as tmp:
            dd = pathlib.Path(tmp) / "dd"
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            xctestrun = products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun"
            with xctestrun.open("wb") as f:
                plistlib.dump({"whitenoise-iosTests": {"TestHostPath": "stub"}}, f)

            recorded = []

            def fake_run(cmd, **kwargs):
                if cmd[0] == "xcrun":
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if len(cmd) >= 2 and "patch-xctestrun-fasttest.py" in cmd[1]:
                    # Copy plist to patched target path
                    pathlib.Path(cmd[3]).write_bytes(pathlib.Path(cmd[2]).read_bytes())
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[0] == "xcodebuild" and cmd[1] == "test-without-building":
                    recorded.append((cmd, kwargs.get("env", {})))
                    return subprocess.CompletedProcess(
                        cmd, 0, "Test run with 5 tests in 1 suite passed after 0.100 seconds.\n", ""
                    )
                raise AssertionError(f"unexpected subprocess.run: {cmd}")

            logs = pathlib.Path(tmp) / "logs"
            with mock.patch.dict(os.environ, {"WN_TEST_DERIVED_DATA": str(dd), "WN_TEST_FAST_SYSCALLS": "1"}, clear=False), \
                 mock.patch.object(SHARDED.subprocess, "check_output", return_value=self._sim_payload(2)), \
                 mock.patch.object(SHARDED.subprocess, "run", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = SHARDED.main(["--shards", "2", "--skip-build"], log_dir=logs)

            self.assertEqual(rc, 0)
            self.assertEqual(len(recorded), 2)
            only_sets = [[a.removeprefix("-only-testing:") for a in cmd if a.startswith("-only-testing:")] for cmd, _ in recorded]
            skip_sets = [[a.removeprefix("-skip-testing:") for a in cmd if a.startswith("-skip-testing:")] for cmd, _ in recorded]
            # One shard has explicit -only-testing items, the catch-all skips that exact set.
            explicit = [s for s in only_sets if s]
            catchall = [s for s in skip_sets if s]
            self.assertEqual(len(explicit), 1)
            self.assertEqual(len(catchall), 1)
            self.assertEqual(set(explicit[0]), set(catchall[0]))
            # Temp patched xctestrun was cleaned up.
            self.assertEqual(list(products.glob(".wn-fasttest-sharded-*")), [])

    def test_main_fails_when_shard_matches_zero_tests(self):
        with tempfile.TemporaryDirectory() as tmp:
            dd = pathlib.Path(tmp) / "dd"
            logs = pathlib.Path(tmp) / "logs"
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            xctestrun = products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun"
            xctestrun.write_text("stub", encoding="utf-8")

            def fake_run(cmd, **kwargs):
                if cmd[0] == "xcrun":
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                return subprocess.CompletedProcess(cmd, 0, "Test run with 0 tests in 0 suites passed after 0.001 seconds.\n", "")

            with mock.patch.dict(os.environ, {"WN_TEST_DERIVED_DATA": str(dd), "WN_TEST_FAST_SYSCALLS": "0"}, clear=False), \
                 mock.patch.object(SHARDED.subprocess, "check_output", return_value=self._sim_payload(2)), \
                 mock.patch.object(SHARDED.subprocess, "run", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = SHARDED.main(["--shards", "2", "--skip-build"], log_dir=logs)
            self.assertEqual(rc, 1)
            for idx in (0, 1):
                log_file = logs / f"TestResults-shard-{idx}.log"
                self.assertTrue(log_file.is_file())
                self.assertIn("Test run with 0 tests", log_file.read_text(encoding="utf-8"))

    def test_main_fails_on_nonzero_shard_exit_writes_only_failed_log_and_clears_stale(self):
        with tempfile.TemporaryDirectory() as tmp:
            dd = pathlib.Path(tmp) / "dd"
            logs = pathlib.Path(tmp) / "logs"
            logs.mkdir()
            stale = logs / "TestResults-shard-1.log"
            stale.write_text("stale previous failure", encoding="utf-8")
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            (products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun").write_text("stub", encoding="utf-8")

            def fake_run(cmd, **kwargs):
                if cmd[0] == "xcrun":
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if "SIM-0" in " ".join(cmd):
                    return subprocess.CompletedProcess(
                        cmd, 65, "✘ Test broken() failed\nTest run with 5 tests in 1 suite failed after 0.500 seconds.\n", ""
                    )
                return subprocess.CompletedProcess(
                    cmd, 0, "Test run with 10 tests in 2 suites passed after 0.200 seconds.\n", ""
                )

            with mock.patch.dict(os.environ, {"WN_TEST_DERIVED_DATA": str(dd), "WN_TEST_FAST_SYSCALLS": "0"}, clear=False), \
                 mock.patch.object(SHARDED.subprocess, "check_output", return_value=self._sim_payload(2)), \
                 mock.patch.object(SHARDED.subprocess, "run", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = SHARDED.main(["--shards", "2", "--skip-build"], log_dir=logs)

            self.assertEqual(rc, 1)
            self.assertFalse(stale.exists(), "stale shard log from prior run should be cleared")
            failed_log = logs / "TestResults-shard-0.log"
            self.assertTrue(failed_log.is_file())
            self.assertIn("✘ Test broken() failed", failed_log.read_text(encoding="utf-8"))

    def test_single_simulator_fallback_forwards_skip_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            dd = pathlib.Path(tmp) / "dd"
            logs = pathlib.Path(tmp) / "logs"
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            (products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun").write_text("stub", encoding="utf-8")

            captured = {}

            def fake_run(cmd, **kwargs):
                captured["cmd"] = cmd
                captured["env"] = kwargs.get("env", {})
                return subprocess.CompletedProcess(cmd, 0)

            with mock.patch.dict(os.environ, {"WN_TEST_DERIVED_DATA": str(dd)}, clear=False), \
                 mock.patch.object(SHARDED.subprocess, "check_output", return_value=self._sim_payload(1)), \
                 mock.patch.object(SHARDED.subprocess, "run", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = SHARDED.main(["--shards", "2", "--skip-build"], log_dir=logs)

            self.assertEqual(rc, 0)
            self.assertTrue(captured["cmd"][0].endswith("scripts/test.sh"))
            self.assertEqual(captured["env"].get("WN_TEST_SKIP_BUILD"), "1")


if __name__ == "__main__":
    unittest.main()
