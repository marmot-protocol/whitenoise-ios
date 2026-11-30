#!/usr/bin/env bash
# Create an immutable annotated release tag on origin/master for the current
# committed MARKETING_VERSION and CURRENT_PROJECT_VERSION.
#
# Never pushes automatically; prints the exact `git push` command to trigger
# `.github/workflows/ios-appstore-publish.yml` once internal TestFlight soak
# passes.
#
# Usage: scripts/tag-release.sh [--no-fetch]

set -euo pipefail

cd "$(dirname "$0")/.."

NO_FETCH=0
for arg in "$@"; do
    case "$arg" in
        --no-fetch) NO_FETCH=1 ;;
        -h|--help)
            echo "Usage: $0 [--no-fetch]"
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

if [[ -n "$(git status --porcelain)" ]]; then
    echo "error: working tree is not clean. Commit or stash changes before tagging." >&2
    exit 1
fi

if [[ "$NO_FETCH" -eq 0 ]]; then
    git fetch --tags origin master
fi

HEAD_SHA="$(git rev-parse HEAD)"
ORIGIN_MASTER_SHA="$(git rev-parse origin/master)"

if [[ "$HEAD_SHA" != "$ORIGIN_MASTER_SHA" ]]; then
    echo "error: HEAD ($HEAD_SHA) is not at origin/master ($ORIGIN_MASTER_SHA)." >&2
    echo "       Check out origin/master before creating a release tag." >&2
    exit 1
fi

python3 scripts/check-marmotkit-bindings.py
scripts/ci/check-marmotkit-channel.sh master

eval "$(python3 scripts/ci/read-app-version.py --format shell)"
MARMOTKIT_TAG="$(sed -nE 's/^mdk-tag: (.*)$/\1/p' Packages/MarmotKit/MARMOT_VERSION)"

BASE_TAG="v${MARKETING_VERSION}"
if git rev-parse -q --verify "refs/tags/${BASE_TAG}" >/dev/null; then
    TAG="v${MARKETING_VERSION}-build.${CURRENT_PROJECT_VERSION}"
else
    TAG="${BASE_TAG}"
fi

if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    echo "error: tag ${TAG} already exists. Bump CURRENT_PROJECT_VERSION on master for a rebuild." >&2
    exit 1
fi

MESSAGE=$(cat <<EOF
White Noise iOS ${MARKETING_VERSION} (build ${CURRENT_PROJECT_VERSION})

App version: ${MARKETING_VERSION}
Build number: ${CURRENT_PROJECT_VERSION}
MarmotKit: ${MARMOTKIT_TAG}
Commit: ${HEAD_SHA}
EOF
)

git tag -a "${TAG}" -m "${MESSAGE}" "${HEAD_SHA}"

echo "✓ Created annotated tag ${TAG} at ${HEAD_SHA}"
echo "  App version: ${MARKETING_VERSION} (build ${CURRENT_PROJECT_VERSION})"
echo "  MarmotKit:   ${MARMOTKIT_TAG}"
echo ""
echo "Once internal TestFlight soak passes, push the tag to promote this build:"
echo "  git push origin ${TAG}"
