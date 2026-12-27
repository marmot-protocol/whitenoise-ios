#!/usr/bin/env bash
# Extract Swift line coverage from an .xcresult and optionally gate on it.
# Ports sloth/scripts/check-coverage.sh to this repo's xccov-based toolchain.
#
# Usage:
#   check-coverage.sh                          # print line-coverage % only
#   check-coverage.sh --min 40                 # exit 1 if below 40%
#   check-coverage.sh --warnings-file out.txt  # dump 0%-covered files to out.txt
#   check-coverage.sh path/to/Foo.xcresult     # read a non-default result bundle
set -euo pipefail

cd "$(dirname "$0")/.."

exec python3 - "$@" <<'PY'
from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys

SOURCE_ROOTS = ("whitenoise-ios", "Shared", "NotificationServiceExtension")
IGNORE_MARKER = "// coverage:ignore-file"
# Greedy `.*` anchors to the innermost source root so checkouts under paths
# containing `whitenoise-ios` (e.g. `/Users/runner/work/whitenoise-ios/whitenoise-ios/Shared/...`)
# resolve to `Shared/...` rather than `whitenoise-ios/Shared/...`.
ROOTS_RE = re.compile(r".*/((?:" + "|".join(re.escape(r) for r in SOURCE_ROOTS) + r")/.*)$")


def to_repo_relative(raw_path: str, repo_root: pathlib.Path) -> str | None:
    if ".xcassets/" in raw_path:
        return None
    for candidate in (pathlib.Path(raw_path), pathlib.Path(os.path.realpath(raw_path))):
        try:
            rel = candidate.relative_to(repo_root).as_posix()
        except ValueError:
            continue
        if rel.split("/", 1)[0] in SOURCE_ROOTS:
            return rel
    match = ROOTS_RE.match(raw_path)
    return match.group(1) if match else None


def print_error(msg: str) -> None:
    sys.stderr.write(f"\033[31;1m{msg}\033[0m\n")


def print_success(msg: str) -> None:
    sys.stderr.write(f"\033[32;1m{msg}\033[0m\n")


def print_warning(msg: str) -> None:
    sys.stderr.write(f"\033[33;1m{msg}\033[0m\n")


def has_ignore_marker(path: pathlib.Path) -> bool:
    try:
        return IGNORE_MARKER in path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return False


def main(argv: list[str]) -> int:
    xcresult = "build/TestResults.xcresult"
    min_coverage: float | None = None
    warnings_file = ""

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--min":
            if i + 1 >= len(argv):
                print_error("Error: --min requires a numeric value.")
                return 2
            min_coverage = float(argv[i + 1])
            i += 2
        elif arg == "--warnings-file":
            if i + 1 >= len(argv):
                print_error("Error: --warnings-file requires a path.")
                return 2
            warnings_file = argv[i + 1]
            i += 2
        else:
            xcresult = arg
            i += 1

    if not os.path.exists(xcresult):
        print_error(f"Error: {xcresult} not found. Run scripts/test.sh first.")
        return 1

    proc = subprocess.run(
        ["xcrun", "xccov", "view", "--report", "--json", xcresult],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        print_error(f"Error: no coverage in {xcresult}. Was it built with -enableCodeCoverage YES?")
        return 1

    report = json.loads(proc.stdout)
    repo_root = pathlib.Path.cwd().resolve()
    reported: set[str] = set()
    uncovered: list[str] = []
    covered = 0
    executable = 0

    for target in report.get("targets", []):
        if "test" in (target.get("name") or "").lower():
            continue
        for entry in target.get("files", []):
            raw_path = entry.get("path") or ""
            rel = to_repo_relative(raw_path, repo_root)
            if not rel:
                continue
            if has_ignore_marker(pathlib.Path(rel)):
                continue
            reported.add(rel)
            cov = int(entry.get("coveredLines") or 0)
            exe = int(entry.get("executableLines") or 0)
            covered += cov
            executable += exe
            if cov == 0 and exe > 0:
                uncovered.append(rel)

    unreported = 0
    swift_files: list[str] = []
    for root in SOURCE_ROOTS:
        root_path = pathlib.Path(root)
        if not root_path.is_dir():
            continue
        for swift_path in root_path.rglob("*.swift"):
            if not swift_path.is_file():
                continue
            rel = swift_path.as_posix()
            if ".xcassets/" in rel:
                continue
            swift_files.append(rel)

    for rel in sorted(swift_files):
        if rel in reported:
            continue
        if has_ignore_marker(pathlib.Path(rel)):
            continue
        if unreported == 0:
            print_warning("First-party file(s) not instrumented (warn-only, not counted):")
        print_warning(f"   - {rel}")
        unreported += 1

    coverage_val = (covered / executable * 100.0) if executable > 0 else 0.0
    coverage_str = f"{coverage_val:.2f}"

    if uncovered:
        print_warning(f"{len(uncovered)} file(s) with 0% coverage")
    if warnings_file:
        pathlib.Path(warnings_file).write_text(
            "".join(f"{path}\n" for path in sorted(uncovered)),
            encoding="utf-8",
        )

    if min_coverage is None:
        print(coverage_str)
        return 0

    if float(coverage_str) >= min_coverage:
        print_success(f"✅ Coverage: {coverage_str}%")
        return 0

    print_error(f"❌ Coverage: {coverage_str}% (below minimum {min_coverage:g}%)")
    return 1


raise SystemExit(main(sys.argv[1:]))
PY
