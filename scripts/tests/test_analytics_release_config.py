"""Exercise the release preflight using disposable built-plist fixtures."""
import importlib.util
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "check-analytics-release-config.py"
SPEC = importlib.util.spec_from_file_location("check_analytics_release_config", SCRIPT)
ANALYTICS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ANALYTICS)


class AnalyticsReleaseConfigTests(unittest.TestCase):
    def payload(self, endpoint):
        return {
            "WhiteNoiseProductAnalyticsEndpoint": endpoint,
            "WhiteNoiseProductAnalyticsAppKey": "A-SH-fixture-only",
            "WhiteNoiseProductAnalyticsOperator": "test_operator",
            "WhiteNoiseProductAnalyticsRetention": "Fixture retention disclosure",
        }

    def run_cli(self, endpoint):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "Info.plist"
            with path.open("wb") as output:
                plistlib.dump(self.payload(endpoint), output)
            return subprocess.run([sys.executable, str(SCRIPT), str(path)],
                                  capture_output=True, text=True, check=False)

    def test_valid_https_endpoints(self):
        for endpoint in ("https://collector.example/api/v0/events",
                         "https://collector.example:8443/api/v0/events"):
            with self.subTest(endpoint=endpoint):
                ANALYTICS.validate_info_plist(self.payload(endpoint))
        self.assertEqual(self.run_cli("https://collector.example/api/v0/events").returncode, 0)

    def test_invalid_endpoints_fail_without_disclosing_configuration(self):
        invalid_endpoints = (
            "https://collector.example:not-a-port/api/v0/events",
            "https://collector.example:65536/api/v0/events",
            "https://collector.example:0/api/v0/events",
            "https://[invalid/api/v0/events",
            "http://collector.example/api/v0/events",
            "https://user:password@collector.example/api/v0/events",
            "https://collector.example/api/v0/events?token=private",
            "https://collector.example/api/v0/events#fragment",
        )
        for endpoint in invalid_endpoints:
            with self.subTest(endpoint=endpoint):
                with self.assertRaises(ValueError) as ctx:
                    ANALYTICS.validate_info_plist(self.payload(endpoint))
                message = str(ctx.exception)
                self.assertIn("invalid events endpoint", message)
                self.assertNotIn(endpoint, message)
                self.assertNotIn("A-SH-fixture-only", message)

        # CLI smoke check confirms non-zero exit with no traceback or leaked credentials.
        endpoint = "https://user:password@collector.example/api/v0/events?token=private"
        result = self.run_cli(endpoint)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid events endpoint", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertNotIn(endpoint, result.stdout + result.stderr)
        self.assertNotIn("A-SH-fixture-only", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
