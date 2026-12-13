#!/bin/bash
# Exercise the actual shell pipelines without Xcode or a simulator.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/bin" "$root/container/tmp"
for tool in bash dirname mkdir mktemp perl rm grep cat sysctl memory_pressure df tail head ps; do
  ln -s "$(command -v "$tool")" "$root/bin/$tool"
done
cat > "$root/bin/xcbeautify" <<'STUB'
#!/bin/bash
cat >/dev/null
STUB
cat > "$root/bin/xcrun" <<'STUB'
#!/bin/bash
case "$2" in
  bootstatus)
    if [ "$MODE" = early ]; then
      echo $$ > "$ROOT/boot.pid"
      exec /bin/sleep 15
    fi ;;
  get_app_container) echo "$ROOT/container" ;;
  *) exit 2 ;;
esac
STUB
cat > "$root/bin/xcodebuild" <<'STUB'
#!/bin/bash
if [ "$1" = build-for-testing ]; then
  if [ "$MODE" = early ]; then
    for i in {1..100}; do [ -s "$ROOT/boot.pid" ] && exit 65; /bin/sleep 0.02; done
    exit 1
  fi
  [[ "$*" != *-resultBundlePath* ]] || exit 2
  echo 'Build Timing Summary'
  echo 'SwiftDriver Compilation Requirements (6 tasks) | 0.035 seconds'
  exit 0
fi
echo 'unformatted diagnostic' >&2
echo 'Testing started'
echo '2026-11-21 05:27:25.350730+0000 whitenoise-ios[123:456] [General] host output'
echo '◇ Test example(value:) started.'
echo '◇ Test case passing 1 argument value → "PRIVATE_ARGUMENT to example(value:) started.'
echo 'Test PRIVATE_SAMPLE started'
echo '◇ Test secretValue() started.'
echo 'end" to example(value:) started.'
echo '✔ Test example(value:) with 2 test cases passed after 1.234 seconds.'
echo '◇ Test case passing 1 argument value → "interrupted'
echo '✔ Test secretValue() passed after 0.123 seconds.'
echo '━ Test run with 1 test in 1 suite passed after 1.235 seconds.'
now=$(perl -MTime::HiRes=time -e 'print time')
echo "{\"test\":\"example\",\"requested\":$now,\"acquired\":$now,\"released\":$now}" > "$ROOT/container/tmp/gate-trace-1.jsonl"
exit 66
STUB
chmod +x "$root/bin/xcbeautify" "$root/bin/xcrun" "$root/bin/xcodebuild"
mock_run() {
  local result=0
  env -i ROOT="$root" MODE="$1" PATH="$root/bin" CI="$2" GITHUB_ACTIONS="$2" \
    WN_TEST_DESTINATION='platform=iOS Simulator,id=stub' WN_TEST_RESULT_BUNDLE="$root/result" \
    WN_TEST_TIMING_DIR="$root/$1" /bin/bash scripts/test.sh > "$root/log" 2>&1 || result=$?
  if [ "$result" != "$3" ]; then cat "$root/log"; echo "unexpected status $result for $1"; exit 1; fi
}
mock_run ci true 66
grep -q 'unformatted diagnostic' "$root/log"
report=("$root"/ci/wn-timing.*/report)
grep -q 'SwiftDriver Compilation Requirements' "$report/build-for-testing.log"
grep -q 'Testing started' "$report/test-without-building.log"
grep -q 'first test host output' "$report/test-without-building.log"
grep -q 'example(value:) with 2 test cases passed after 1.234' "$report/test-without-building.log"
grep -q 'Test run with 1 test in 1 suite passed' "$report/test-without-building.log"
if grep -Er 'PRIVATE_SAMPLE|secretValue|PRIVATE_ARGUMENT' "$report"; then exit 1; fi
source scripts/ci/test-timing.sh
PATH="$root/bin" ROOT="$root" collect_ci_gate_traces "$root/ci"
grep -q 'example' "$report/gate-summary.txt"
mock_run early '' 65
if kill -0 "$(cat "$root/boot.pid")" 2>/dev/null; then echo 'boot helper survived failed build'; exit 1; fi
echo "CI timing checks passed"
