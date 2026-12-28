#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

DESTINATION="${WN_TEST_DESTINATION:-$(scripts/pick-simulator.sh)}"
RESULT_BUNDLE="${WN_TEST_RESULT_BUNDLE:-build/TestResults.xcresult}"

rm -rf "$RESULT_BUNDLE"

xcodebuild_args=(
  -project whitenoise-ios.xcodeproj
  -scheme "Whitenoise (Staging)"
  -destination "$DESTINATION"
  -skipPackagePluginValidation
  -skipMacroValidation
)

# Opt-in cache locations. CI points DerivedData and SourcePackages at gitignored
# build/ subdirectories it can restore between runs. Local runs default to a
# shared SwiftPM package cache and content-addressed compilation cache under
# ~/Library/Caches/whitenoise-ios so fresh git worktrees skip re-downloading
# MarmotKitFFI / Stripe and replay cached compile outputs (set
# WN_TEST_LOCAL_CACHE=0 to disable).
if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
  xcodebuild_args+=(-derivedDataPath "$WN_TEST_DERIVED_DATA")
fi
if [ -n "${WN_TEST_SOURCE_PACKAGES:-}" ]; then
  xcodebuild_args+=(-clonedSourcePackagesDirPath "$WN_TEST_SOURCE_PACKAGES")
fi
if [ -z "${CI:-}" ] && [ "${WN_TEST_LOCAL_CACHE:-1}" != "0" ]; then
  local_cache_root="${XDG_CACHE_HOME:-$HOME/Library/Caches}/whitenoise-ios"
  package_cache="${WN_TEST_PACKAGE_CACHE:-$local_cache_root/SwiftPMCache}"
  mkdir -p "$package_cache"
  xcodebuild_args+=(-packageCachePath "$package_cache")
  if [ -z "${WN_TEST_COMPILATION_CACHE:-}" ]; then
    WN_TEST_COMPILATION_CACHE="$local_cache_root/CompilationCache"
  fi
fi

build_settings=(
  ONLY_ACTIVE_ARCH=YES
  CODE_SIGN_STYLE=Manual
  DEVELOPMENT_TEAM=""
  PROVISIONING_PROFILE_SPECIFIER=""
  CODE_SIGN_IDENTITY="-"
  CODE_SIGNING_ALLOWED=YES
)
# Sign ad-hoc with no team rather than skipping signing. The App Group
# entitlement is embedded only when signing runs; without it,
# containerURL(forSecurityApplicationGroupIdentifier:) returns nil and the test
# host fatal-errors initializing Marmot storage at launch. The simulator reads
# the app group from the simulated entitlements, which carry no team prefix, so
# manual ad-hoc signing works on a CI runner with no signing identity.

# CLI test runs do not feed Xcode's IDE index, so skip index-while-building by
# default (set WN_TEST_INDEX_STORE=1 to keep writing the index store locally).
if [ -n "${CI:-}" ] || [ "${WN_TEST_INDEX_STORE:-0}" != "1" ]; then
  build_settings+=(COMPILER_INDEX_STORE_ENABLE=NO)
fi

# Content-addressed compiler caching. Cache keys hash compiler inputs, not file
# mtimes, so a fresh clone or worktree still replays cached objects; SDK and
# project prefix mapping keep keys independent of both the checkout path and
# DerivedData location. Keep CI's cache limit at 2 GB (uploaded to GitHub
# Actions cache) and default local runs to 8 GB so full Debug + test builds do
# not evict their own objects before the next worktree reads them.
if [ -n "${WN_TEST_COMPILATION_CACHE:-}" ]; then
  mkdir -p "$WN_TEST_COMPILATION_CACHE"
  default_cas_limit=8000000000
  if [ -n "${CI:-}" ]; then
    default_cas_limit=2000000000
  fi
  build_settings+=(
    COMPILATION_CACHE_ENABLE_CACHING=YES
    COMPILATION_CACHE_CAS_PATH="$WN_TEST_COMPILATION_CACHE"
    COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES
    COMPILATION_CACHE_LIMIT_SIZE="${WN_TEST_COMPILATION_CACHE_LIMIT:-$default_cas_limit}"
    SWIFT_ENABLE_COMPILE_CACHE=YES
    CLANG_ENABLE_COMPILE_CACHE=YES
    SWIFT_ENABLE_EXPLICIT_MODULES=YES
    CLANG_ENABLE_EXPLICIT_MODULES=YES
    SWIFT_ENABLE_PREFIX_MAPPING=YES
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
    CLANG_ENABLE_PREFIX_MAPPING=YES
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
  )
