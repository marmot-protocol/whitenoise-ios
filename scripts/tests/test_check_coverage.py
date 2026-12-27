"""Unit tests for scripts/check-coverage.sh."""
import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-coverage.sh"


class CheckCoverageTests(unittest.TestCase):
    def run_coverage(self, report: dict, args: list[str] = ()):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            xcresult = tmp_path / "TestResults.xcresult"
            xcresult.mkdir()
            report_file = tmp_path / "report.json"
            report_file.write_text(json.dumps(report), encoding="utf-8")
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            fake_xcrun = bin_dir / "xcrun"
            fake_xcrun.write_text(
                f'#!/usr/bin/env bash\ncat "{report_file}"\n',
                encoding="utf-8",
            )
            fake_xcrun.chmod(fake_xcrun.stat().st_mode | stat.S_IXUSR)
            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            return subprocess.run(
                [str(SCRIPT), *args, str(xcresult)],
                capture_output=True,
                text=True,
                env=env,
                cwd=ROOT,
                check=False,
            )

    def test_computes_percentage_skips_test_targets_and_writes_warnings(self):
        # Simulate GitHub Actions runner path where the checkout directory itself
        # contains `whitenoise-ios/whitenoise-ios/...`.
        ci_root = "/Users/runner/work/whitenoise-ios/whitenoise-ios"
        report = {
            "targets": [
                {
                    "name": "Whitenoise.app",
                    "files": [
                        {
                            "path": f"{ci_root}/whitenoise-ios/Core/AppState.swift",
                            "coveredLines": 75,
                            "executableLines": 100,
                        },
                        {
                            "path": f"{ci_root}/Shared/LocalNotificationProjection.swift",
                            "coveredLines": 0,
                            "executableLines": 100,
                        },
                    ],
                },
                {
                    "name": "whitenoise-iosTests.xctest",
                    "files": [
                        {
                            "path": f"{ci_root}/whitenoise-ios/Core/IgnoredTestTarget.swift",
                            "coveredLines": 100,
                            "executableLines": 100,
                        }
                    ],
                },
            ]
        }
        with tempfile.TemporaryDirectory() as out_dir:
            warn_file = pathlib.Path(out_dir) / "zero.txt"
            res = self.run_coverage(report, ["--warnings-file", str(warn_file)])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "37.50")
            self.assertEqual(
                warn_file.read_text(encoding="utf-8").splitlines(),
                ["Shared/LocalNotificationProjection.swift"],
            )

    def test_min_threshold_pass_and_fail(self):
        report = {
            "targets": [
                {
                    "name": "Whitenoise.app",
                    "files": [
                        {
                            "path": f"{ROOT}/whitenoise-ios/Core/AppState.swift",
                            "coveredLines": 45,
                            "executableLines": 100,
                        }
                    ],
                }
            ]
        }
        pass_res = self.run_coverage(report, ["--min", "40"])
        self.assertEqual(pass_res.returncode, 0, pass_res.stderr)
        fail_res = self.run_coverage(report, ["--min", "50"])
        self.assertEqual(fail_res.returncode, 1)


if __name__ == "__main__":
    unittest.main()
