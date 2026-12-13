#!/bin/bash
# Exercise the actual shell pipelines without Xcode or a simulator.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/bin" "$root/container/tmp" "$root/scripts/ci" "$root/whitenoise-iosTests"
cp scripts/test.sh "$root/scripts/"
cp scripts/ci/test-timing.sh "$root/scripts/ci/"
cat > "$root/whitenoise-iosTests/Example.swift" <<'STUB'
@Suite struct SampleTests {
    @Test(arguments: [1]) func example(value: Int) {}
    @MainActor @Test func later() {}
}
STUB
for tool in bash dirname mkdir mktemp perl rm grep cat sysctl memory_pressure df tail head ps jq find tee; do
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
  list)
    echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"name":"iPhone Air","isAvailable":true,"udid":"stub"}],
      "com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"name":"iPhone Air","isAvailable":true,"udid":"wrong"}]}}' ;;
  get_app_container) [ "$3" = stub ] || exit 1; echo "$ROOT/container" ;;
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
  if [ "$MODE" = local ]; then
    [[ "$*" == *-resultBundlePath* ]] || exit 2
  else
    [[ "$*" != *-resultBundlePath* ]] || exit 2
  fi
  echo 'Build Timing Summary'
  echo 'SwiftDriver Compilation Requirements (6 tasks) | 0.035 seconds'
  exit 0
fi
case "$MODE" in
  zero) echo 'Executed 0 tests'; exit 0 ;;
  stderr) echo 'Executed 1 test' >&2; exit 0 ;;
esac
echo 'unformatted diagnostic' >&2
echo 'Testing started'
echo '2026-11-21 05:27:25.350730+0000 whitenoise-ios[123:456] [General] host output'
echo '◇ Test example(value:) started.'
echo '◇ Test case passing 1 argument value → "PRIVATE_ARGUMENT to example(value:) started.'
echo 'Test PRIVATE_SAMPLE started'
echo '◇ Test secretValue() started.'
echo 'end" to example(value:) started.'
echo '◇ Test case passing 1 argument value → "inner" to example(value:) started.'
echo '◇ Test secretValue() started.'
echo '◇ Suite PRIVATE_SAMPLE started.'
echo '◇ Test example(PRIVATE_ARGUMENT:) started.'
echo 'end" to example(value:) started.'
echo '✔ Test example(value:) with 2 test cases passed after 1.234 seconds.'
echo '◇ Test case passing 1 argument value → "interrupted'
echo '✔ Test secretValue() passed after 0.123 seconds.'
echo '◇ Suite SampleTests started.'
echo '◇ Test later() started.'
echo '✔ Test later() passed after 0.456 seconds.'
echo '━ Test run with 1 test in 1 suite passed after 1.235 seconds.'
now=$(perl -MTime::HiRes=time -e 'print int(time)+1')
cat > "$ROOT/container/tmp/gate-trace-1.jsonl" <<ROWS
{"test":"stale","requested":1,"acquired":2,"released":50}
{"test":"example","requested":$now,"acquired":$((now+2)),"released":$((now+5)),"bootstrap":[{"name":"runtime.init","durationMs":72,"outcome":"cancelled"}]}
ROWS
if [ "$MODE" = local ]; then exit 0; fi
exit 66
STUB
chmod +x "$root/bin/xcbeautify" "$root/bin/xcrun" "$root/bin/xcodebuild"
mock_run() {
  local result=0 destination='platform=iOS Simulator,id=stub' timing="$root/$1"
  if [ "$1" = local ]; then destination='platform=iOS Simulator,name=iPhone Air,OS=27.2'; fi
  if [ "$4" = off ]; then timing=""; fi
  env -i ROOT="$root" MODE="$1" PATH="$root/bin" CI="$2" GITHUB_ACTIONS="$2" \
    WN_TEST_DESTINATION="$destination" WN_TEST_RESULT_BUNDLE="$root/result" \
    WN_TEST_TIMING_DIR="$timing" /bin/bash "$root/scripts/test.sh" -only-testing:Example > "$root/log" 2>&1 || result=$?
  if [ "$result" != "$3" ]; then cat "$root/log"; echo "unexpected status $result for $1"; exit 1; fi
}
mock_run ci true 66 on
grep -q 'unformatted diagnostic' "$root/log"
report=("$root"/ci/wn-timing.*/report)
grep -q 'SwiftDriver Compilation Requirements' "$report/build-for-testing.log"
grep -q 'Testing started' "$report/test-without-building.log"
grep -q 'first test host output' "$report/test-without-building.log"
grep -Fq 'example(...) with 2 test cases passed after 1.234' "$report/test-without-building.log"
grep -Fq 'Suite SampleTests started' "$report/test-without-building.log"
grep -Fq 'Test later() started' "$report/test-without-building.log"
grep -Fq 'Test later() passed after 0.456' "$report/test-without-building.log"
grep -q 'Test run with 1 test in 1 suite passed' "$report/test-without-building.log"
if grep -Er 'PRIVATE_SAMPLE|secretValue|PRIVATE_ARGUMENT' "$report"; then exit 1; fi
source scripts/ci/test-timing.sh
PATH="$root/bin" ROOT="$root" collect_ci_gate_traces "$root/ci"
check_report() {
  grep -Eq '^ +3\.000 +2\.000 +example$' "$1/gate-summary.txt"
  jq -se 'length == 1 and .[0].test == "example" and
    .[0].bootstrap == [{"name":"runtime.init","durationMs":72,"outcome":"cancelled"}]' "$1/gate-trace-1.jsonl" >/dev/null
}
check_report "$report"
mock_run local '' 0 on
check_report "$root"/local/wn-timing.*/report
if PATH="$root/bin" timing_simulator_id 'platform=iOS Simulator,name=iPhone Air' >/dev/null; then exit 1; fi
for timing in on off; do
  mock_run zero true 1 "$timing"
  grep -q 'matched 0 tests' "$root/log"
  mock_run stderr true 0 "$timing"
done
mock_run early '' 65 on
if kill -0 "$(cat "$root/boot.pid")" 2>/dev/null; then echo 'boot helper survived failed build'; exit 1; fi
echo "CI timing checks passed"
