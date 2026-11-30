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


def make_pbxproj_sample(app_build: str, nse_build: str) -> str:
    return (
        "\t\tAAA /* whitenoise-ios */ = {\n"
        "\t\t\tisa = PBXNativeTarget;\n"
        "\t\t\tbuildConfigurationList = 111111111111111111111111;\n"
        "\t\t};\n"
        "\t\tBBB /* NotificationServiceExtension */ = {\n"
        "\t\t\tisa = PBXNativeTarget;\n"
        "\t\t\tbuildConfigurationList = 222222222222222222222222;\n"
        "\t\t};\n"
        "\t\t111111111111111111111111 /* list */ = {\n"
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        "\t\t\t\tAAAAAAAAAAAAAAAAAAAAAAAA /* Release-Production */,\n"
        "\t\t\t);\n"
        "\t\t};\n"
        "\t\t222222222222222222222222 /* list */ = {\n"
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        "\t\t\t\tBBBBBBBBBBBBBBBBBBBBBBBB /* Release-Production */,\n"
        "\t\t\t);\n"
        "\t\t};\n"
        "\t\tAAAAAAAAAAAAAAAAAAAAAAAA /* Release-Production */ = {\n"
        "\t\t\tisa = XCBuildConfiguration;\n"
        "\t\t\tbuildSettings = {\n"
        f"\t\t\t\tCURRENT_PROJECT_VERSION = {app_build};\n"
        "\t\t\t\tMARKETING_VERSION = 2026.11.28;\n"
        "\t\t\t};\n"
        '\t\t\tname = "Release-Production";\n'
        "\t\t};\n"
        "\t\tBBBBBBBBBBBBBBBBBBBBBBBB /* Release-Production */ = {\n"
        "\t\t\tisa = XCBuildConfiguration;\n"
        "\t\t\tbuildSettings = {\n"
        f"\t\t\t\tCURRENT_PROJECT_VERSION = {nse_build};\n"
        "\t\t\t\tMARKETING_VERSION = 2026.11.28;\n"
        "\t\t\t};\n"
        '\t\t\tname = "Release-Production";\n'
        "\t\t};\n"
    )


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

    def test_matching_fixture_succeeds_and_mismatch_raises_version_mismatch(self):
        matching = make_pbxproj_sample("54", "54")
        mv, cpv = read_app_version.parse_pbxproj_versions(
            matching,
            targets=["whitenoise-ios", "NotificationServiceExtension"],
            configuration="Release-Production",
        )
        self.assertEqual((mv, cpv), ("2026.11.28", "54"))

        mismatched = make_pbxproj_sample("54", "55")
        with self.assertRaisesRegex(ValueError, "Version mismatch"):
            read_app_version.parse_pbxproj_versions(
                mismatched,
                targets=["whitenoise-ios", "NotificationServiceExtension"],
                configuration="Release-Production",
            )


class FakeAscClient:
    def __init__(self, responses):
        self.responses = responses
        self.calls = []

    def request(self, method, path, body=None):
        self.calls.append((method, path, body))
        key = (method, path.split("?")[0])
        if key not in self.responses:
            raise AssertionError(f"Unexpected ASC call: {method} {path}")
        return self.responses[key]


class AscPromoteTests(unittest.TestCase):
    def test_validate_release_tag(self):
        asc_promote.validate_release_tag("v2026.11.28", "2026.11.28", "54")
        asc_promote.validate_release_tag("v2026.11.28-build.55", "2026.11.28", "55")
        with self.assertRaises(ValueError):
            asc_promote.validate_release_tag("v2026.11.29", "2026.11.28", "54")
        with self.assertRaises(ValueError):
            asc_promote.validate_release_tag("v2026.11.28-build.54", "2026.11.28", "55")

    def test_extract_changelog_notes_and_plain_whats_new(self):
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
            plain = asc_promote.markdown_to_plain_whats_new(notes)
            self.assertEqual(plain, "Fixed\n\n- Fixed a crash.")
            fallback = asc_promote.extract_changelog_notes(p, "2026.12.01")
            self.assertEqual(fallback, "Release 2026.12.01.")

    def test_idempotent_retry_when_already_promoted(self):
        client = FakeAscClient(
            {
                ("GET", "/apps"): {"data": [{"id": "app-1"}]},
                ("GET", "/builds"): {
                    "data": [{"id": "build-54", "attributes": {"processingState": "VALID"}}]
                },
                ("GET", "/apps/app-1/appStoreVersions"): {
                    "data": [
                        {"id": "ver-1", "attributes": {"appStoreState": "WAITING_FOR_REVIEW"}}
                    ]
                },
                ("GET", "/appStoreVersions/ver-1/build"): {"data": {"id": "build-54"}},
            }
        )
        result = asc_promote.promote_build(
            client,
            bundle_id="dev.ipf.whitenoise.ios",
            platform="IOS",
            version="2026.11.28",
            build_number="54",
            release_notes="Fixed a crash.",
        )
        self.assertTrue(result["already_promoted"])
        self.assertEqual(result["app_store_version_id"], "ver-1")

    def test_non_editable_version_with_different_build_raises_conflict(self):
        client = FakeAscClient(
            {
                ("GET", "/apps"): {"data": [{"id": "app-1"}]},
                ("GET", "/builds"): {
                    "data": [{"id": "build-55", "attributes": {"processingState": "VALID"}}]
                },
                ("GET", "/apps/app-1/appStoreVersions"): {
                    "data": [
                        {"id": "ver-1", "attributes": {"appStoreState": "READY_FOR_SALE"}}
                    ]
                },
                ("GET", "/appStoreVersions/ver-1/build"): {"data": {"id": "build-54"}},
            }
        )
        with self.assertRaisesRegex(RuntimeError, "non-editable state"):
            asc_promote.promote_build(
                client,
                bundle_id="dev.ipf.whitenoise.ios",
                platform="IOS",
                version="2026.11.28",
                build_number="55",
                release_notes="Fixed a crash.",
            )

    def test_skips_whats_new_when_requested_locale_is_missing(self):
        client = FakeAscClient(
            {
                ("GET", "/apps"): {"data": [{"id": "app-1"}]},
                ("GET", "/builds"): {
                    "data": [{"id": "build-54", "attributes": {"processingState": "VALID"}}]
                },
                ("GET", "/apps/app-1/appStoreVersions"): {
                    "data": [
                        {"id": "ver-1", "attributes": {"appStoreState": "PREPARE_FOR_SUBMISSION"}}
                    ]
                },
                ("PATCH", "/appStoreVersions/ver-1/relationships/build"): {},
                ("GET", "/appStoreVersions/ver-1/appStoreVersionLocalizations"): {
                    "data": [{"id": "loc-fr", "attributes": {"locale": "fr-FR"}}]
                },
            }
        )
        result = asc_promote.promote_build(
            client,
            bundle_id="dev.ipf.whitenoise.ios",
            platform="IOS",
            version="2026.11.28",
            build_number="54",
            release_notes="English notes",
            locale="en-US",
        )
        self.assertFalse(result["notes_updated"])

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
