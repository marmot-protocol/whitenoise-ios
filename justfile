# justfile — whitenoise-ios

# Default recipe: show all available commands.
default:
    @just --list

# Pin develop to the latest verified MarmotKit Release Candidate.
sync-rc *args:
    @./scripts/sync-rc.sh {{args}}

# Swap the pinned RC for the Stable MarmotKit release MDK promoted from it.
promote-stable *args:
    @./scripts/promote-stable.sh {{args}}

# Create an immutable annotated release tag on origin/master (prints push command).
tag-release *args:
    @./scripts/tag-release.sh {{args}}

# Install a published formal release or immutable master snapshot.
sync-bindings release:
    @./scripts/sync-bindings.sh {{release}}

# Check MarmotKit provenance and branch release-channel policy.
check-marmotkit:
    @python3 scripts/check-marmotkit-bindings.py
    @./scripts/ci/check-marmotkit-channel.sh

# Fast static checks (mirrors CI's lightweight develop PR lane).
# Runs the four independent checks concurrently and prints each buffered log in order.
checks:
    #!/usr/bin/env bash
    set -euo pipefail
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' EXIT
    names=(lint marmotkit-bindings marmotkit-channel script-tests)
    ./scripts/lint.sh >"$tmpdir/lint.log" 2>&1 & pids[0]=$!
    python3 scripts/check-marmotkit-bindings.py >"$tmpdir/marmotkit-bindings.log" 2>&1 & pids[1]=$!
    ./scripts/ci/check-marmotkit-channel.sh >"$tmpdir/marmotkit-channel.log" 2>&1 & pids[2]=$!
    python3 -m unittest discover -s scripts/tests >"$tmpdir/script-tests.log" 2>&1 & pids[3]=$!
    status=0
    for i in "${!names[@]}"; do
        if ! wait "${pids[$i]}"; then
            status=1
        fi
        cat "$tmpdir/${names[$i]}.log"
    done
    exit "$status"

# Lint Swift files and localization catalogs
lint:
    @./scripts/lint.sh

# Auto-corrects everything SwiftLint can auto-correct
autofix:
    @swiftlint lint --fix --config .swiftlint.yml || true
    @./scripts/lint.sh

# Run targeted test suite(s) or function(s) during local iteration.
# Prepends `whitenoise-iosTests/` automatically and fails loudly if 0 tests match.
# Example: just test-only AppContainerConfigTests AppLockTests
#          just test-only 'AppContainerConfigTests/someTestName()'
[positional-arguments]
test-only +TARGETS:
    #!/usr/bin/env bash
    set -euo pipefail
    args=()
    for target in "$@"; do
        if [[ "$target" == whitenoise-iosTests/* ]]; then
            args+=("-only-testing:$target")
        else
            args+=("-only-testing:whitenoise-iosTests/$target")
        fi
    done
    ./scripts/test.sh "${args[@]}"

# Re-run targeted test suite(s) without rebuilding (reuses the latest Staging .xctestrun).
[positional-arguments]
test-rerun +TARGETS:
    @WN_TEST_SKIP_BUILD=1 just test-only "$@"

# Run the full unit test suite (Staging scheme).
test:
    @./scripts/test.sh

# Run the full unit test suite sharded across multiple local simulators.
# Override shard count with WN_TEST_SHARDS=N (default 4) or --shards N.
test-parallel *args:
    @python3 scripts/test-sharded.py {{args}}

# Remove local build output: build/ and this project's DerivedData
clean:
    @rm -rf build
    @rm -rf ~/Library/Developer/Xcode/DerivedData/whitenoise-ios-*
    @echo "✓ cleaned build/ and whitenoise-ios DerivedData"

# Full local verification gate (mirrors CI's Full CI lane, cheapest-first).
precommit: checks test
    @echo "✓ precommit passed — ready for PR / merge."

# Faster local verification gate using multi-simulator sharding.
precommit-fast *args: checks (test-parallel args)
    @echo "✓ precommit-fast passed — ready for PR / merge."
