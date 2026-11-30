import base64
import importlib.util
import json
import pathlib
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def load_module(name: str, rel_path: str):
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / rel_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


read_app_version = load_module("read_app_version", "scripts/ci/read-app-version.py")
asc_promote = load_module("asc_promote", "scripts/ci/asc-promote.py")


class ReadAppVersionTests(unittest.TestCase):
    def test_reads_repo_pbxproj_production_versions(self):
        text = (REPO_ROOT / "whitenoise-ios.xcodeproj/project.pbxproj").read_text(
            encoding="utf-8"
        )
        mv, cpv = read_app_version.parse_pbxproj_versions(
            text,
            targets=["whitenoise-ios", "NotificationServiceExtension"],
            configuration="Release-Production",
        )
        self.assertRegex(mv, r"^\d{4}\.\d{1,2}\.\d{1,2}$")
        self.assertTrue(cpv.isdigit())

    def test_detects_target_version_mismatch(self):
        sample = """
        AAA /* whitenoise-ios */ = {
            isa = PBXNativeTarget;
            buildConfigurationList = 111111111111111111111111;
        };
        BBB /* NotificationServiceExtension */ = {
            isa = PBXNativeTarget;
            buildConfigurationList = 222222222222222222222222;
        };
        111111111111111111111111 /* list */ = {
            isa = XCConfigurationList;
            buildConfigurations = (
                AAAAAAAAAAAAAAAAAAAAAAAA /* Release-Production */,
            );
        };
        222222222222222222222222 /* list */ = {
            isa = XCConfigurationList;
            buildConfigurations = (
                BBBBBBBBBBBBBBBBBBBBBBBB /* Release-Production */,
            );
        };
        AAAAAAAAAAAAAAAAAAAAAAAA /* Release-Production */ = {
            isa = XCBuildConfiguration;
            buildSettings = {
                CURRENT_PROJECT_VERSION = 54;
                MARKETING_VERSION = 2026.11.28;
            };
            name = "Release-Production";
        };
        BBBBBBBBBBBBBBBBBBBBBBBB /* Release-Production */ = {
            isa = XCBuildConfiguration;
            buildSettings = {
                CURRENT_PROJECT_VERSION = 55;
                MARKETING_VERSION = 2026.11.28;
            };
            name = "Release-Production";
        };
        """
        with self.assertRaises(ValueError):
            read_app_version.parse_pbxproj_versions(
                sample,
                targets=["whitenoise-ios", "NotificationServiceExtension"],
                configuration="Release-Production",
            )


class AscPromoteTests(unittest.TestCase):
    def test_validate_release_tag(self):
        asc_promote.validate_release_tag("v2026.11.28", "2026.11.28", "54")
        asc_promote.validate_release_tag("v2026.11.28-build.55", "2026.11.28", "55")
        with self.assertRaises(ValueError):
            asc_promote.validate_release_tag("v2026.11.29", "2026.11.28", "54")
        with self.assertRaises(ValueError):
            asc_promote.validate_release_tag("v2026.11.28-build.54", "2026.11.28", "55")

    def test_extract_changelog_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "CHANGELOG.md"
            p.write_text(
                "# Changelog\n\n"
                "## Unreleased\n\n- WIP\n\n"
                "## 2026.11.28\n\n### Fixed\n\n- Fixed a crash.\n\n"
                "## 2026.11.01\n\n- Older.\n",
                encoding="utf-8",
            )
            notes = asc_promote.extract_changelog_notes(p, "2026.11.28")
            self.assertEqual(notes, "### Fixed\n\n- Fixed a crash.")
            fallback = asc_promote.extract_changelog_notes(p, "2026.12.01")
            self.assertEqual(fallback, "Release 2026.12.01.")

    def test_make_asc_jwt_with_ephemeral_ec_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            key_path = pathlib.Path(tmp) / "test.p8"
            subprocess.run(
                [
                    "openssl",
                    "ecparam",
                    "-name",
                    "prime256v1",
                    "-genkey",
                    "-noout",
                    "-out",
                    str(key_path),
                ],
                check=True,
                capture_output=True,
            )
            token = asc_promote.make_asc_jwt("KEY123", "ISS456", key_path, now=1700000000)
            parts = token.split(".")
            self.assertEqual(len(parts), 3)
            header = json.loads(base64.urlsafe_b64decode(parts[0] + "=="))
            payload = json.loads(base64.urlsafe_b64decode(parts[1] + "=="))
            sig = base64.urlsafe_b64decode(parts[2] + "==")
            self.assertEqual(header, {"alg": "ES256", "kid": "KEY123", "typ": "JWT"})
            self.assertEqual(payload["iss"], "ISS456")
            self.assertEqual(payload["aud"], "appstoreconnect-v1")
            self.assertEqual(payload["exp"] - payload["iat"], 1200)
            self.assertEqual(len(sig), 64)


if __name__ == "__main__":
    unittest.main()
