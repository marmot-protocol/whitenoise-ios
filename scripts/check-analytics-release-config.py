#!/usr/bin/env python3
"""Presence-only preflight for a built main-app Info.plist; never print keys."""
import plistlib
import sys
from urllib.parse import urlsplit

REQUIRED_KEYS = (
    "WhiteNoiseProductAnalyticsEndpoint",
    "WhiteNoiseProductAnalyticsAppKey",
    "WhiteNoiseProductAnalyticsOperator",
    "WhiteNoiseProductAnalyticsRetention",
)


def validate_info_plist(info):
    missing = [key for key in REQUIRED_KEYS if not isinstance(info.get(key), str)
               or not info[key].strip() or info[key].startswith("$(")]
    if missing:
        raise ValueError("Analytics rollout blocked: unresolved " + ", ".join(missing))
    try:
        url = urlsplit(info[REQUIRED_KEYS[0]])
        port = url.port
        valid_endpoint = (url.scheme == "https" and bool(url.hostname)
                          and not url.username and not url.password
                          and not url.query and not url.fragment
                          and (port is None or port > 0))
    except ValueError:
        valid_endpoint = False
    if not valid_endpoint:
        raise ValueError("Analytics rollout blocked: invalid events endpoint")


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1:
        sys.exit("usage: check-analytics-release-config.py <built-app/Info.plist>")
    with open(args[0], "rb") as source:
        info = plistlib.load(source)
    try:
        validate_info_plist(info)
    except ValueError as error:
        sys.exit(str(error))
    print("Analytics configuration is resolved. Deployment retention, app separation, and persisted staging ingestion still require verification.")


if __name__ == "__main__":
    main()