fi

run() {
  if command -v xcbeautify >/dev/null 2>&1; then
    xcodebuild "$@" | xcbeautify
  else
    xcodebuild "$@"
  fi
}

run_logged() {
  local log_file="$1"
  shift
  if command -v xcbeautify >/dev/null 2>&1; then
    xcodebuild "$@" 2>&1 | tee "$log_file" | xcbeautify
  else
    xcodebuild "$@" 2>&1 | tee "$log_file"
  fi
}

phase() {
  local label="$1"
  shift
  local start=$SECONDS
  local status=0
  "$@" || status=$?
  echo "==> ${label}: $((SECONDS - start))s"
  return "$status"
}

# Booting the simulator is dead time on the critical path, so local runs overlap
# it with the build instead of letting `xcodebuild test` serialize the two. CI
# boots it once the build is done instead. On the 3-core, 7 GB runner a first
# boot running alongside the build stalls it: package resolution alone takes
# minutes instead of seconds. The tests then start while the simulator is still
# settling, so CI's test phase runs longer than the tests need; the shorter
# build outweighs that. Measurements are in #1378; measure on the runner before
# changing the order there.
boot_pid=""
case "$DESTINATION" in
  *id=*)
    udid="${DESTINATION##*id=}"
    udid="${udid%%,*}"
    ;;
  *) udid="" ;;
esac

# Locate the Staging simulator .xctestrun directory for this checkout so
# `test-without-building` skips reopening the Xcode project and re-resolving
# the SwiftPM package graph.
find_products_dir() {
  if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
    printf '%s\n' "$WN_TEST_DERIVED_DATA/Build/Products"
    return 0
  fi
  python3 - "$PWD/whitenoise-ios.xcodeproj" <<'PY'
import glob, os, plistlib, sys
target = os.path.realpath(sys.argv[1])
best = None
for info in glob.glob(os.path.expanduser("~/Library/Developer/Xcode/DerivedData/whitenoise-ios-*/info.plist")):
    try:
        ws = plistlib.load(open(info, "rb")).get("WorkspacePath", "")
    except Exception:
        continue
    if os.path.realpath(ws) == target:
        products = os.path.join(os.path.dirname(info), "Build", "Products")
        if os.path.isdir(products):
            mtime = os.path.getmtime(products)
            if best is None or mtime > best[0]:
                best = (mtime, products)
if best:
    print(best[1])
PY
}

find_staging_xctestrun() {
  local products_dir="$1"
  if [ -z "$products_dir" ] || [ ! -d "$products_dir" ]; then
    return 0
  fi
  python3 - "$products_dir" <<'PY'
import glob, os, sys
pattern = os.path.join(sys.argv[1], "Whitenoise (Staging)_iphonesimulator*.xctestrun")
matches = sorted(glob.glob(pattern), key=os.path.getmtime, reverse=True)
if matches:
    print(matches[0])
PY
}

# Local runtime-test tuning (CI sets its own env in ios-ci.yml):
# - Disable noisy OS activity/CFPrefs logging (~53K lines / 18+ MB per full run)
#   unless explicitly overridden.
# - Without the simulator syscall interposer, cap local runtime gate concurrency
#   at 2 permits (WN_TEST_GATE_CORES=8) because higher concurrency thrashes
#   SQLCipher's mlock/munlock VM lock on macOS. When the interposer is active
#   and attached, raise the default to 8 permits (WN_TEST_GATE_CORES=32).
user_gate_cores="${TEST_RUNNER_WN_TEST_GATE_CORES:-}"
fast_syscalls="${WN_TEST_FAST_SYSCALLS:-$([ -z "${CI:-}" ] && echo 1 || echo 0)}"
if [ -z "${CI:-}" ]; then
  export TEST_RUNNER_OS_ACTIVITY_MODE="${TEST_RUNNER_OS_ACTIVITY_MODE:-disable}"
  export TEST_RUNNER_WN_TEST_GATE_CORES="${user_gate_cores:-8}"
fi

