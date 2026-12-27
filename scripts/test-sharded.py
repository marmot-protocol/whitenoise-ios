#!/usr/bin/env python3
"""Run the full Staging unit-test suite sharded across multiple iOS simulators.

Xcode's `-parallel-testing-enabled YES` currently executes all Swift Testing
suites on a single simulator clone. This runner distributes the runtime-heavy
suites (splitting the 126-test `AppStateBootstrapTests` suite by function)
across N available iPhone simulators on the newest installed iOS runtime.

Safety invariant: shards 0..N-2 run explicit disjoint `-only-testing:` lists,
and shard N-1 runs with `-skip-testing:` for the exact union of shards 0..N-2.
Because `A ∪ B ∪ ... ∪ (Universe \\ (A ∪ B ∪ ...)) == Universe`, no test can
ever be silently omitted even when suites or tests are added or renamed.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import glob
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import time

TEST_TARGET = "whitenoise-iosTests"

# Heaviest gated suites first so round-robin placement balances total runtime.
HEAVY_GATED_SUITES = (
    f"{TEST_TARGET}/ConversationDraftStoreBindingTests",
    f"{TEST_TARGET}/ConversationWindowBindingTests",
    f"{TEST_TARGET}/RuntimeOwnershipTests",
    f"{TEST_TARGET}/ConversationViewTests",
    f"{TEST_TARGET}/CancellableSubscriptionAdapterTests",
    f"{TEST_TARGET}/ComposerSendingTests",
    f"{TEST_TARGET}/GroupManagementPresentationTests",
    f"{TEST_TARGET}/RemovedProfileDataTests",
    f"{TEST_TARGET}/MediaAcquisitionIntentTests",
)

TEST_FUNC_RE = re.compile(
    r"@Test(?:\([^)]*\))?\s+(?:@\w+(?:\([^)]*\))?\s+)*func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)"
)
TOP_LEVEL_TYPE_RE = re.compile(r"^(?:final\s+)?(?:struct|class)\s+([A-Za-z_][A-Za-z0-9_]*)\b", re.MULTILINE)


def format_swift_testing_func_id(name: str, params: str) -> str:
    """Format a Swift function signature into Swift Testing's `-only-testing:` id."""
    stripped = params.strip()
    if not stripped:
        return f"{name}()"
    labels = []
    depth = 0
    current = []
    for ch in stripped:
        if ch in "([<":
            depth += 1
            current.append(ch)
        elif ch in ")]>":
            depth = max(0, depth - 1)
            current.append(ch)
        elif ch == "," and depth == 0:
            labels.append("".join(current).strip())
            current = []
        else:
            current.append(ch)
    if current:
        labels.append("".join(current).strip())
    formatted = []
    for part in labels:
        if not part:
            continue
        before_colon = part.split(":", 1)[0].strip()
        first_token = before_colon.split()[0]
        formatted.append(f"{first_token}:")
    return f"{name}({''.join(formatted)})"


def discover_weighted_test_items(test_root: pathlib.Path) -> tuple[list[str], list[str]]:
    """Return (bootstrap_test_ids, ordered_other_gated_suites) under `test_root`."""
    asb_path = test_root / "AppStateBootstrapTests.swift"
    asb_ids: list[str] = []
    if asb_path.is_file():
        asb_text = asb_path.read_text(encoding="utf-8")
        for fn_name, params in TEST_FUNC_RE.findall(asb_text):
            asb_ids.append(f"{TEST_TARGET}/AppStateBootstrapTests/{format_swift_testing_func_id(fn_name, params)}")
    asb_ids = list(dict.fromkeys(asb_ids))

    gated_suites: list[str] = []
    for swift_file in sorted(test_root.rglob("*.swift")):
        if "TestSupport" in swift_file.parts or swift_file.name == "AppStateBootstrapTests.swift":
            continue
        text = swift_file.read_text(encoding="utf-8")
        if "marmotRuntimeConcurrencyLimit" not in text:
            continue
        for match in TOP_LEVEL_TYPE_RE.finditer(text):
            type_name = match.group(1)
            if type_name.endswith("Tests") or "@Suite" in text:
                gated_suites.append(f"{TEST_TARGET}/{type_name}")

    gated_suites = list(dict.fromkeys(gated_suites))
    heavy_set = set(HEAVY_GATED_SUITES)
    ordered_gated = [s for s in HEAVY_GATED_SUITES if s in gated_suites] + [
        s for s in gated_suites if s not in heavy_set
    ]
    return asb_ids, ordered_gated


