"""Exercise simulator selection in scripts/pick-simulator.sh."""
import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "pick-simulator.sh"


class PickSimulatorTests(unittest.TestCase):
    def run_picker(self, devices_payload, extra_env=None):
        with tempfile.TemporaryDirectory() as root:
            bin_dir = pathlib.Path(root) / "bin"
            bin_dir.mkdir()
            payload_file = pathlib.Path(root) / "devices.json"
            payload_file.write_text(json.dumps(devices_payload), encoding="utf-8")
            fake_xcrun = bin_dir / "xcrun"
            fake_xcrun.write_text(f"#!/usr/bin/env bash\ncat {payload_file}\n", encoding="utf-8")
            fake_xcrun.chmod(fake_xcrun.stat().st_mode | stat.S_IXUSR)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"}
            env.pop("WN_TEST_DEVICE_NAME", None)
            if extra_env:
                env.update(extra_env)
            return subprocess.run(
                [str(SCRIPT)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )

    def test_prefers_booted_iphone_on_newest_runtime(self):
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 16", "udid": "OLD-BOOTED", "isAvailable": True, "state": "Booted"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone Air", "udid": "NEW-BOOTED", "isAvailable": True, "state": "Booted"},
                    {"name": "iPhone 17", "udid": "NEW-SHUTDOWN", "isAvailable": True, "state": "Shutdown"},
                ],
            }
        }
        res = self.run_picker(payload)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "platform=iOS Simulator,id=NEW-BOOTED")

    def test_falls_back_to_newest_shutdown_iphone_when_none_booted(self):
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 16", "udid": "OLD-BOOTED", "isAvailable": True, "state": "Booted"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone 17", "udid": "NEW-SHUTDOWN", "isAvailable": True, "state": "Shutdown"},
                ],
            }
        }
        res = self.run_picker(payload)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "platform=iOS Simulator,id=NEW-SHUTDOWN")

    def test_respects_explicit_device_name_override(self):
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone 17", "udid": "OTHER-BOOTED", "isAvailable": True, "state": "Booted"},
                    {"name": "iPhone Air", "udid": "EXACT-AIR", "isAvailable": True, "state": "Shutdown"},
                ],
            }
        }
        res = self.run_picker(payload, extra_env={"WN_TEST_DEVICE_NAME": "iPhone Air"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "platform=iOS Simulator,id=EXACT-AIR")


if __name__ == "__main__":
    unittest.main()
