#!/usr/bin/env python3
"""Run all Python unit-test files under scripts/tests/ concurrently.

`python3 -m unittest discover -s scripts/tests` runs every module and test
method serially, so subprocess-heavy suites like `test_test_sh.py` stall
`just checks` and CI's `Static checks` lane. Running test cases concurrently
with `ThreadPoolExecutor` preserves each test's isolated `TemporaryDirectory`
while printing output in deterministic sorted order.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import pathlib
import subprocess
import sys
import unittest


def discover_test_ids(test_file: pathlib.Path) -> list[str]:
    loader = unittest.TestLoader()
    suite = loader.discover(str(test_file.parent), pattern=test_file.name)
    ids: list[str] = []

    def walk(node: unittest.TestSuite | unittest.TestCase) -> None:
        if isinstance(node, unittest.TestSuite):
            for child in node:
                walk(child)
        else:
            ids.append(node.id())

    walk(suite)
    return ids


def run_target(target: str, root: pathlib.Path, *, test_dir: pathlib.Path | None = None) -> tuple[str, int, str]:
    env = dict(os.environ)
    if test_dir is not None:
        existing = env.get("PYTHONPATH", "")
        env["PYTHONPATH"] = f"{test_dir}{os.pathsep}{existing}" if existing else str(test_dir)
    proc = subprocess.run(
        [sys.executable, "-m", "unittest", target],
        cwd=root,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
    return target, proc.returncode, proc.stdout


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    root = pathlib.Path(__file__).resolve().parents[1]
    tests_dir = root / "scripts/tests"
    if args:
        test_files = [pathlib.Path(a) for a in args]
    else:
        test_files = sorted(tests_dir.glob("test_*.py"))
    if not test_files:
        print(f"error: no test_*.py files found under {tests_dir}", file=sys.stderr)
        return 1

    # Fan out individual test methods for subprocess-heavy suites (`test_test_sh.py`)
    # so they run concurrently alongside the other test modules.
    targets: list[tuple[str, pathlib.Path | None]] = []
    for test_file in test_files:
        if test_file.name == "test_test_sh.py":
            for test_id in discover_test_ids(test_file):
                targets.append((test_id, test_file.parent))
        else:
            targets.append((str(test_file), None))

    workers = min(len(targets), max(1, os.cpu_count() or 4))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda item: run_target(item[0], root, test_dir=item[1]), targets))

    status = 0
    for target, rc, output in results:
        if rc != 0:
            status = 1
            print(f"=== FAILED: {target} ===", file=sys.stderr)
            sys.stderr.write(output)
        else:
            sys.stdout.write(output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
