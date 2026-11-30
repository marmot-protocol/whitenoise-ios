# Release flow and MarmotKit channels

White Noise iOS follows the unified cross-platform release architecture shared with
`whitenoise-mac` and `whitenoise-android`.

MDK publishes MarmotKit on two channels:

- **Release Candidates** (`marmotkit-vX.Y.Z-rc.N`), one a day at most, each written to
  `rc-meta:rc/latest.json` only after Canary, simulator-nightly, convergence-hardening and every
  artifact build pass. They are GitHub pre-releases and **upstream deletes them after 30 days**.
- **Stable** (`marmotkit-vX.Y.Z`), promoted by hand from one verified RC (MDK's
  `promote-release.yml`): built from a release commit whose parent is that RC's source commit and
  which changes only release metadata. Stable releases are permanent.

White Noise for iOS keeps a strict channel boundary between branches:

| Branch | Pins | Builds | Bundle ID |
| --- | --- | --- | --- |
| `develop` (default) | Latest RC (`just sync-rc`, daily) | `Whitenoise (Staging)` (`Release-Staging`) | `dev.ipf.whitenoise.ios.staging` |
| `master` (production) | Stable only (`just promote-stable`, CI-enforced) | `Whitenoise (Production)` (`Release-Production`) | `dev.ipf.whitenoise.ios` |

## Day to day: `develop`

- Feature branches start from `develop` and merge back into it.
- **Never commit version bumps, build-number bumps, or `CHANGELOG.md` release sections on
  `develop`.** Staging builds stamp `CURRENT_PROJECT_VERSION` at build time only.
- The **MarmotKit RC bump** workflow (`.github/workflows/marmotkit-rc-bump.yml`) runs
  `scripts/sync-rc.sh` daily. When `rc/latest.json` names a new RC it opens, or refreshes, one PR
  into `develop` (`automation/marmotkit-rc`), with the impact, the breaking UniFFI changes, the
  storage migrations and a link to MDK's integration notes. A rerun with no new RC changes nothing.
- A `patch` RC with no breaking UniFFI changes should merge as is once CI is green. A `minor` RC
  may not compile: check out `automation/marmotkit-rc`, read
  [rc/integration-notes.md](https://github.com/marmot-protocol/mdk/blob/rc-meta/rc/integration-notes.md),
  fix the call sites on that branch, then merge. Once the branch holds hand-made commits (without
  the `MarmotKit-RC-Bump: true` trailer), the workflow stops replacing it and comments on the PR
  when a newer RC is out.
- `just sync-rc` (or `./scripts/sync-rc.sh`) locally does the same thing by hand. It refuses to
  run on `master`, and refuses an RC older than the current pin.

## Nightly Staging builds (`develop`)

- `.github/workflows/ios-staging-nightly.yml` runs nightly on `develop` (and via
  `workflow_dispatch` on `develop`) using the `apple-staging-signing` environment.
- It stamps `CURRENT_PROJECT_VERSION` at build time (`YYYYMMDD.<run_number>`, never committed),
  leaves `MARKETING_VERSION` unchanged, archives & exports `Whitenoise (Staging)` (App + NSE)
  via Xcode Cloud Signing, and uploads to Staging TestFlight (`dev.ipf.whitenoise.ios.staging`).
- By default it pushes a lightweight `staging/YYYY.MM.DD` (or `staging/YYYY.MM.DD-<run>`)
  bookmark tag on that `develop` commit. Legacy `testflight/*` tags are retired.
- A staging tag can only be rebuilt while its RC exists (30 days).

## Shipping to production: `master`

App versions use CalVer (`YYYY.MM.DD`). Production releases are **build-once, soak,
promote-without-rebuild**:

1. Choose a soaked `develop` commit or `staging/YYYY.MM.DD` tag to ship, and note its RC (say
   `0.20.0-rc.4`).
2. Confirm MDK has promoted **that exact RC** to Stable. If MDK promoted a different RC, pin that
   RC on `develop`, cut and test a new staging build, and start again. Never downgrade a migrated
   staging database to an older RC.
3. Branch `release/YYYY.MM.DD` from that soaked commit/tag:
   - Run `just promote-stable` (`./scripts/promote-stable.sh`) to swap the RC pin for the Stable
     MarmotKit release promoted from it.
   - Bump `MARKETING_VERSION` (`YYYY.MM.DD`) and `CURRENT_PROJECT_VERSION` consistently across the
     app and Notification Service Extension targets (see [docs/releases.md](releases.md)).
   - Update `CHANGELOG.md` with a `## YYYY.MM.DD` section.
   - Run `just precommit` and open a PR into `master`.
4. CI (`MarmotKit release channel`, in both `Lint` and `Tests`) fails any push to `master` or PR
   into `master` that pins anything but Stable.
5. **Merge into `master` with a regular merge commit** (not squash or rebase) so `master` keeps a
   clean 1st-parent release history and back-merges to `develop` stay conflict-free.
6. Merging to `master` triggers `.github/workflows/ios-production-release.yml`:
   - First verifies `scripts/check-marmotkit-bindings.py` and `scripts/ci/check-marmotkit-channel.sh master`
     without touching credentials.
   - Then (after `apple-production-signing` reviewer approval) builds `Whitenoise (Production)`
     ONCE with the committed version/build and uploads to **Production TestFlight** for a 2–4 day
     internal soak (no App Store submission).
   - If QA finds a bug during soak, land a fix PR on `master` with `CURRENT_PROJECT_VERSION + 1`;
     merging it uploads the updated TestFlight build.
7. Once internal soak passes, check out `origin/master` and run `just tag-release`:
   - Verifies `HEAD == origin/master` and Stable MarmotKit, reads `MARKETING_VERSION` and
     `CURRENT_PROJECT_VERSION`, creates an immutable annotated `vYYYY.MM.DD` tag (or
     `vYYYY.MM.DD-build.<N>` for a same-day rebuild), and prints the `git push origin <tag>`
     command.
8. Push the tag (`git push origin <tag>`). This triggers `.github/workflows/ios-appstore-publish.yml`:
   - Verifies the tag is annotated, its commit is an ancestor of `origin/master`, MarmotKit is
     Stable, and the tag matches `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`.
   - **Does NOT rebuild:** uses `scripts/ci/asc-promote.py` to locate that exact already-uploaded
     TestFlight build in App Store Connect, attaches it + release notes from `CHANGELOG.md` to the
     App Store version, and creates the GitHub Release for the tag.
9. Merge `master` back into `develop` (regular merge commit), keeping `develop`'s RC pin (the next
   daily RC bump or `just sync-rc` moves `develop` onto the latest RC).

