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

# Opt-in cache locations. Unset locally so developers keep sharing Xcode's
# DerivedData with the IDE; CI points them at gitignored build/ subdirectories
# it can restore between runs.
if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
  xcodebuild_args+=(-derivedDataPath "$WN_TEST_DERIVED_DATA")
fi
if [ -n "${WN_TEST_SOURCE_PACKAGES:-}" ]; then
  xcodebuild_args+=(-clonedSourcePackagesDirPath "$WN_TEST_SOURCE_PACKAGES")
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

# Nothing indexes a CI checkout, so skip index-while-building there. Local runs
# keep writing the index store the IDE reads.
if [ -n "${CI:-}" ]; then
  build_settings+=(COMPILER_INDEX_STORE_ENABLE=NO)
fi

# Content-addressed compiler caching. Cache keys hash compiler inputs, not file
# mtimes, so a fresh clone still replays cached objects; prefix mapping keeps
# keys independent of the checkout path.
if [ -n "${WN_TEST_COMPILATION_CACHE:-}" ]; then
  build_settings+=(
    COMPILATION_CACHE_ENABLE_CACHING=YES
    COMPILATION_CACHE_CAS_PATH="$WN_TEST_COMPILATION_CACHE"
    COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES
    COMPILATION_CACHE_LIMIT_SIZE="${WN_TEST_COMPILATION_CACHE_LIMIT:-2000000000}"
    SWIFT_ENABLE_COMPILE_CACHE=YES
    CLANG_ENABLE_COMPILE_CACHE=YES
    SWIFT_ENABLE_EXPLICIT_MODULES=YES
    CLANG_ENABLE_EXPLICIT_MODULES=YES
    SWIFT_ENABLE_PREFIX_MAPPING=YES
  )
fi

run() {
  if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
    run_timed "$@"
  elif command -v xcbeautify >/dev/null 2>&1; then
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
  if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
    timing_event "$label start"
  fi
  "$@" || status=$?
  echo "==> ${label}: $((SECONDS - start))s"
  if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
    timing_event "$label end (status $status)"
  fi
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

# WN_TEST_TIMING_DIR=build/timing ./scripts/test.sh creates a fresh directory per run.
# Use id= or an unambiguous name=,OS= destination to collect runtime traces.
if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
  source scripts/ci/test-timing.sh
  start_timing
fi

# Best effort, like the background boot: the test run still boots the simulator
# itself if this fails, but say why it failed.
boot_simulator() {
  local output status=0
  if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
    timing_event "bootstatus start"
    if [ -z "${CI:-}" ]; then
      # In the local background subshell, forward cleanup to the actual boot command.
      xcrun simctl bootstatus "$udid" -b > "$report_dir/bootstatus.log" 2>&1 &
      local child=$!
      trap 'kill "$child" 2>/dev/null || true; wait "$child" || true; exit 143' TERM
      wait "$child" || status=$?
      trap - TERM
    else
      xcrun simctl bootstatus "$udid" -b > "$report_dir/bootstatus.log" 2>&1 || status=$?
    fi
    timing_event "bootstatus end (status $status)"
    if [ "$status" -ne 0 ]; then
      echo "warning: simctl bootstatus failed, see bootstatus.log" >&2
    fi
    return 0
  fi
  if ! output=$(xcrun simctl bootstatus "$udid" -b 2>&1); then
    echo "warning: simctl bootstatus failed: $output" >&2
  fi
}

if [ -n "$udid" ] && [ -z "${CI:-}" ]; then
  if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
    boot_simulator &
  else
    xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1 &
  fi
  boot_pid=$!
fi

if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
  rm -f "$WN_TEST_DERIVED_DATA"/Build/Products/*.xctestrun
fi

phase "build-for-testing" run build-for-testing "${xcodebuild_args[@]}" "${build_settings[@]}"

if [ -n "$boot_pid" ]; then
  wait "$boot_pid" || true
  boot_pid=""
elif [ -n "$udid" ]; then
  phase "simulator-boot" boot_simulator
fi

# When derived data is isolated, run the freshly generated .xctestrun directly
# so `test-without-building` skips reopening the project and re-resolving the
# SwiftPM package graph while the newly booted simulator is still settling.
xctestrun_args=()
if [ -n "${WN_TEST_DERIVED_DATA:-}" ]; then
  shopt -s nullglob
  xctestruns=("$WN_TEST_DERIVED_DATA"/Build/Products/*.xctestrun)
  shopt -u nullglob
  if [ "${#xctestruns[@]}" -eq 1 ]; then
    xctestrun_args=(-xctestrun "${xctestruns[0]}" -destination "$DESTINATION")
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

if [ -n "${WN_TEST_TIMING_DIR:-}" ]; then
  perl -MTime::HiRes=time -e 'printf "%.6f %s\n", time, $ARGV[0]' "$DESTINATION" > "$timing_dir/gate-start"
  if [ "${#xctestrun_args[@]}" -gt 0 ]; then
    timing_event "using .xctestrun"
  else
    timing_event "using project and scheme"
  fi
  test_logs=("$timing_dir/test-without-building.raw.log" "$timing_dir/test-without-building.stderr.raw.log")
  phase "test-without-building" run "${test_cmd[@]}"
elif [ "$has_only_testing" = true ]; then
  test_log="$(mktemp)"
  test_logs=("$test_log")
  trap 'rm -f "$test_log"' EXIT
  phase "test-without-building" run_logged "$test_log" "${test_cmd[@]}"
else
  phase "test-without-building" run "${test_cmd[@]}"
fi

if [ "$has_only_testing" = true ]; then
  if ! grep -Eq 'Executed [1-9][0-9]* tests?|Test run with [1-9][0-9]* tests?' "${test_logs[@]}"; then
    echo "error: filter matched 0 tests — check suite/function names (Swift Testing functions need trailing '()')." >&2
    exit 1
  fi
fi
