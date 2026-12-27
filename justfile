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
    python3 scripts/run-script-tests.py >"$tmpdir/script-tests.log" 2>&1 & pids[3]=$!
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

# Fast iteration lint: lint only Swift files changed vs BASE (or all files if .swiftlint.yml changed)
lint-changed BASE="origin/develop":
    #!/usr/bin/env bash
    set -euo pipefail
    base_ref="{{BASE}}"
    if ! git rev-parse --verify --quiet "$base_ref" >/dev/null; then
        base_ref="HEAD"
    fi
    if git diff --name-only "$base_ref" -- .swiftlint.yml | grep -q . \
        || git diff --name-only -- .swiftlint.yml | grep -q .; then
        exec ./scripts/lint.sh
    fi
    files=()
    while IFS= read -r f; do
        [[ -n "$f" && -f "$f" ]] && files+=("$f")
    done < <(
        {
            git -c core.quotePath=false diff --name-only --diff-filter=ACMRT "$base_ref"
            git -c core.quotePath=false ls-files --others --exclude-standard
        } | grep '\.swift$' | sort -u
    )
    if [[ ${#files[@]} -eq 0 ]]; then
        echo "==> localization catalogs"
        python3 scripts/check-localization-catalog.py
        echo "No changed Swift files to lint."
        exit 0
    fi
    exec ./scripts/lint.sh "${files[@]}"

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