# When skipping the build, verify a Staging .xctestrun exists BEFORE booting the
# simulator so a missing build fails immediately instead of waiting on a boot.
pre_products_dir="$(find_products_dir || true)"
resolved_xctestrun=""
if [ "${WN_TEST_SKIP_BUILD:-0}" = "1" ]; then
  resolved_xctestrun="$(find_staging_xctestrun "$pre_products_dir" || true)"
  if [ -z "$resolved_xctestrun" ]; then
    echo "error: WN_TEST_SKIP_BUILD=1 requested but no Staging .xctestrun found — run a build first." >&2
    exit 1
  fi
fi

if [ -n "$udid" ] && [ -z "${CI:-}" ]; then
  xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1 &
  boot_pid=$!
fi

# Best effort, like the background boot: the test run still boots the simulator
# itself if this fails, but say why it failed.
boot_simulator() {
  local output
  if ! output=$(xcrun simctl bootstatus "$udid" -b 2>&1); then
    echo "warning: simctl bootstatus failed: $output" >&2
  fi
}

if [ "${WN_TEST_SKIP_BUILD:-0}" != "1" ]; then
  # Clear prior Staging .xctestrun files before building so a stale artifact
  # (e.g. from an older SDK or if Xcode writes to a custom DerivedData path)
  # can never be selected instead of the freshly built binary.
  if [ -n "$pre_products_dir" ] && [ -d "$pre_products_dir" ]; then
    rm -f "$pre_products_dir"/Whitenoise\ \(Staging\)_iphonesimulator*.xctestrun
  fi
  if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
    rm -f "$WN_TEST_DERIVED_DATA"/Build/Products/*.xctestrun
  fi
  phase "build-for-testing" run build-for-testing "${xcodebuild_args[@]}" "${build_settings[@]}"
fi

if [ -n "$boot_pid" ]; then
  wait "$boot_pid" || true
elif [ -n "$udid" ]; then
  phase "simulator-boot" boot_simulator
fi

cleanup_files=()
cleanup() {
  if [ "${#cleanup_files[@]}" -eq 0 ]; then
    return 0
  fi
  for f in "${cleanup_files[@]}"; do
    rm -f "$f"
  done
}
trap cleanup EXIT

xctestrun_args=()
if [ -z "$resolved_xctestrun" ]; then
  post_products_dir="$(find_products_dir || true)"
  resolved_xctestrun="$(find_staging_xctestrun "$post_products_dir" || true)"
fi
if [ -n "$resolved_xctestrun" ]; then
  if [ "$fast_syscalls" = "1" ]; then
    patched_xctestrun="$(dirname "$resolved_xctestrun")/.wn-fasttest-$$.xctestrun"
    cleanup_files+=("$patched_xctestrun")
    python3 scripts/patch-xctestrun-fasttest.py "$resolved_xctestrun" "$patched_xctestrun"
    xctestrun_args=(-xctestrun "$patched_xctestrun" -destination "$DESTINATION")
    if [ -z "$user_gate_cores" ]; then
      export TEST_RUNNER_WN_TEST_GATE_CORES="32"
    fi
  else
    xctestrun_args=(-xctestrun "$resolved_xctestrun" -destination "$DESTINATION")
  fi
fi

extra_test_args=("$@")
has_only_testing=false
for arg in "$@"; do
  if [[ "$arg" == -only-testing:* ]]; then
    has_only_testing=true
    break
  fi
done

test_cmd=(test-without-building)
if [ "${#xctestrun_args[@]}" -gt 0 ]; then
  test_cmd+=("${xctestrun_args[@]}")
else
  test_cmd+=("${xcodebuild_args[@]}")
fi
test_cmd+=(-resultBundlePath "$RESULT_BUNDLE")
if [ "${#extra_test_args[@]}" -gt 0 ]; then
  test_cmd+=("${extra_test_args[@]}")
fi

if [ "$has_only_testing" = true ]; then
  test_log="$(mktemp)"
  cleanup_files+=("$test_log")
  phase "test-without-building" run_logged "$test_log" "${test_cmd[@]}"
  if ! grep -Eq 'Executed [1-9][0-9]* tests?|Test run with [1-9][0-9]* tests?' "$test_log"; then
    echo "error: filter matched 0 tests — check suite/function names (Swift Testing functions need trailing '()')." >&2
    exit 1
  fi
else
  phase "test-without-building" run "${test_cmd[@]}"
fi