def build_shards(test_root: pathlib.Path, shard_count: int) -> tuple[list[list[str]], list[str]]:
    """Return (explicit_shards[0..N-2], catchall_skip_list) for `shard_count >= 2`."""
    if shard_count < 2:
        raise ValueError("shard_count must be at least 2")
    asb_ids, ordered_gated = discover_weighted_test_items(test_root)
    buckets: list[list[str]] = [[] for _ in range(shard_count)]
    for idx, item in enumerate(asb_ids):
        buckets[idx % shard_count].append(item)
    for idx, item in enumerate(ordered_gated):
        buckets[idx % shard_count].append(item)
    explicit = buckets[:-1]
    skip_for_catchall = [item for shard in explicit for item in shard]
    return explicit, skip_for_catchall


def select_simulators(devices_payload: dict, count: int) -> list[dict]:
    """Select up to `count` available iPhone simulators on the newest iOS runtime, booted first."""
    candidates = []
    for runtime_id, devices in devices_payload.get("devices", {}).items():
        match = re.search(r"SimRuntime\.iOS-(\d+)-(\d+)$", runtime_id)
        if not match:
            continue
        version = (int(match.group(1)), int(match.group(2)))
        for device in devices:
            if device.get("isAvailable") and "iPhone" in device.get("name", ""):
                candidates.append({
                    "version": version,
                    "booted": device.get("state") == "Booted",
                    "udid": device["udid"],
                    "name": device["name"],
                })
    if not candidates:
        return []
    newest = max(c["version"] for c in candidates)
    newest_candidates = [c for c in candidates if c["version"] == newest]
    newest_candidates.sort(key=lambda c: (0 if c["booted"] else 1, c["name"], c["udid"]))
    return newest_candidates[:count]


def find_products_dir(repo_root: pathlib.Path, derived_data: str | None) -> pathlib.Path | None:
    if derived_data:
        return pathlib.Path(derived_data) / "Build/Products"
    target = os.path.realpath(repo_root / "whitenoise-ios.xcodeproj")
    best = None
    for info_path in glob.glob(os.path.expanduser("~/Library/Developer/Xcode/DerivedData/whitenoise-ios-*/info.plist")):
        try:
            ws = plistlib.load(open(info_path, "rb")).get("WorkspacePath", "")
        except Exception:
            continue
        if os.path.realpath(ws) == target:
            candidate = pathlib.Path(info_path).parent / "Build/Products"
            if candidate.is_dir():
                mtime = candidate.stat().st_mtime
                if best is None or mtime > best[0]:
                    best = (mtime, candidate)
    return best[1] if best is not None else None