A production hotfix branches from the `v*` tag on `master`, keeps the Stable pin, increments
`CURRENT_PROJECT_VERSION` (and `MARKETING_VERSION` if needed), merges into `master` via a regular
merge commit, soaks in Production TestFlight, tags with `just tag-release`, and merges `master`
back into `develop`.

## Data isolation

Production and Staging use separate App Group containers (`group.dev.ipf.whitenoise.ios` vs.
`group.dev.ipf.whitenoise.ios.staging`), bundle identifiers, and URL schemes, so an RC's one-way
account database migration in Staging never touches Production data. Production only ever opens
a database with a Stable release.

## GitHub Environments, secrets, and rulesets

`lint.yml` and `tests.yml` stay completely credential-free. Release workflows run
`scripts/ci/archive-and-upload.sh`: they archive with ad-hoc signing (`CODE_SIGN_STYLE=Manual
CODE_SIGN_IDENTITY=-`) so app and NSE entitlements are embedded without minting ephemeral
Development certificates, verify analytics configuration (`scripts/check-analytics-release-config.py`),
export via Xcode Cloud Signing (`method=app-store-connect`, `destination=export`,
`signingStyle=automatic`, `manageAppVersionAndBuildNumber=false`, `-allowProvisioningUpdates`,
authenticated with an Admin/App Manager App Store Connect API key — no `.p12` certificates or
`.mobileprovision` files required), verify the exported app and NSE entitlements with `codesign`,
and upload the verified `.ipa` with `xcrun altool`.

> **Security note on `ASC_API_KEY_*` scope:** These three secrets are currently provisioned as
> `marmot-protocol` org secrets scoped to `whitenoise-ios` and `whitenoise-mac`. Because GitHub
> org secrets are readable by any branch workflow in those repos (outside environment protection),
> moving them into `apple-staging-signing` and `apple-production-signing` environment secrets
> (ideally with separate revocable keys) provides stricter branch and reviewer isolation.

### GitHub Environments

| Environment | Allowed refs | Protection |
| --- | --- | --- |
| `apple-staging-signing` | `develop` branch only | None |
| `apple-production-signing` | `master` branch + `v*` tags | Required reviewer (`@erskingardner`) |

### Secrets and variables

| Scope | Name | Purpose |
| --- | --- | --- |
| Repo variable | `APPLE_TEAM_ID` | Apple Developer Team ID (`V8U75D7Q49`) |
| Org secret (`marmot-protocol`) | `ASC_API_KEY_P8_BASE64` | Base64-encoded App Store Connect API `.p8` key (Cloud Signing + ASC API) |
| Org secret (`marmot-protocol`) | `ASC_API_KEY_ID` | App Store Connect API Key ID |
| Org secret (`marmot-protocol`) | `ASC_API_ISSUER_ID` | App Store Connect API Issuer UUID |
| Repo secret | `MARMOTKIT_BUMP_TOKEN` | Fine-grained PAT for `.github/workflows/marmotkit-rc-bump.yml` |
| Both environments | `OTLP_TOKEN_WHITENOISE_IOS`, `AUDIT_LOG_TOKEN_WHITENOISE_IOS`, `GIPHY_API_KEY_WHITENOISE_IOS`, `APTABASE_EVENTS_ENDPOINT_WHITENOISE_IOS`, `APTABASE_RETENTION_WHITENOISE_IOS` | Written to `Config/TelemetrySecrets.xcconfig` in CI |
| `apple-staging-signing` only | `STAGING_APTABASE_KEY_WHITENOISE_IOS` | Staging Aptabase key |
| `apple-production-signing` only | `PRODUCTION_APTABASE_KEY_WHITENOISE_IOS` | Production Aptabase key |

### Rulesets

- `develop` is the default branch, so pull requests target it and GitHub runs scheduled workflows
  (`marmotkit-rc-bump.yml`, `ios-staging-nightly.yml`) from its copy.
- **Branch ruleset (`safe master`):** explicitly targets `refs/heads/master` and
  `refs/heads/develop`: no deletion or force-push, pull requests only, `Lint result` and
  `Tests result` required, `merge`, `squash`, and `rebase` allowed (regular `merge` is required
  for `release/*` → `master` and `master` → `develop`).
- **Branch ruleset (`Require signed commits on all branches`):** every branch requires signed
  commits. The RC bump workflow commits through GitHub's API (`scripts/ci/signed-commit.py`).
- **Tag rulesets:**
  - `Protect release and staging tags` (`staging/*`, `v*`): blocks deletion and force-update.
  - `Restrict v* release tag creation` (`v*`): restricts creation to release maintainers
    (org admins, repo admins, repo maintainers).
