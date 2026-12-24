#!/usr/bin/env python3
"""Read and validate MARKETING_VERSION and CURRENT_PROJECT_VERSION from Xcode pbxproj.

Verifies that all specified native targets (by default the iOS app,
NotificationServiceExtension and ShareExtension) agree on both MARKETING_VERSION and
CURRENT_PROJECT_VERSION for the requested build configuration.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys


def parse_pbxproj_versions(
    pbxproj_text: str,
    *,
    targets: list[str],
    configuration: str,
) -> tuple[str, str]:
    target_config_lists: dict[str, str] = {}
    for m in re.finditer(
        r"/\*\s*([^*]+?)\s*\*/\s*=\s*\{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};",
        pbxproj_text,
        re.S,
    ):
        target_name = m.group(1).strip()
        body = m.group(2)
        cl = re.search(r"buildConfigurationList = ([A-F0-9]{24})\b", body)
        if cl:
            target_config_lists[target_name] = cl.group(1)

    config_lists: dict[str, list[str]] = {}
    for m in re.finditer(
        r"([A-F0-9]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa = XCConfigurationList;.*?buildConfigurations = \((.*?)\);",
        pbxproj_text,
        re.S,
    ):
        list_id = m.group(1)
        cfg_ids = re.findall(r"([A-F0-9]{24})", m.group(2))
        config_lists[list_id] = cfg_ids

    configs: dict[str, tuple[str, str | None, str | None]] = {}
    for m in re.finditer(
        r"([A-F0-9]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa = XCBuildConfiguration;(.*?)\n\t\t\};",
        pbxproj_text,
        re.S,
    ):
        cfg_id = m.group(1)
        body = m.group(2)
        name_m = re.search(r'name = ("[^"]+"|[^;]+);', body)
        if not name_m:
            continue
        cfg_name = name_m.group(1).strip().strip('"')
        mv_m = re.search(r'MARKETING_VERSION = ("[^"]+"|[^;]+);', body)
        cpv_m = re.search(r'CURRENT_PROJECT_VERSION = ("[^"]+"|[^;]+);', body)
        mv = mv_m.group(1).strip().strip('"') if mv_m else None
        cpv = cpv_m.group(1).strip().strip('"') if cpv_m else None
        configs[cfg_id] = (cfg_name, mv, cpv)

    resolved: dict[str, tuple[str, str]] = {}
    for target in targets:
        if target not in target_config_lists:
            raise ValueError(f"PBXNativeTarget '{target}' not found in pbxproj")
        list_id = target_config_lists[target]
        cfg_ids = config_lists.get(list_id, [])
        matched = None
        for cid in cfg_ids:
            cfg = configs.get(cid)
            if cfg and cfg[0] == configuration:
                matched = cfg
                break
        if matched is None:
            raise ValueError(
                f"Build configuration '{configuration}' not found for target '{target}'"
            )
        _, mv, cpv = matched
        if not mv or not cpv:
            raise ValueError(
                f"Target '{target}' ({configuration}) is missing MARKETING_VERSION or CURRENT_PROJECT_VERSION"
            )
        resolved[target] = (mv, cpv)

    unique = set(resolved.values())
    if len(unique) != 1:
        details = ", ".join(
            f"{t}={mv} ({cpv})" for t, (mv, cpv) in sorted(resolved.items())
        )
        raise ValueError(
            f"Version mismatch across targets for '{configuration}': {details}"
        )

    return next(iter(unique))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--pbxproj",
        default="whitenoise-ios.xcodeproj/project.pbxproj",
        help="Path to project.pbxproj",
    )
    parser.add_argument(
        "--configuration",
        default="Release-Production",
        help="Build configuration name to inspect",
    )
    parser.add_argument(
        "--target",
        action="append",
        dest="targets",
        help="Native target name to verify (repeatable)",
    )
    parser.add_argument(
        "--format",
        choices=("shell", "json"),
        default="json",
        help="Output format",
    )
    args = parser.parse_args(argv)

    targets = args.targets or ["whitenoise-ios", "NotificationServiceExtension", "ShareExtension"]
    text = pathlib.Path(args.pbxproj).read_text(encoding="utf-8")
    try:
        marketing_version, build_number = parse_pbxproj_versions(
            text, targets=targets, configuration=args.configuration
        )
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.format == "shell":
        print(f"MARKETING_VERSION={marketing_version}")
        print(f"CURRENT_PROJECT_VERSION={build_number}")
    else:
        print(
            json.dumps(
                {
                    "marketing_version": marketing_version,
                    "current_project_version": build_number,
                    "configuration": args.configuration,
                    "targets": targets,
                }
            )
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