def find_staging_xctestrun(products_dir: pathlib.Path | None) -> pathlib.Path | None:
    if not products_dir or not products_dir.is_dir():
        return None
    runs = sorted(
        products_dir.glob("Whitenoise (Staging)_iphonesimulator*.xctestrun"),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    return runs[0] if runs else None


def build_for_testing(repo_root: pathlib.Path, destination: str, derived_data: str | None) -> None:
    cmd = [
        "xcodebuild", "build-for-testing",
        "-project", str(repo_root / "whitenoise-ios.xcodeproj"),
        "-scheme", "Whitenoise (Staging)",
        "-destination", destination,
        "-skipPackagePluginValidation",
        "-skipMacroValidation",
    ]
    if derived_data:
        cmd.extend(["-derivedDataPath", derived_data])
    source_packages = os.environ.get("WN_TEST_SOURCE_PACKAGES")
    if source_packages:
        cmd.extend(["-clonedSourcePackagesDirPath", source_packages])

    comp_cache = os.environ.get("WN_TEST_COMPILATION_CACHE", "")
    if not os.environ.get("CI") and os.environ.get("WN_TEST_LOCAL_CACHE", "1") != "0":
        cache_root = pathlib.Path(os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/Library/Caches"))) / "whitenoise-ios"
        pkg_cache = pathlib.Path(os.environ.get("WN_TEST_PACKAGE_CACHE", str(cache_root / "SwiftPMCache")))
        pkg_cache.mkdir(parents=True, exist_ok=True)
        cmd.extend(["-packageCachePath", str(pkg_cache)])
        if not comp_cache:
            comp_cache = str(cache_root / "CompilationCache")

    cmd.extend([
        "ONLY_ACTIVE_ARCH=YES",
        "CODE_SIGN_STYLE=Manual",
        "DEVELOPMENT_TEAM=",
        "PROVISIONING_PROFILE_SPECIFIER=",
        "CODE_SIGN_IDENTITY=-",
        "CODE_SIGNING_ALLOWED=YES",
    ])
    if os.environ.get("CI") or os.environ.get("WN_TEST_INDEX_STORE", "0") != "1":
        cmd.append("COMPILER_INDEX_STORE_ENABLE=NO")
    if comp_cache:
        pathlib.Path(comp_cache).mkdir(parents=True, exist_ok=True)
        cmd.extend([
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
            f"COMPILATION_CACHE_CAS_PATH={comp_cache}",
            "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
            f"COMPILATION_CACHE_LIMIT_SIZE={os.environ.get('WN_TEST_COMPILATION_CACHE_LIMIT', '2000000000')}",
            "SWIFT_ENABLE_COMPILE_CACHE=YES",
            "CLANG_ENABLE_COMPILE_CACHE=YES",
            "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
            "CLANG_ENABLE_EXPLICIT_MODULES=YES",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
        ])
    start = time.monotonic()
    res = subprocess.run(cmd, cwd=repo_root)
    print(f"==> build-for-testing: {int(time.monotonic() - start)}s", flush=True)
    if res.returncode != 0:
        sys.exit(res.returncode)


def main(argv=None, *, log_dir: pathlib.Path | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--shards",
        type=int,
        default=int(os.environ.get("WN_TEST_SHARDS", "4")),
        help="Number of simulator shards (default: $WN_TEST_SHARDS or 4).",
    )
    parser.add_argument(
        "--skip-build",
        action="store_true",
        default=os.environ.get("WN_TEST_SKIP_BUILD") == "1",
        help="Reuse existing Staging .xctestrun without running build-for-testing.",
    )
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(__file__).resolve().parents[1]
    derived_data = os.environ.get("WN_TEST_DERIVED_DATA")

    # Fail fast before booting simulators when --skip-build has no Staging artifact.
    pre_products_dir = find_products_dir(repo_root, derived_data)
    xctestrun: pathlib.Path | None = None
    if args.skip_build:
        xctestrun = find_staging_xctestrun(pre_products_dir)
        if xctestrun is None:
            print("error: --skip-build requested but no Staging .xctestrun found — run a build first.", file=sys.stderr)
            return 1

    raw_devices = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"], text=True)
    sims = select_simulators(json.loads(raw_devices), max(1, args.shards))
    if not sims:
        print("error: no available iPhone simulator found.", file=sys.stderr)
        return 1
    if len(sims) < 2:
        if args.shards >= 2:
            print("warning: fewer than 2 simulators available; falling back to scripts/test.sh", file=sys.stderr)
        fallback_env = os.environ.copy()
        if args.skip_build:
            fallback_env["WN_TEST_SKIP_BUILD"] = "1"
        return subprocess.run([str(repo_root / "scripts/test.sh")], cwd=repo_root, env=fallback_env).returncode

    print(
        f"==> sharding across {len(sims)} simulators: "
        + ", ".join(f"{s['name']} ({'booted' if s['booted'] else 'booting'})" for s in sims),
        flush=True,
    )

    # Overlap simulator boots with build-for-testing.
    with ThreadPoolExecutor(max_workers=len(sims)) as boot_pool:
        boot_futures = [
            boot_pool.submit(
                subprocess.run,
                ["xcrun", "simctl", "bootstatus", sim["udid"], "-b"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            for sim in sims
        ]
        if not args.skip_build:
            # Clear stale Staging .xctestrun files before building so a stale artifact
            # (e.g. if Xcode writes to a custom DerivedData path) is never reused.
            if pre_products_dir and pre_products_dir.is_dir():
                for stale in pre_products_dir.glob("Whitenoise (Staging)_iphonesimulator*.xctestrun"):
                    stale.unlink(missing_ok=True)
            build_for_testing(repo_root, f"platform=iOS Simulator,id={sims[0]['udid']}", derived_data)
        t_wait = time.monotonic()
        for fut in boot_futures:
            fut.result()
        wait_s = time.monotonic() - t_wait
        if wait_s >= 1.0:
            print(f"==> simulator-boot-wait: {int(wait_s)}s", flush=True)

    if xctestrun is None:
        xctestrun = find_staging_xctestrun(find_products_dir(repo_root, derived_data))
    if xctestrun is None:
        print("error: could not locate Staging .xctestrun after build (if using custom DerivedData, set WN_TEST_DERIVED_DATA).", file=sys.stderr)
        return 1

    explicit_shards, catchall_skips = build_shards(repo_root / TEST_TARGET, len(sims))

    fast_default = "1" if not os.environ.get("CI") else "0"
    fast_syscalls = os.environ.get("WN_TEST_FAST_SYSCALLS") or fast_default
    patched_xctestrun: pathlib.Path | None = None
    run_xctestrun = xctestrun
    patcher = repo_root / "scripts/patch-xctestrun-fasttest.py"
    if fast_syscalls == "1" and patcher.is_file():
        patched_xctestrun = xctestrun.parent / f".wn-fasttest-sharded-{os.getpid()}.xctestrun"
        subprocess.run([sys.executable, str(patcher), str(xctestrun), str(patched_xctestrun)], check=True, cwd=repo_root)
        run_xctestrun = patched_xctestrun

    default_gate_cores = "16" if patched_xctestrun is not None else "8"

    def run_shard(idx: int):
        sim = sims[idx]
        cmd = [
            "xcodebuild", "test-without-building",
            "-xctestrun", str(run_xctestrun),
            "-destination", f"platform=iOS Simulator,id={sim['udid']}",
        ]
        if idx < len(explicit_shards):
            for item in explicit_shards[idx]:
                cmd.append(f"-only-testing:{item}")
        else:
            for item in catchall_skips:
                cmd.append(f"-skip-testing:{item}")
        env = os.environ.copy()
        env.setdefault("TEST_RUNNER_OS_ACTIVITY_MODE", "disable")
        env.setdefault("TEST_RUNNER_WN_TEST_GATE_CORES", default_gate_cores)
        t0 = time.monotonic()
        res = subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=repo_root)
        elapsed = time.monotonic() - t0
        combined = res.stdout + "\n" + res.stderr
        st_match = re.search(
            r"Test run with (\d+) tests? in (\d+) suites? (passed|failed) after ([\d.]+) seconds",
            combined,
        )
        xc_matches = re.findall(r"Executed (\d+) tests?, with (\d+) failures?", combined)
        return idx, sim["name"], res.returncode, elapsed, st_match.groups() if st_match else None, xc_matches[-1] if xc_matches else None, combined

    shard_log_dir = log_dir if log_dir is not None else (repo_root / "build")
    if shard_log_dir.is_dir():
        for old_log in shard_log_dir.glob("TestResults-shard-*.log"):
            old_log.unlink(missing_ok=True)

    start_tests = time.monotonic()
    try:
        with ThreadPoolExecutor(max_workers=len(sims)) as test_pool:
            results = list(test_pool.map(run_shard, range(len(sims))))
    finally:
        if patched_xctestrun is not None:
            patched_xctestrun.unlink(missing_ok=True)
    total_wall = time.monotonic() - start_tests

    total_st = 0
    total_xc = 0
    failed_shards = []
    for idx, name, rc, elapsed, st, xc, output in results:
        st_count = int(st[0]) if st else 0
        xc_count = int(xc[0]) if xc else 0
        total_st += st_count
        total_xc += xc_count
        matched_zero = rc == 0 and (st_count + xc_count) == 0
        if rc != 0:
            status_word = f"FAIL(rc={rc})"
            failed_shards.append((idx, name, "non-zero exit", output))
        elif matched_zero:
            status_word = "FAIL(0 tests)"
            failed_shards.append((idx, name, "matched 0 tests", output))
        else:
            status_word = "PASS"
        print(
            f"  shard {idx} [{name}]: {status_word} in {elapsed:.1f}s "
            f"(Swift Testing: {st_count}, XCTest: {xc_count})",
            flush=True,
        )

    print(
        f"==> sharded-test-without-building: {int(total_wall)}s "
        f"(total Swift Testing: {total_st}, XCTest: {total_xc})",
        flush=True,
    )

    if failed_shards:
        shard_log_dir.mkdir(parents=True, exist_ok=True)
        for idx, name, reason, output in failed_shards:
            log_path = shard_log_dir / f"TestResults-shard-{idx}.log"
            log_path.write_text(output, encoding="utf-8")
            print(f"\n--- FAILED SHARD {idx} ({name}: {reason}) — full log: {log_path} ---", file=sys.stderr)
            issue_lines = [
                line for line in output.splitlines()
                if any(tok in line for tok in ("✘ ", "failed after", "recorded an issue", "Failing tests:", "error:"))
            ]
            if issue_lines:
                print("\n".join(issue_lines[:40]), file=sys.stderr)
            else:
                print(output[-4000:], file=sys.stderr)

    return 1 if failed_shards else 0


if __name__ == "__main__":
    raise SystemExit(main())
