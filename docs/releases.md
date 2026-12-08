# Release checklist

Each shipped app version/build maps to an immutable annotated Git tag on its exact `master`
commit. Production builds are archived once on `master` for Production TestFlight soak, then
promoted without rebuilding when the annotated `v*` tag is pushed. See
[docs/release-flow.md](release-flow.md) for the full channel, environment, and workflow design.

## 1. Prepare the release branch

1. Choose a soaked `develop` commit or `staging/YYYY.MM.DD` bookmark tag and branch
   `release/YYYY.MM.DD` from it (or branch from the `v*` tag on `master` for a production hotfix).
   Never commit version bumps, build-number bumps, or release changelogs on `develop`.
2. Swap the staging RC pin for the Stable MarmotKit release MDK promoted from it using
   `just promote-stable` (`./scripts/promote-stable.sh`), and commit its generated Swift source,
   package binary pin/checksum, and provenance together. (`promote-stable` refuses any Stable
   release not promoted from the tested RC; skip it on a hotfix branched from `master`.)
   If the release advances the account storage schema (see the release's MDK integration guide),
   run "In-place MarmotKit upgrade" in `docs/manual-tests.md` on a device before shipping.
3. Bump `MARKETING_VERSION` (CalVer `YYYY.MM.DD`) and increment `CURRENT_PROJECT_VERSION`
   consistently across `whitenoise-ios`, `NotificationServiceExtension` and `ShareExtension` (`Release-Production`
   and `Release-Staging`). Unit-test target versions are independent.
   Verify agreement with:
   ```sh
   python3 scripts/ci/read-app-version.py
   ```
4. Add a `## YYYY.MM.DD` section to `CHANGELOG.md` (used for both App Store "What's New" and the
   GitHub Release notes).
5. Run `just precommit` and `git diff --check`, then open a PR from `release/YYYY.MM.DD` into
   `master`.

## 2. Merge to `master` and soak in Production TestFlight

1. Merge the release PR into `master` using a **regular merge commit** (not squash or rebase).
2. Merging to `master` triggers `.github/workflows/ios-production-release.yml`. Approve the
   `apple-production-signing` environment gate so CI builds `Whitenoise (Production)` once and
   uploads it to Production TestFlight.
3. Run a 2–4 day internal soak on that exact TestFlight build (including relevant checks from
   `docs/manual-tests.md`).
4. If QA finds a bug, land a fix PR on `master` with `CURRENT_PROJECT_VERSION + 1` (keeping the
   same `MARKETING_VERSION` unless the date changes) and repeat soak on the new TestFlight build.

## 3. Tag and promote to App Store Connect (no rebuild)

1. Once internal soak passes, check out `origin/master` with a clean working tree and run:
   ```sh
   just tag-release
   ```
   This verifies `HEAD == origin/master`, verifies Stable MarmotKit, validates that the app and
   NSE targets agree on `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`, creates an immutable
   annotated tag (`v<MARKETING_VERSION>`, or `v<MARKETING_VERSION>-build.<CURRENT_PROJECT_VERSION>`
   for a same-day rebuild before App Store release if `v<MARKETING_VERSION>` already exists), and
   prints the exact push command.
2. Never move, delete, or overwrite a published release tag. Avoid `git push --tags`. Push only
   the created tag:
   ```sh
   git push origin <tag>
   ```
3. Pushing the `v*` tag triggers `.github/workflows/ios-appstore-publish.yml`. After approving the
   `apple-production-signing` gate, it locates that exact already-uploaded TestFlight build via
   the App Store Connect API (no rebuild), attaches it + `CHANGELOG.md` notes to the App Store
   version, and creates the GitHub Release. Final submission for App Store Review remains a manual
   click in App Store Connect.
4. Merge `master` back into `develop` with a regular merge commit (keeping `develop`'s RC pin).
