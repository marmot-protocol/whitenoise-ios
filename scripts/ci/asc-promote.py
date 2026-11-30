#!/usr/bin/env python3
"""Promote an already-uploaded TestFlight build to an App Store Connect version.

Uses only Python stdlib + OpenSSL (for ES256 JWT signing) so CI workflows do not
need third-party Python packages. Does NOT rebuild or upload binaries; it locates
the exact (MARKETING_VERSION, CURRENT_PROJECT_VERSION) build already processed in
TestFlight and attaches it + release notes to the App Store Connect version.
"""

from __future__ import annotations

import argparse
import base64
import json
import pathlib
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ASC_API_BASE = "https://api.appstoreconnect.apple.com/v1"
EDITABLE_APP_STORE_STATES = {
    "PREPARE_FOR_SUBMISSION",
    "DEVELOPER_REJECTED",
    "REJECTED",
    "METADATA_REJECTED",
}


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def der_ecdsa_to_p1363(der: bytes, size: int = 32) -> bytes:
    """Convert an ASN.1 DER-encoded ECDSA signature to fixed-width r || s."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("Invalid DER ECDSA signature: missing SEQUENCE tag")
    idx = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    if idx >= len(der) or der[idx] != 0x02:
        raise ValueError("Invalid DER ECDSA signature: missing r INTEGER")
    r_len = der[idx + 1]
    r_bytes = der[idx + 2 : idx + 2 + r_len]
    idx = idx + 2 + r_len
    if idx >= len(der) or der[idx] != 0x02:
        raise ValueError("Invalid DER ECDSA signature: missing s INTEGER")
    s_len = der[idx + 1]
    s_bytes = der[idx + 2 : idx + 2 + s_len]

    r = int.from_bytes(r_bytes, "big")
    s = int.from_bytes(s_bytes, "big")
    return r.to_bytes(size, "big") + s.to_bytes(size, "big")


def make_asc_jwt(
    key_id: str, issuer_id: str, p8_path: pathlib.Path, now: int | None = None
) -> str:
    issued_at = int(time.time()) if now is None else now
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {
        "iss": issuer_id,
        "iat": issued_at,
        "exp": issued_at + 1200,
        "aud": "appstoreconnect-v1",
    }
    signing_input = (
        f"{b64url(json.dumps(header, separators=(',', ':')).encode('utf-8'))}."
        f"{b64url(json.dumps(payload, separators=(',', ':')).encode('utf-8'))}"
    ).encode("ascii")

    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(p8_path)],
        input=signing_input,
        capture_output=True,
        check=True,
    )
    signature = der_ecdsa_to_p1363(proc.stdout, size=32)
    return f"{signing_input.decode('ascii')}.{b64url(signature)}"


def validate_release_tag(tag: str, marketing_version: str, build_number: str) -> None:
    expected_base = f"v{marketing_version}"
    expected_rebuild = f"v{marketing_version}-build.{build_number}"
    if tag not in (expected_base, expected_rebuild):
        raise ValueError(
            f"Tag '{tag}' does not match committed version {marketing_version} "
            f"(build {build_number}); expected '{expected_base}' or '{expected_rebuild}'."
        )


def extract_changelog_notes(changelog_path: pathlib.Path, version: str) -> str:
    if not changelog_path.is_file():
        return f"Release {version}."
    text = changelog_path.read_text(encoding="utf-8")
    pattern = re.compile(
        rf"^##\s+\[?v?{re.escape(version)}\]?[^\n]*\n(.*?)(?=^##\s+|\Z)",
        re.M | re.S,
    )
    m = pattern.search(text)
    if not m:
        return f"Release {version}."
    notes = m.group(1).strip()
    return notes if notes else f"Release {version}."


def markdown_to_plain_whats_new(markdown: str) -> str:
    """Convert Markdown changelog notes into clean plain text for App Store Connect."""
    lines = []
    for raw in markdown.splitlines():
        line = re.sub(r"^#+\s*", "", raw.strip())
        lines.append(line)
    return "\n".join(lines).strip()[:4000]


class AscClient:
    def __init__(self, token: str):
        self._token = token

    def request(self, method: str, path: str, body: dict | None = None) -> dict:
        url = path if path.startswith("http") else f"{ASC_API_BASE}{path}"
        headers = {
            "Authorization": f"Bearer {self._token}",
            "Accept": "application/json",
        }
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read()
                return json.loads(raw.decode("utf-8")) if raw else {}
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError(
                f"App Store Connect API {method} {path} failed ({exc.code}): {err_body}"
            ) from exc


def promote_build(
    client: AscClient,
    *,
    bundle_id: str,
    platform: str,
    version: str,
    build_number: str,
    release_notes: str,
    locale: str = "en-US",
) -> dict:
    q_bundle = urllib.parse.quote(bundle_id)
    apps = client.request("GET", f"/apps?filter[bundleId]={q_bundle}").get("data", [])
    if not apps:
        raise RuntimeError(f"No App Store Connect app found for bundleId '{bundle_id}'.")
    app_id = apps[0]["id"]

    params = urllib.parse.urlencode(
        {
            "filter[app]": app_id,
            "filter[preReleaseVersion.version]": version,
            "filter[version]": build_number,
            "limit": "10",
        }
    )
    builds = client.request("GET", f"/builds?{params}").get("data", [])
    if not builds:
        raise RuntimeError(
            f"No uploaded TestFlight build found for {bundle_id} version {version} "
            f"(build {build_number}). Ensure the Production TestFlight workflow has "
            "finished uploading and Apple has finished processing it."
        )
    build = builds[0]
    build_id = build["id"]
    processing_state = build.get("attributes", {}).get("processingState", "UNKNOWN")
    if processing_state != "VALID":
        raise RuntimeError(
            f"Build {build_id} ({version} / {build_number}) is in state "
            f"'{processing_state}', expected 'VALID'."
        )

    v_params = urllib.parse.urlencode(
        {
            "filter[platform]": platform,
            "filter[versionString]": version,
            "limit": "10",
        }
    )
    versions = client.request("GET", f"/apps/{app_id}/appStoreVersions?{v_params}").get(
        "data", []
    )
    editable = [
        v
        for v in versions
        if v.get("attributes", {}).get("appStoreState") in EDITABLE_APP_STORE_STATES
    ]
    if editable:
        app_store_version_id = editable[0]["id"]
        created_version = False
    elif versions:
        # Handle idempotent retry when the version already moved to review/sale.
        existing = versions[0]
        existing_id = existing["id"]
        existing_state = existing.get("attributes", {}).get("appStoreState", "UNKNOWN")
        attached = client.request(
            "GET", f"/appStoreVersions/{existing_id}/build"
        ).get("data")
        attached_id = attached.get("id") if isinstance(attached, dict) else None
        if attached_id == build_id:
            return {
                "app_id": app_id,
                "build_id": build_id,
                "app_store_version_id": existing_id,
                "created_version": False,
                "already_promoted": True,
                "app_store_state": existing_state,
                "notes_updated": False,
                "version": version,
                "build_number": build_number,
                "platform": platform,
            }
        raise RuntimeError(
            f"App Store version {version} ({existing_id}) already exists in non-editable "
            f"state '{existing_state}' with build '{attached_id}' (expected '{build_id}'). "
            "Bump MARKETING_VERSION for a new App Store release."
        )
    else:
        created = client.request(
            "POST",
            "/appStoreVersions",
            {
                "data": {
                    "type": "appStoreVersions",
                    "attributes": {
                        "platform": platform,
                        "versionString": version,
                    },
                    "relationships": {
                        "app": {"data": {"type": "apps", "id": app_id}},
                    },
                }
            },
        )
        app_store_version_id = created["data"]["id"]
        created_version = True

    client.request(
        "PATCH",
        f"/appStoreVersions/{app_store_version_id}/relationships/build",
        {"data": {"type": "builds", "id": build_id}},
    )

    notes_updated = False
    plain_notes = markdown_to_plain_whats_new(release_notes)
    if plain_notes:
        locs = client.request(
            "GET",
            f"/appStoreVersions/{app_store_version_id}/appStoreVersionLocalizations?limit=50",
        ).get("data", [])
        target_loc = next(
            (l for l in locs if l.get("attributes", {}).get("locale") == locale),
            None,
        )
        if target_loc is not None:
            client.request(
                "PATCH",
                f"/appStoreVersionLocalizations/{target_loc['id']}",
                {
                    "data": {
                        "type": "appStoreVersionLocalizations",
                        "id": target_loc["id"],
                        "attributes": {"whatsNew": plain_notes},
                    }
                },
            )
            notes_updated = True
        else:
            print(
                f"warning: locale '{locale}' not found on App Store version "
                f"{app_store_version_id}; skipping whatsNew update.",
                file=sys.stderr,
            )

    return {
        "app_id": app_id,
        "build_id": build_id,
        "app_store_version_id": app_store_version_id,
        "created_version": created_version,
        "already_promoted": False,
        "notes_updated": notes_updated,
        "version": version,
        "build_number": build_number,
        "platform": platform,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--platform", choices=("IOS", "MAC_OS"), required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-number", required=True)
    parser.add_argument("--tag", help="Optional git tag to validate against version/build")
    parser.add_argument("--changelog", default="CHANGELOG.md")
    parser.add_argument("--locale", default="en-US")
    parser.add_argument("--key-id", help="App Store Connect API Key ID")
    parser.add_argument("--issuer-id", help="App Store Connect API Issuer ID")
    parser.add_argument("--p8-path", help="Path to AuthKey .p8 file")
    parser.add_argument(
        "--validate-tag-only",
        action="store_true",
        help="Validate --tag against --version/--build-number and exit",
    )
    parser.add_argument(
        "--extract-notes-only",
        action="store_true",
        help="Print extracted release notes and exit without calling App Store Connect",
    )
    args = parser.parse_args(argv)

    if args.tag:
        validate_release_tag(args.tag, args.version, args.build_number)
    if args.validate_tag_only:
        if not args.tag:
            print("error: --validate-tag-only requires --tag", file=sys.stderr)
            return 1
        return 0

    notes = extract_changelog_notes(pathlib.Path(args.changelog), args.version)
    if args.extract_notes_only:
        print(notes)
        return 0

    if not (args.key_id and args.issuer_id and args.p8_path):
        print(
            "error: --key-id, --issuer-id, and --p8-path are required unless --extract-notes-only is set",
            file=sys.stderr,
        )
        return 1

    token = make_asc_jwt(args.key_id, args.issuer_id, pathlib.Path(args.p8_path))
    result = promote_build(
        AscClient(token),
        bundle_id=args.bundle_id,
        platform=args.platform,
        version=args.version,
        build_number=args.build_number,
        release_notes=notes,
        locale=args.locale,
    )
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
