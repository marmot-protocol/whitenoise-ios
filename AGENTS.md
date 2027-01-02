# Agent Notes

This repo is a SwiftUI iOS app around the Marmot Rust runtime. Read this before changing code. People should start with [CONTRIBUTING.md](CONTRIBUTING.md); everything below applies to them too.

`AGENTS.md` is the canonical agent guidance file. `CLAUDE.md` should remain a symlink to this file for Claude-based tooling.

## Branches, pull requests and releases

- **Work branches from `develop`, and pull requests target `develop`.** `master` is production:
  it changes only through a `release/YYYY.MM.DD` pull request (branched from a soaked `develop`
  commit/tag with the Stable MarmotKit pin, CalVer version/build bump, and `CHANGELOG.md`
  update) merged via a **regular merge commit**, or a production hotfix. Never open a feature
  pull request into `master`, and never merge `develop` into it wholesale.
- **Never commit version bumps, build-code bumps, or changelogs on `develop`.** Staging builds
  stamp `CURRENT_PROJECT_VERSION` at build time only. Retire `testflight/*` tags; use
  `staging/YYYY.MM.DD` bookmark tags on `develop` and annotated `vYYYY.MM.DD` (or
  `vYYYY.MM.DD-build.<N>`) tags on `master`.
- **MarmotKit channel follows the branch.** `develop` pins the daily Release Candidate
  (`just sync-rc`); `master` pins Stable only (`just promote-stable`), and the CI check
  "MarmotKit release channel" (`scripts/ci/check-marmotkit-channel.sh`) fails a pull request
  into `master` that pins anything else. Do not move the pin as a side effect of other work;
  never hand-edit `Packages/MarmotKit`, rerun the script instead.
- **Production release is build-once, soak, promote-without-rebuild.** Merging `release/YYYY.MM.DD`
  into `master` triggers `.github/workflows/ios-production-release.yml` (gated by the
  `apple-production-signing` environment) to upload `Whitenoise (Production)` to Production
  TestFlight for internal soak. Once soak passes, run `just tag-release` on `origin/master`
  and push the annotated `v*` tag to trigger `.github/workflows/ios-appstore-publish.yml`,
  which promotes that exact already-uploaded TestFlight build in App Store Connect (no rebuild)
  and creates the GitHub Release, then merge `master` back into `develop` (keeping `develop`'s
  RC pin).
- **The daily bump PR** (`automation/marmotkit-rc`, from the "MarmotKit RC bump" workflow) is
  the place to fix call sites a `minor` RC breaks: read `rc/integration-notes.md` and the PR's
  list of breaking UniFFI changes, push fixes to that branch. The workflow stops replacing the
  branch once it holds commits by anyone else.
- **Local-first verification and CI split.** GitHub Actions macOS / `xcode-27` runner capacity is
  limited, so `.github/workflows/ios-ci.yml` (credential-free) runs two lanes behind the single
  required `"PR Checks"` status:
  - **PRs targeting `develop`**: lightweight `Static checks` only (`just checks`: MarmotKit
    provenance & release channel, `scripts/tests`, localization catalog, SwiftLint) on 1 `macos-15`
    runner (~1–2 min, never touches `xcode-27`). **PR CI on `develop` does not run the simulator
    test suite** (except the automated `automation/marmotkit-rc` bump PR, which runs `Full CI`).
  - **Post-merge `develop`/`master` pushes, PRs targeting `master`, `automation/marmotkit-rc`
    bump PRs, daily schedule, and manual dispatch**: single-lane `Full CI` on 1 `xcode-27` runner
    (serial: static checks → full simulator test suite). `develop` and `master` each take one
    runner at a time: a run that has started finishes, and of the pushes that arrive meanwhile only
    the newest gets the next run.
- **Verification workflow (mandatory for agents and developers):**
  1. **While iterating — targeted + dependent tests:** Run `just checks` and use
     `just test-only <Suite...>` to run the test suites for the files you changed *plus* the
     dependent suites that cover your change's blast radius (see the blast-radius table in
     [Tests](#tests)).
  2. **Pre-PR verification gate:** After reviews / merge verdicts are in and right before opening
     (or merging) a PR, run the full local gate `just precommit` (`just checks` + full `just test`)
     and report anything that failed rather than calling it done. Because `develop` PR CI is
     static-only, local `just precommit` is the real pre-merge gate.
- The whole flow, GitHub Environments, secrets, and hotfixes:
  [docs/release-flow.md](docs/release-flow.md) and [docs/releases.md](docs/releases.md).

## Start Here

- Main app entry point: `whitenoise-ios/whitenoise_iosApp.swift`
- Global state and runtime ownership: `whitenoise-ios/Core/AppState.swift`
- Marmot wrapper: `whitenoise-ios/Core/MarmotClient.swift`
- Shared app/extension config: `Shared/AppContainerConfig.swift`
- Notification projection: `Shared/LocalNotificationProjection.swift`
- NSE projection policy: `Shared/NotificationServiceProjection.swift`
- Transcript export: `whitenoise-ios/Core/ConversationTranscriptExport.swift`
- Media cache and draft image processing: `whitenoise-ios/Conversation/MessageMediaAttachment.swift`
- Flavor build settings (telemetry, audit, push): `Config/AGENTS.md`
- Manual release checks: `docs/manual-tests.md`

## UI and UX

- For UI, UX, interaction, copy or component work, read
  [.agents/skills/wn-ios-design/SKILL.md](.agents/skills/wn-ios-design/SKILL.md)
  and the parts of [docs/ios-design.md](docs/ios-design.md) it points to. The
  guide holds the rules and the designer's decisions.
- For a requested design review, also read
  [.agents/skills/wn-ios-design-review/SKILL.md](.agents/skills/wn-ios-design-review/SKILL.md).
- These skills do not authorize builds, running the app, commits, pushes, or
  posting to GitHub.
- Prefer native SwiftUI/UIKit patterns and reuse the existing `WN` components.
- Work on one selected screen or bounded flow at a time. Preserve production
  behavior; flag any required backend, persistence, or lifecycle change separately.
- Filled buttons are `WNButton`, or use `wnPrimaryButtonStyle()` for a label of
  their own, never a raw `.borderedProminent` or `.glassProminent`: the accent
  is white in dark mode, so the system's white label vanishes (lint enforces
  this). Labels on an accent or `Color.primary`
  fill use `WNNeutralAccent.foreground`. Check every new control in light and
  dark mode.
- Verify visual changes in the current build. The user is the final visual and
  product acceptance authority.

## Architecture

Swift owns UI, app lifecycle, navigation, presentation state, and iOS notification plumbing. Marmot owns accounts, MLS group state, storage, relay catch-up, message processing, and push-token cryptography.

`AppState` is the app's observable hub. It owns the `MarmotClient`, active account, phase routing, pending navigation, toasts, visible-chat tracking, notification subscription, native push sync, and runtime suspend/resume around app backgrounding.

Bootstrap retry is user-visible from the startup failure screen and may happen
after the runtime was released for background suspension. Starting the runtime
from bootstrap must clear foreground/suspension gates and increment runtime
generation just like foreground resume.
If bootstrap fails after creating or starting a runtime, release that partial
runtime before showing the failure screen so Retry rebuilds a fresh runtime.

Background task identifiers used during runtime suspension must be owned and
ended on the MainActor; UIKit expiration and completion paths should share an
idempotent end helper.

Keep lightweight popovers/sheets, such as the emoji picker, out of navigation
containers unless they actually need navigation state. Stable option models and
grid metadata should be precomputed outside `body`.

Conversation initial positioning may hide timeline content until the first
layout-driven scroll to the bottom or targeted message has settled. Keep that
path cancellable and tied to scroll/layout callbacks, not fixed delay chains.
The one exception is the reveal watchdog: each re-aim restarts it, and it shows
the timeline if no callback settles it, so a missed callback never leaves the
spinner up. Until it settles, window replacements do not restore the reader's
place (an unread chat opens in history mode), a target the window dropped is
aimed again, and a position that settles past the end returns to the bottom.

The conversation timeline is a `LazyVStack`, so only the rows around the
viewport are laid out and the rest have estimated positions. Keep each
`ForEach` element a single view. Keep the reader's place across a window
replacement through `ChatListViewport` (an estimated move once the rows are in
the model, then an exact restore when the row lays out), not `ScrollViewProxy`:
UIKit overrides a proxy scroll during a touch. Scroll to a row that is not laid
out without animation, do not request pages while a jump is in flight, and aim
the jump again if a window still lands under it.
After a layout-only change, row visibility and the measured tail are reliable;
`onScrollTargetVisibilityChange` is not.

Do not write tests that assert on source text via `String(contentsOf:)` (or
any other read of a `.swift` file's contents). They test that code is *spelled*
a certain way, not that it *behaves* a certain way, so they pass while broken
and break on harmless rewrites. When a private SwiftUI or async path needs
coverage, extract a small pure helper for the decision point and assert on its
behavior instead.

`Shared/` is compiled into both the main app and the Notification Service Extension. Keep code there extension-safe. Do not use `UIApplication`, app delegates, SwiftUI views, or APIs unavailable to extensions from shared files.
Keep keyboard notification adapters and other SwiftUI/UIKit-only helpers in the app target; `Shared/` may hold CoreGraphics-only layout constants that the extension can compile safely.

## Rust Bindings

Imported nsec identities use MDK's durable interactive onboarding. Keep unfinished
accounts out of normal account activation and maintenance until `snapshot.ready`.
Render offered actions from the current snapshot; the single-device acknowledgment
automatically continues initial KeyPackage publication without another approval.
Use “Continue” for `noneFound` and “Continue anyway” for possible or unknown
installations; the app acknowledges that step automatically
(`AccountSetupPolicy.automaticAction`), bound to the offered revision, and offers
linking after setup instead. Never publish a follow list during setup; skip that optional step
when MDK offers it. Profile editing is optional and reuses the sign-up form in a
sheet. Save publishes the entered profile and dismisses only after success.
Relay recovery offers another discovery relay or the app's two seed relays,
with the exact destinations and publication explained before the action.
Save/default-relay actions may propose and approve as one explicit user action,
using the returned proposal revision. Never auto-approve restored proposals or
replace settings after an inconclusive lookup on the user's behalf. When a failed
inbox lookup still offers `editRelays`, Replace With Default Relays is an explicit
at-your-own-risk action: confirm with a warning that it replaces any existing list,
then show the proposal for review before approval. A discovery search that MDK
completes without throwing dismisses its sheet and leaves the step's findings on
screen; only a thrown error is a search failure. Cancel and
drain onboarding subscriptions and operations when suspending the runtime, and
retain checkpoints as an internal readiness gate after launch, without reopening
setup or offering a deferred-setup selector. A new explicit Sign In restarts
unapproved checks. With MDK 0.9.20, invalidate host callbacks, cancel the MDK
attempt before draining in-flight host operations, and await cancellation before
starting again. Approved and ready attempts can also be cancelled. Do not fall
back to sign-out or reuse an old checkpoint after a failed cancellation.
Persist only the host gate requiring an explicit Open Chats action, not UI progress.
Never reset an interactive
checkpoint through the legacy incomplete-setup recovery path.
Account refresh must stage reads before changing account/setup routing. Propagate
cancellation and transient startup-readiness errors so lifecycle retry still works.
Other checkpoint read failures exclude only that identity from both ready accounts
and setup snapshots; never fail the whole refresh, guess readiness, or synthesize
an unfinished account. Clear an excluded active selection, and retry its durable
checkpoint on subsequent refreshes without deleting or resetting it. Keep readable
unfinished identities excluded from normal activation. Refresh only
the active attempt model; never select another unfinished identity automatically.
A refresh started before a new Sign In must not discard or overwrite its new setup
model when the older read completes. Bind staged reads to their original attempt
revision, including a failed completion that restores the same model.
Remove stale setup models when their checkpoints vanish.
Observe onboarding with `OnboardingSubscription.nextCancellable()`. The generated
`next()` can't be cancelled, so never wait on it.
Unreadable or exhausted checkpoints stay excluded from normal activation.
Offer explicit `recoverOnboarding` only after `onboardingRecoveryRequired`; explain
sign-out, latest-only evidence, and unchanged relay publications. Recovery never
begins setup or approves publication. The user explicitly signs in again.
Bind repair/device approvals to the displayed revision and recovery epoch; use
the epoch-aware APIs whenever the same displayed snapshot has a recovery epoch. Reject an entire relay
proposal if any address is unsafe; never hide an invalid entry and approve the rest.
Request `proposeOnboardingRelayRepair` only on explicit Suggest a Fix. On the shared
Relay/Inbox step, `AccountSetupRelayStepPresentation` makes it the primary action
when Use Default Relays isn't offered (a step retry and Search Default Relays then
stay available as secondary actions). Show MDK's typed relay diff for consent and
approve only when it accounts for every published tag. A proposal MDK marks
`inconclusive` (built on a relay or inbox check that didn't finish) is approved
only after an at-your-own-risk confirmation, and Use Default Relays stops at its
review instead of approving. `removeUnusableRelays` offers Suggest a Fix, and the
diff says why each relay goes (`removalReason`). `ManualReview` never
approves: prefill the editor from `beforeTags` or offer the separately labeled
default-relay replacement, which returns its own diff.

The generated Swift bindings and immutable remote binary declaration live in `Packages/MarmotKit`. The source of truth is the MDK MarmotKit release published from `marmot-protocol/mdk`.

- `develop` pins MDK's daily verified Release Candidate (`marmotkit-vX.Y.Z-rc.N`):

```sh
just sync-rc                 # or ./scripts/sync-rc.sh
```

- `master` pins Stable releases only (`marmotkit-vX.Y.Z`), promoted from the RC that staging soaked:

```sh
just promote-stable X.Y.Z    # or ./scripts/promote-stable.sh X.Y.Z
```

- To install a specific formal release, RC tag, or published `master` snapshot SHA directly:

```sh
./scripts/sync-bindings.sh 0.20.0-rc.2
./scripts/sync-bindings.sh 0.20.0
./scripts/sync-bindings.sh <full-master-sha>
```

`scripts/ci/check-marmotkit-channel.sh` enforces that `master` pins only `channel: stable` and warns when a pre-release pin is 23 or more days old (GitHub deletes RC assets after 30 days). For local reproduction only,
`scripts/sync-local-bindings.sh <clean-mdk-checkout> <full-master-sha>` builds
matching artifacts with both exporters; restore the published pin before committing.
Keep the XCFramework ignored. Since 0.16.0 (expanded in 0.20.0 to cover `OnboardingSubscription`, `EventsSubscription`, and the other stream subscriptions) the generated Swift ships
`nextCancellable()` for MDK subscriptions; never add host-side
copies, which Swift rejects as duplicates. On each binding refresh run the native
cancellation tests (`CancellableSubscriptionAdapterTests` and
`RuntimeOwnershipTests`). Do not patch generated binding files directly or commit an expanded XCFramework. Change Rust/UniFFI, publish an immutable release, install it with the script, then validate the iOS app. The generated Swift source, binary URL, checksum, and privacy manifest must always move together.

Every `Marmot` construction, including the NSE and tests, passes
`marmotDeploymentWhiteNoise()`; its keychain service is the one existing installs
use, so never substitute the neutral deployment or edit `keychainService`. Keep the
shared Marmot root excluded from backups: MDK stores device-bound account databases
and encrypted `media/` files there.

Group changes (invite, remove, admin, profile, image, retention, disbanding, and the
step-down before leaving) can fail with the advisory `GroupCatchingUp` or
`GroupCommitUndelivered`. Run them through `GroupChangeAdvisoryRetry`: on `GroupCatchingUp`,
run `catchUpGroup` once (default 5 s budget) and retry the change once without prompting if
MDK reports `.caughtUp` or `.notBehind` (aborting silently if cancelled, switched account, or
restarted during catch-up); otherwise ask the user, acknowledge only after consent, then retry
once. Acknowledgements admit one attempt and are not persisted. Choosing Wait is not an error
toast. Attach `groupChangeAdvisoryAlert` to whichever view is on top when the change runs.
Chat/Group Info also offers confirmed on-request sibling chat repair (`requestSiblingChatResync`),
pre-grant confirmation and cancellation (`confirmSiblingChatResync`, `cancelSiblingChatResync`) when
MDK reports `awaitingGrantConfirmation` (also surfaced in the conversation recovery banner, with a
`deliveryUnverified` note when set), through `GroupRecoveryModel` and
`SiblingChatRecoveryPresentation`, refreshed on `GroupStateUpdated` (including via
`RuntimeEventRouter.groupDetailsRecoveryRoute` while Chat/Group Info is open).

Creates and invites go ahead with the members MDK can reach and report every
requested account in `memberOutcomes`. A missing `created` or invite
`summary` means nothing changed; read it through `requireCreated`/`requireSummary`
and word skipped accounts with `GroupMemberOutcomePresentation`. `selected` is
not a join or Welcome delivery. On `CreatedGroupMemberReportUnavailable`, open the
named group; never create another. A permanent relay refusal of a confirmed group
change (`groupCommitDelivery.refusedRelays`) shows in the conversation's recovery
area until the user dismisses it through `acknowledgeGroupCommitUndelivered`.
While the group's own commit is pending, changes, leaves and declines fail with
`GroupCommitPending`; no acknowledgement releases it, so word it and let the user
retry later. A change MDK gives up after its call returned arrives as
`GroupChangeNotDelivered`: toast it like `QueuedIntentRefused` through
`ToastState.enqueue`, so back-to-back notices show in turn, and acknowledge it
(`acknowledgeChangeNotDelivered`) only once its toast has been shown. Its timer runs
only while the scene is active and the App Lock shield is down. Sign Out acknowledges that profile's queued notices
before the account closes, so they never come back; Sign Out & Wipe drops them, since MDK removes the records. MDK keeps each record until acknowledged but
the event only notifies, so once per launch the app also reads
`groupChangesNotDelivered` for every chat and raises the newest one the same way.
`NoUsableRelay` offers no retry.
Both the app and the NSE call `setAuditLogSource` before any account opens.
Delete on a failed own send calls `discardFailedSend`, which publishes nothing;
polls and stickers sent while replying carry the same reply tags as text.

Avatar metadata from presented rows, conversation headers and identity sidecars
is authoritative. Request only visible `avatarAsset.target` values and read the
returned opaque references through MDK. Preserve account/runtime isolation;
decoded pixels are host presentation state, while acquisition and durable bytes
belong to MDK. Do not fall back to a host URL fetch for a prepared placeholder.

Attachment libraries use bounded MDK attachment-history pages and preserve the original
message/slot identity and collection baseline. Deletions and scope changes discard
pages; additions keep existing cursors valid. Read retained bytes through opaque
MDK references, discarding partial bytes on revocation. Never silently retry a
removed/cancelled attachment from an automatic UI load. AttachmentPolicyBridge revokes per-account permissions in event order, then grants
only the captured generation against current media/network preferences. Construct
all runtimes in HostManaged mode before startup. Automatic loads use original-slot
requestAutomaticAttachment and opaque local reads, never legacy downloadMedia or
explicit retry on a read miss. Voice notes follow the Audio preference. Preserve
terminal acquisition states until an explicit user retry. Do not escalate automatic
loads to explicit jobs. `StorageBlocked` is a download parked for free space, not a
retry timer: stop waiting, ask the user to free space, and let the explicit Retry readmit it.
Download limits are not editable in the UI; preserve MDK's stored policy and enforcement.
`retainedBytes` no longer limits storage. Keep media lives in Manage Storage.
`setAttachmentKeepMedia` removes and counts in one call, so confirm a shorter window
by name and report the returned count afterwards; never estimate it beforehand.
Share sheets get documents from MDK's `openAttachmentHandoff` on the original slot,
not a host plaintext export; in-app display stays on `readAttachmentAsset`. MDK
writes the copy without complete Data Protection: set `.complete` on the leased file
before exposing its URL, and release the lease instead of sharing if that fails. Never
change protection elsewhere in the Marmot root, which the NSE reads while locked. Release
the lease on completion and on dismissal through the live runtime (idempotent; retry
`Io`, `StorageClosed` and no open runtime, since a suspend closes the runtime that
opened it). Cancel a copy only through its `MediaFileTransferControlFfi`, never by
cancelling the awaiting task.
Only bytes MDK has no slot for (an outgoing draft) use the host export.
Outgoing attachments may reach MDK's 512 MiB blob limit. Read picked files through
`PickedMediaFile` (an unlinked, mapped clone), never into resident memory. A draft save
sends only new attachments inline and keeps those the draft holds by id
(`saveMessageDraftInputsIfRevision`, `.retained`). MDK still reads the inline ones on
each save, so one over `maxDraftAttachmentBytes` goes into the draft as a file:
`ConversationDraftStore.stageLargeAttachments` has MDK copy it in
(`stageMessageDraftAttachmentFile`, one write at a time per draft). Since MarmotKit 0.19.0 a save keeps every attachment it doesn't name, so
one the user removed from the composer is sent as `.removed`
(`MessageDraftAttachmentInputs.inputs(removingUnnamed:)`); never list kept ids. A reopened draft reads it back in chunks into a mapped private copy. Until
the copy lands, or if it fails, the attachment is left out of saves and its message
sends without a draft revision, as before: no recovery copy, and a failed send stays
in its bubble. From a draft send's tap until it claims its revision, composer edits are only
recorded (a save would move the revision it claims), and a claimed revision that doesn't hold exactly
its attachments fails the send. Texts may overtake attachments (`OutgoingSendQueue`): one tapped while
another send holds the draft goes out without a revision and leaves that draft as it is. A composer that hasn't received its
saved draft writes with `keepsSavedFiles`, so its saves remove nothing and MDK keeps every attachment the draft holds; its
read holds the draft's write slot and returns an earlier edit with the saved
attachments, and once a read fails its writes stop keeping them. Until it has the draft, the
composer may be typed in but sends nothing and takes no attachments. The read waits
out a send in flight and copies already under way, and a read cancelled by suspension
is retried, never failed. Its earlier edits neither start nor cancel copies, and no save
is skipped as unchanged while a copy can still commit. The host copy MDK
stages from is written outside the write slot, and suspending the runtime cancels draft
copies and reads rather than waiting for them. Do not rebuild draft recovery in host memory; it needs MDK's revisioned
draft. Images keep `maxImageSourceBytes` before decoding. The composer refuses an
attachment that would take one send past `maxFileMediaCiphertextBytes()`.
Conversation-open performance ends at rendered layout, uses the navigation consent
ticket, and records unavailable/cancelled/timeout outcomes separately from success.

Group reports use encrypted group transport and are visible to group members.
App Review also requires reports and blocks to reach the developer. Report
(including in direct chats, which have no group report) and Block and Report also
call MDK's `submitModerationReport`, a NIP-59 gift-wrapped NIP-56 report to the
flavor's IPF reports key (`WHITENOISE_MODERATION_REPORT_PUBKEY`) on the seed
relays, only on explicit user action. It is additive to `reportMessage`. MDK
sends only the reported key, the reason and the optional explanation; Block and
Report sends `other` with no explanation, and only after the block is confirmed.
Never add message, group or relay identifiers. Gate every report-to-White-Noise
affordance on `moderationReportingAvailable`; Block itself never depends on it.
Retained outcomes (`AcceptedPending`, `CompletionUnknown`) are queued by MDK and
retried on catch-up: report them as waiting, never resubmit them.
Dismissal labels resolve individual reports without deleting their message.
Admin deletion uses `deleteMessage`; MDK authorizes it against source group state.
Pending acceptance is not completed moderation. Refresh reports from projection
updates, and use `reportedMessage` for the current deletion-masked content,
including targets hidden by personal blocking. Keep report plaintext only in
transient review state; MDK owns durable storage.

## Device linking

Multi-device linking follows MDK's device groups: a new device asks
(`startDeviceLink`), both devices show the same seven emoji, the user confirms on
both, and the device already signed in adds it (`linkDevice`, whose commit is the
approval). Since MarmotKit 0.18.0 every constructor opens with device groups on and
nothing turns them off, so Settings → Devices and the link and sign-in UI are
always offered. The app and the NSE open with `Marmot.newWithConfiguration`; never
reintroduce a toggle or a second constructor. While a link is under way, each
device row shows MDK's `chatProgress` (chats added on the approver, joined on the
new device) and nothing once MDK reports none.
`DeviceLinkStore` on `AppState` mirrors the active account's link snapshot,
devices, sign-ins and compromise warning, re-reading on MDK's
`DeviceLinkChanged`/`LinkedDevicesChanged`/`UnrecognizedSignInsChanged`/
`CompromiseWarningChanged`/`KeyPackageRefreshOverdueChanged` events, and routes
user choices back; MDK owns every decision. Each action captures its account and
runtime once and runs every MDK call (and any sheet it opens) against them, never
the profile active by the time a later step runs. Word `MarmotKitError.Refused`
codes through `DeviceGroupRefusal`. Only the new device can start a link, and
either device may look new to the other, so the Devices screen offers both sides:
Add a New Device (steps for the new device, waiting for its request) and Link to
Another Device; sign-in rows open Add a New Device. "Signed in on another
device?" is offered only on the device that finished setup in this launch
(`NewDeviceLinkOffer`), and its Link action starts the link directly. Requests for the device's other signed-in profiles are read on their own
`DeviceLinkChanged`, never answered automatically, and surfaced only through
explicit entry points (the Chats banner and Devices → Other Profiles), never an
unsolicited alert; Review activates that profile, then presents the request
there. Incoming link requests never auto-present an approval sheet over the
current screen; they surface in the Chats banner and Devices → Link Requests and
open only when the user explicitly taps one (including one MDK can't link yet—rate
limited, needs an update, too many devices, competing requests—which explains why
and offers only Not Now to decline it). An already-opened approval sheet stays
open until MDK clears its request or the user dismisses it, never advancing
automatically to another request; Link waits 1 second after confirmation emoji
appear before enabling. At least one explicitly refused link request (Not Now,
emoji mismatch, or rejected sign-in) within a 1-hour window plus another
distinct refused or currently waiting request escalates a waiting Chats banner
to the repeated-request warning; timed-out, cancelled, and answered-elsewhere
outcomes do not count as refusals (`DeviceLinkRepeatedRequestTracker`
is an in-memory UI heuristic cleared on relaunch, not durable MDK security
state). Link to Another Device stays offered on a device that already has a
device list; linking it there moves it. Devices → Moving This Device shows each of MDK's
`moves` and, for old devices it recognizes (`questionSuppressed`), says to link them from
that device, with Dismiss (`dismissDeviceGroupMoveSibling`). While a link this device
approved is still `.linking`, both places warn to finish it before moving. Show the roster's label and settings, not the user's typed values,
once MDK reports them. Never approve, reject or start fresh on the user's behalf.
MDK turns on account-devices (`marmot.group.account-devices.v1`) automatically
once every member's devices support it (after a random delay of up to 15 minutes
on an admin's device, while device groups are on); the client never runs timers,
eligibility logic, or automatic activation calls. Every active member sees the
chat's linked-devices status (`AccountDevicesReadinessSection` in chat details):
`alreadyEnabled` shows On, `eligible` and `notAdmin` show turning on
automatically, and other states show what the chat waits on (`ownAccount` for
this user's own devices, and admin-only `blockingAccounts` for whom to ask—never
which device or how many). Refresh readiness when the chat's epoch advances (`GroupDetailsView`'s
`accountDevicesActivationKey`), as well as on group-state updates. Keep
`enableAccountDevices` only as an optional admin "Turn On Now" shortcut (in chat
details and `ClosedLinkedDeviceChatsView`) while `activation` is `eligible`,
confirmed and run through `GroupChangeAdvisoryRetry`, with no conversation
banner or cooldown. `chatsClosedToLinkedDevices` lists each closed chat
(`ClosedLinkedDeviceChatsView` groups them into turning on automatically, waiting
on member updates, device limit, and cannot sync); `LinkChatProgressFfi.closed`
surfaces the exact closed count on both the approver and the newly linked device.
Disbanding follows the same disclosure rule (`hasDisbandingBlockers`,
`ownAccountBlocksDisbanding`, and admin-only `disbandingBlockers`).
Imported chat history: `TimelineStore` keeps each row's `HistoryImportOrigin`
(`importedFrom`/`historyImportProvenance` live only on the raw timeline record) and
draws a divider above the first live row after imported ones, naming the device by
its current roster name. While `chatHistoryImports` says a chat is receiving, the
conversation's recovery area shows progress; MDK names no device until it arrives.
Every device gets a name: the approving device names itself on its first link (applied
once the roster lists it, retried on `device_group_busy`), the new device can rename
itself on Device Linked, and an unnamed device reads as "<platform> · <client>".
Sign Out & Wipe with linked devices says the other devices finish removing this one;
the wipe report shows `siblingsNotReached` (never clean) and `groupsLeftToSiblings`.
An unlinked account stays listed (`unlinked`, `signedOut`), so `DeviceUnlinked`
offers Remove from This Device (`signOutAndWipe`, through the same wipe as Sign Out &
Wipe, which leaves another active profile open, and only while MDK still lists the
profile `unlinked`) or Later, which routes away like
a sign-out; each launch raises it again, once, for a signed-out `unlinked` profile. Signing in to it fails with `AccountUnlinked`; the import flow asks
before removing that copy and retrying the import.

## Chat presentation and invitation recovery

Render titles/avatars from MDK's presented chat-list snapshots; do not reselect
from profiles or rosters. Layer the active account's cached local nickname over
direct-peer titles; preserve MDK's avatar and avoid profile hydration for this override.
Take the attached snapshot once, then consume complete
updates in generation/sequence order. Presentation revision alone cannot suppress
unread/pin updates. Reopen when the account-store epoch changes. Cancel native
`next` waits when replacing the handle. Keep pending-invite avatar egress suppressed.
Resolve just-created destinations from the creation cache immediately, then overlay
the keyed presented row. Unrelated live updates must not discard that keyed read;
preserve a newer target row and reject account/runtime/handle replacements.
The app has no thread view. A NIP-22 thread message (kind 1111 with a parent)
shows inline as a reply quoting its parent and counts as chat activity like
kind 9 (unread, read marker), as MDK does; a kind 1111 without a parent is not
activity, and one that isn't a comment is an unsupported event. A quote of a
kind 1111 follows MDK's `thread`. Answer any row with `replyToMessage`, never
`sendThreadMessage`.
Start a chat with one person through `startDirectConversation`, which reuses or
creates the canonical direct chat and is safe to retry; seed the creation cache
from a `chatListRow` read after it. Only the chooser's explicit Start New
Conversation creates a separate group, and its retry prompt keeps that intent.

Read group recovery on conversation entry and raw `groupStateUpdated` events;
the ordinary group-record subscription can deduplicate recovery-only updates.
Recovery failure is advisory, never membership evidence or a composer gate.
Show the authenticated inviter and require explicit rejoin confirmation using the
exact displayed Welcome ID and local-state token. A failed/stale approval refreshes
the offer and requires new consent. Decline only removes that offer.

Host message-visible timings begin at Send or a new inbound projection and finish
at the first visible layout callback. Never time SDK completion, history loading,
SwiftUI body evaluation, or sender timestamps. Keep pending observations bounded
and invalidate them with consent, runtime, account, and conversation changes.
App-defined preparation stages use `ProductTimingStage.registry` and MDK's
`recordHostTiming`; keep them separate from visible-message milestones. Register
only finite aggregate elapsed/outcome schemas, require renewed consent when the
registry expands, and capture elapsed time before the bounded recorder queue.
Surface MDK's "history may be incomplete" notices: account-wide ones at the top
of Chats and group ones in that conversation's recovery banner, each with an
explicit Dismiss. Never dismiss on the user's behalf or persist a notice id
(it changes when recovery re-arms). A `false` dismissal is stale: re-read the
list. Parked loss keeps MDK's transport cursor fenced until dismissed. Keep
notices out of analytics.
Edit an own text or reply that MDK has not delivered through
`editLocalMessageWithClientToken` with a fresh edit token per revision, not
`editMessage`. Render a malformed kind-1068 row as unsupported, never as its
raw question, and close poll controls at `endsAt` while on screen.
Report MDK's shared `host_*` stages (`HostPerformanceOperationFfi`) with the
boundaries in MDK's runtime-latency telemetry catalog, through
`ProductAnalyticsRecorder.recordStage`. Lifecycle stages that run before or
across a consent sink (window/runtime init, account load/switch) record
directly on the client. Report only observable stages: SwiftUI has no frame,
font, cross-conversation search, media-queue, handoff or media-apply
boundaries, so those stay zero rather than being approximated. Time
per-profile reads only for single-profile requests. Preference writes report
`host_settings_save` through `HostSettingsSaveTiming`, which the extension
never installs.

## Notifications

The app uses privacy-preserving MIP-05 native push.

- Main app bundle ID: `dev.ipf.whitenoise.ios`
- NSE bundle ID: `dev.ipf.whitenoise.ios.NotificationService`
- App Group: `group.dev.ipf.whitenoise.ios`
- Production URL scheme: `marmot`
- Production legacy URL scheme: `whitenoise`
- Staging URL scheme: `marmot-staging`
- Staging legacy URL scheme: `whitenoise-staging`

Rules for notification work:

- APNS payloads must stay generic.
- Do not include account IDs, group IDs, sender names, message IDs, or plaintext in provider payloads.
- APNS pushes target the main app bundle ID, not the extension bundle ID.
- The Notification Service Extension may enrich the visible notification only from local Marmot state after `collectNotificationsAfterWake`.
- The Notification Service Extension must honor each account's `localNotificationsEnabled` setting before rendering decrypted sender or preview content.
- The Notification Service Extension cannot suppress an alert that already woke it. If no local presentation exists, deliver the generic fallback content rather than blank content.
- A Notification Service Extension wake alerts once. Its primary presentation uses `UNNotificationSound.default` when rendering visible message content; additional presentations and overflow summaries use `NotificationContentDecorator.Alerting.quiet` (no sound, `.passive`), so a caught-up backlog lands in Notification Center without a burst of sounds.
- Do not abandon additional NSE presentations after `collectNotificationsAfterWake`; those records have already been consumed from Marmot's background notification cursor.
- Native push relay hints from configuration must be validated with the shared `RelayURL` normalizer; malformed hints should behave like an omitted hint.
- Production and staging use different native-push server pubkeys (`WHITENOISE_PUSH_SERVER_PUBKEY_HEX`). The relay hint (`WHITENOISE_PUSH_RELAY_HINT`) is currently shared because both flavors use the same relays. See `Config/AGENTS.md`.
- Sign-out must cancel and await any in-flight native-push registration sync before clearing the removed account's push registration.
- Disabling native push must flip the local preference off before clearing the server registration; if registration cleanup fails, roll the preference back on and, when that succeeds, restore push registration through the tracked foreground registration task so sign-out and suspension can still drain it.
- Foreground resume must schedule native-push registration independently from relay catch-up success; catch-up failures are best-effort and must not skip push reconciliation.
- Main-app and NSE local notification presentation must fail open if a settings read throws; only an explicit disabled setting should suppress.
- The main-app notification subscription must resolve `localNotificationsEnabled` off the MainActor before running foreground suppression.
- `NotificationDriver` task state is MainActor-owned; runner completion must hop back to MainActor before clearing task storage.
- Notification subscription retry failures should show at most one generic user-facing banner per outage; do not surface raw backend error descriptions in that toast.
- The main app should not keep the Marmot runtime alive indefinitely in the background. It suspends the runtime on background and restarts it on foreground.
- The notification preview mode (`NotificationPreviewStore`) is per-device, not per-account: it lives in the shared App Group suite so the main app and the NSE apply one policy, and an absent, unrecognized, or unresolvable preference reads as `.generic`. Redaction happens once, in `LocalNotificationProjection.makePresentation`, so the foreground presenter, the NSE's primary content, its additional presentations, and overflow summaries all inherit it. Sender-only reuses the existing no-preview wording and keeps group-state notices; generic delivers the same title/body as the extension's fallback and must also drop `senderName`/`senderAccountIdHex`/`senderPictureUrl`, which keeps plaintext and the sender out of the communication intent. No notification path (main app or NSE, in any preview mode) may initiate unprompted remote HTTPS avatar fetches: `NotificationCommunicationDecorator.avatarData` returns `nil` until MDK exposes opaque local avatar references on `NotificationUserFfi`, and non-message triggers (such as `.groupInvite`) drop `senderPictureUrl` as well. Preview mode never changes which notifications are delivered — that stays with `localNotificationsEnabled`, archived state, and the per-chat notify mode.
- Direct mentions (`isMention`) break through a muted chat — a timed mute, Mute → Always, and the per-chat "Nothing" mode, which share one stored state — only while the per-device `MutedChatMentionsStore` preference (Settings → Notifications → Mentions in Muted Chats, default on, shared App Group suite) is on. Thread the resolved bool into `NotificationPresentationPolicy` (`notifyModeAllows` is the one per-chat gate) on every path: the foreground subscription, `willPresent`, and the NSE's archived-lookup prefilter and `serviceDecision`; the NSE reads it once per wake beside the notify-mode snapshot. An unresolvable suite reads as off. `willPresent` lets only an explicit stored mention bit with a resolvable account id break through. MDK suppresses blocked senders before the host sees them.
- The chat-scoped notify-mode/mute store fails safe (suppressed) when the shared App Group suite cannot be resolved — the fail-open rule above governs Marmot settings reads, not this store; falling open here would audibly un-mute every muted chat.

If notifications are flaky, check token registration, group push-token gossip, relay hints, transponder visibility on the relay, and NSE timeout behavior before changing UI code.

## Remote Image Search

The group image web search is an explicit third-party egress surface. Keep DuckDuckGo requests and result thumbnail fetches on ephemeral, no-cookie/no-cache URL sessions, and keep the in-app disclosure aligned with the actual hosts contacted. Do not use `URLSession.shared` or SwiftUI `AsyncImage` for this search/preview path.

## Built-in Emoji

`:marmot:`, `:wn:` and the `:marmot_*:` emoji (`CustomEmojiBuiltins`) ship as
asset data sets. `:marmot:` and the expressions are 128 px pixel art;
`:marmot_classic:` is the previous 72 px `:marmot:`. White Noise for Android and
Linux are adopting these PNG bytes and show the classic image for plain
`:marmot:` until they do; never revert the iOS assets to match them. Once
adopted, keep every client byte-identical. The same bytes are published as White Noise's
`white-noise` kind 30030 emoji set. Product names (Marmot, White Noise) are
spoken untranslated; the expressions' VoiceOver names come from the string catalog.
Untagged text and reactions render them from the bundle, but a row's own NIP-30
tag wins. Sending one uploads the bundled bytes like any custom emoji, so other
clients get the image, and a built-in shortcode always sends the built-in image.

## Stickers

Sonar sticker packs are public events, and the installed list (kind 10031) is
published on install and uninstall. MDK validates every sticker image but keeps
no copy; `fetchStickerAsset` downloads from a URL the pack's author chose, which
discloses the device's IP address. `AppState.stickerAssets` therefore keeps the
active account's downloads in memory for all its chats, until the account
changes. Keep `StickerLoadPolicy` as the one gate: a received sticker loads by
itself only from an installed pack while Photos auto-download allows it,
otherwise on tap. One that is already in memory needs no tap, because showing it
contacts nobody. Discovery lists stay text-only until a pack is opened. Keep the
egress disclosure on the picker and pack screens.
Each account starts with White Noise's own packs (`StickerDefaultPacks`):
opening the picker installs any it hasn't had on this device, after the first
sync. `StickerDefaultPackLedger` records each one, so a removed default pack
is never reinstalled while the profile stays on the device.

## Emoji Sets

NIP-51 emoji sets (kind 30030) live in MDK; `EmojiSetLibrary` on `AppState` is
the host's per-account view. Browsing and sync are text only. Preview images
(`fetchEmojiSetAsset`) and installs download from hosts the set's author chose,
so request them only after the user opens a set or taps Install, and keep the
egress disclosure on those screens. Installed emoji read MDK's stored bytes
(`readInstalledCustomEmoji`) and send like any custom emoji. The kind-10030
user list is read-only: suggest its sets, never publish it.

## Storage

- `UserDefaults` stores app preferences such as active account, developer mode, and recent reactions.
- The shared App Group container stores the Marmot root used by both app and extension. The MDK cutover root is `White Noise/Marmot`; do not migrate the legacy top-level `Marmot` root or old secure-storage entries into it. Users must re-import their nsec after this cutover.
- Marmot stores account secrets in the Keychain.
- What the app stores per profile outside Marmot is cleared in `AppState.clearLocalData(ofRemovedProfile:accountIdHex:)`, which every way of removing a profile calls. Add each new per-profile store there and to `RemovedProfileDataTests`.
- Decrypted media cache files under `Caches/EncryptedMedia` must set complete file protection on both the directory and cached plaintext files. Large video playback streams original-slot reads directly into a `.complete`-protected staging file there and publishes it after SHA-256 verification. Large `Data` reads of retained attachments stream into an immediately-unlinked file under `tmp/WhiteNoisePickedMedia` (unlinked before plaintext flows) mapped read-only with `completeUntilFirstUserAuthentication` so device lock cannot fault an unreadable `.complete` mapping. The cached files are copies of what MDK retains: each `MessageRetentionSweeper` pass follows MDK's attachment-removal journal (`followMediaRemovals`) and clears them once MDK has let go of an attachment, which also covers deletions that arrived without the app. The journal cursor lies beside the files.
- Temporary transcript export JSON files contain raw conversation event history; write them with complete file protection and remove them after the share sheet completes or dismisses.

Do not add a second storage path for data Marmot already owns.
A reply typed on a notification is the one exception, because MDK's store can be
closed then: `ConversationDraftStore` keeps it in a file of its own until MDK has
stored the send (`sendTextWithClientToken`). What MDK never stored becomes the
chat's draft when the account's drafts load next, unless the chat has one.

## Code Style

- Follow the existing SwiftUI and Observation patterns.
- Keep feature state in view models when it is screen-specific.
- Put cross-screen app state in `AppState`.
- `AppState.telemetryBuildConfig` must use the live runtime config when present
  and a cached fallback while the runtime is suspended; do not recompute
  `TelemetryBuildConfig.current()` from the accessor.
- `AppLanguage.didChangeNotification` carries the selected language in
  `userInfo`; leave `object` nil so future sender-scoped observers keep
  working.
- AppLanguage uses process-scoped defaults under unit tests. Tests that verify
  language preference writes should inject isolated `UserDefaults` and
  `NotificationCenter` instances instead of mutating the shared app preference.
- Keep pure formatting/projection helpers in `Shared/` only when the extension also needs them.
- Use `LocalNotificationProjection` for notification title/body/thread/userInfo decisions.
- Use `LocalNotificationSuppressionPolicy` for foreground suppression decisions.
- Analytics export and diagnostic logging are device-wide runtime choices. The consent sheet never appears over Welcome and never gates Sign In or Sign Up; it is prompted once Chats is visible and other sheets have dismissed, on first launch and on existing installations alike. MDK owns the sole consent receipt; never use the legacy prompt-seen flag to suppress acceptance. Preserve existing choices; closing without a usage grant durably declines combined usage/diagnostics consent. Diagnostic-log consent stays independent. Never dismiss a failed save as confirmed. Privacy & Security owns the controls, log retention ("Keep Logs For"; a shorter period deletes logs, so confirm it) and clearing; Developer Tools inspects/exports logs and shows the active profile's audit delivery status, offering Resume Delivery only while MDK has paused delivery.
- A missing consent snapshot must show a retryable load state in Privacy & Security. `ChatsListView` owns the snapshot read and must reload when foreground runtime readiness changes, even if the runtime generation is unchanged: bootstrap's own refresh runs while the phase is still `.bootstrapping`, so it cannot see the runtime. Welcome must not read consent at all — a stuck `onboardingVisible` from a torn-down Welcome sheet would suppress the prompt forever.
- Audit-log settings hot-swap against the running Marmot runtime; do not restart the runtime for a settings toggle.
- Erase App Data removes every stored profile through MDK before closing the runtime. Acquire its `.marmot-runtime.lock` lease before removing remaining root contents, and never unlink or replace the lock inode. Preserve an unfinished-erasure marker for retry after interruption.
- Sign Out confirms a wipe by matching the displayed profile name exactly in the same sheet. Remaining signed-in profiles go to the profile chooser; with none remaining, return to Welcome.
- Audit (v5 OTLP logs) and OTLP metrics use separate bearer-token settings. The two write tokens are not interchangeable.
- Erasure recovery lives in a dedicated preferences suite outside the erased domains; clear its marker only after completion. Keep a recovery retry presented through runtime restart and failure handling.
- Block new avatar loads and writes during cache drains and throughout app-data erasure. Concurrent drains must await the same work before reopening the caches.
- After sign-out, clear profile projections when no signed-in profile remains and return to Welcome. Only surviving signed-in profiles enter the chooser; opening Settings after selection is an in-session hand-off, not a persisted navigation request.
- The audit endpoint and token, and the metrics endpoint and token, are each shared by every flavor; the flavor is reported through the `deploymentEnvironment` resource attribute. Native-push pubkeys are flavor-specific; the push relay hint is currently shared. See `Config/AGENTS.md`.
- Privacy/audit settings screens should load Marmot settings and audit-file details through off-main projection helpers, then render precomputed row strings from SwiftUI body.
- Normalize optional group metadata before handing it to Marmot. Group names and descriptions go through `ContentSanitizer`; blank descriptions pass `nil`, unnamed group creates use MarmotKit's empty-string sentinel, and blank renames are rejected.
- Sanitize peer-controlled group names with `ContentSanitizer.groupName` before storing or rendering timeline/system-event display strings, and use static `L10n.formatted` keys for dynamic text.
- Name Nostr accounts in ordinary UI through `IdentityPresentation` only. It
  prefers a sanitized nickname/known profile name, otherwise encodes a valid
  32-byte key to a lowercase bech32 npub, otherwise returns localized generic
  copy; raw hex is not a possible output, so a pre-hydration first frame cannot
  leak one. `IdentityFormatter.short` is for opaque non-identity values (group
  ids, MLS member ids, message ids, hashes, already-bech32 strings). An npub
  needed for copy/share/QR is optional: withhold the affordance rather than fall
  back to hex. The Settings "Public Key" section's labelled "Hex" row and
  developer diagnostics are the only exemptions.
- Use `L10n.plural` for dynamic counts and static `L10n.formatted` keys for formatted strings so the string catalog can carry plural variations and translations.
- Chat-list relative time labels must use localized duration/date formatters; do not hand-build minute/hour suffixes or date patterns. If `RelativeTime.short` receives an injected `now`, today/yesterday bucketing must compare against that value rather than the device wall clock.
- Route peer-controlled profile and group image URLs through `ContentSanitizer.imageURL`; it only allows HTTPS public hosts and rejects local/private IPv4/IPv6 hosts, loopback/unspecified/link-local forms, IPv4-mapped and IPv4-compatible IPv6 embeddings, and legacy IPv4 literal spellings.
- External markdown-link confirmations must render bounded, sanitized URL text and explicitly flag IDN/punycode hosts; do not show unbounded peer URL strings verbatim.
- Media attachment display IDs must include the owning message or timeline-row identity; do not key SwiftUI media views solely by the encrypted media reference.
- Timeline row geometry preferences must be keyed by `TimelineItem.rowFrameKey`/row identity, not `messageIdHex`, because pending, failed, and live stream rows can have empty message IDs.
- Malformed or unsupported media `imeta` fields must not hide kind-9 messages; degrade to chat text unless a valid encrypted-media reference is available, and keep optional fields such as `thumbhash` bounded and validated.
- Voice messages and voice drafts play only through `ConversationVoicePlaybackCoordinator`, so starting one stops the other. A screen that shows message bubbles puts its own in the environment; without it, Play does nothing.
- Fullscreen media galleries include image and video visual attachments. Reject non-visual initial items before presentation and surface undecodable image bytes as an explicit failure state rather than an idle spinner.
- Media downloads should pass through the conversation view model's in-flight store so duplicate thumbnail/gallery requests share one decrypt/download task.
- Conversation media record refreshes must keep the message-id map and normalized attachment lookup index in sync; download paths should not scan every media record to recover `sourceEpoch`.
- Draft photo attachment decoding, downsampling, JPEG encoding, and thumbnail generation should run off the MainActor; hop back to the UI actor only to append prepared drafts or surface errors.
- Chat-list subscription row bursts should be coalesced before publishing SwiftUI-observed arrays; keep durable row/item caches keyed by group id and update only affected avatar rows after backfill.
- Markdown display blocks are cacheable per message content and profile refresh generation; do not call `MarkdownMessageBuilder.displayBlocks` directly from bubble body paths.
- Markdown timestamps are formatted at build time, never persisted. Rows that render one also key on `MarkdownTimestampRenderClock.generation` (locale, time zone, language, clock, resume); rows without one must not rebuild. Visible `relative` timestamps refresh through the conversation's single `RelativeTimestampRefreshScheduler` task only while on screen and active. Previews, reply quotes and notifications are not refreshed, so they render `relative` as absolute text.
- Markdown preview/plain-text walkers must budget table rows and cells, including empty cells, so hostile ASTs cannot bypass node limits.
- Developer-mode Chat Debug Mode may show non-chat MLS events (reactions, deletes, edits, agent and unknown kinds) with debug styling in the conversation timeline. MDK 0.19.0 retired the QUIC agent text stream; agent replies are ordinary durable messages, so don't rebuild a live-preview path.
- Build user-visible date formats from localized templates rather than raw `DateFormatter.dateFormat` patterns.
- When a sheet folds typed pending input into a submit action, abort on invalid pending input before clearing validation errors or starting async work.
- Recipient-staging sheets should parse with `AddMembersPresentation`, normalize through Marmot to `MemberRefFfi`, and deduplicate staged recipients by `accountIdHex` rather than raw input text.
- Do not use `abs` on wrapped or peer-influenced integer hashes; use magnitude or unsigned modulo helpers that are safe for `Int.min`.
- Import identity flows should consume and clear pasted nsec state before awaiting Marmot, while still clearing matching pasteboard contents on every outcome.
- Profile edits must normalize and length-bound outgoing kind:0 metadata before publishing: display names and about text go through `ContentSanitizer`, picture drafts must validate as public HTTPS image URLs (blank clears the field), and NIP-05 drafts must validate as address-shaped values before async publish starts. Neither banner nor lud16 is editable in the profile form; both are carried forward verbatim from the existing metadata on republish (so a kind:0 replacement never blanks them) and neither is validated, because the form offers no way to fix a value the sanitizer would reject. The avatar is changed only through the sign-up-style Add/Change Photo menu, which uploads and normalizes the resulting URL. (`ContentSanitizer.imageURL` still gates picture URLs everywhere an image is *displayed* — that is a separate, display-side rule that stays.)
- Pasted, scanned, and deep-linked profile references must reject overlong bech32 inputs before lowercasing, URL parsing, checksum verification, or TLV conversion.
- Profile references from QR scans, deep links, and pasted input must be validated before routing or staging: `npub` and `nprofile` need valid bech32 checksums, and hex public keys should be normalized to lowercase.
- A conversation shows MDK's window in the window's order: don't sort its rows or merge pages in the app. Rows MDK doesn't have yet, such as a send still being staged, follow it.
- Profile refresh queue drains must leave queued IDs intact when `canRefreshProfiles` is false, then re-arm when foreground/runtime state allows refresh again.
- When synthesizing timeline rows from protocol records, carry the source record timestamp when one is available. If a group-state snapshot has no source timestamp, refresh/read Marmot's durable kind-1210 timeline rows instead of stamping a local row with the client wall clock; wall clock is only for genuinely local UI/debug rows.
- Conversation timeline sync Marmot reads, including pagination, media listing, read-state initialization, and read marking, should go through `MarmotClient` async wrappers so generated synchronous FFI does not block the MainActor. Coalesce row-appearance read marks before flushing them to Marmot.
- For SwiftUI scroll timing, prefer cancellable main-actor tasks and layout-driven callbacks over `DispatchQueue.main` hop chains.
- Conversation bottom-follow requests, including the scroll-to-bottom button, should route through the timeline scroll coordinator instead of calling `scrollToBottom` directly from SwiftUI event handlers.
- Keep comments short and only where they explain a non-obvious constraint.

## Tests

- Locally and in `Full CI` (`.github/workflows/ios-ci.yml`), `just test`
  (`scripts/test.sh`) runs the whole suite (the Staging scheme's test target).
  During local iteration, run targeted + dependent suites with `just test-only`
  (it prepends `whitenoise-iosTests/` automatically and fails loudly if the
  filter matches 0 tests):

  ```sh
  just test-only AppContainerConfigTests AppLockTests
  just test-only 'AppContainerConfigTests/someTestName()'
  ```

  Expand from your direct unit tests to dependent suites based on change blast
  radius, then run full `just precommit` before opening or merging a PR:

  | Changed area | Direct & dependent suites to run during iteration |
  | --- | --- |
  | `Core/` (AppState, MarmotClient, runtime lifecycle, notifications) | Direct `*Tests` + `AppStateBootstrapTests`, `AppStateGateTests`, `AppStatePhaseRoutingTests`, `RuntimeOwnershipTests`, `NotificationSubscriptionRetryTests` |
  | `Chats/` (chat list, previews, search, bulk leave, viewport) | Direct `*Tests` + `ChatListSearchTests`, `ChatListSelectionTests`, `ChatListViewportTests`, `ChatListPreviewCacheTests`, `ChatListDraftHandoffTests` |
  | `Conversation/` (timeline, composer, drafts, reactions, polls, search, media) | Direct `*Tests` + `ConversationTimelineProjectionTests`, `ConversationWindowBindingTests`, `ConversationDraftStoreTests`, `ConversationSearchEngineTests`, `PollPresentationTests`, `CustomEmojiResolverTests`, `StickerAssetStoreTests` |
  | `Group/` (invites, member outcomes, advisories, retention, moderation) | Direct `*Tests` + `GroupChangeAdvisoryTests`, `GroupChangeNoticeTests`, `GroupManagementPresentationTests`, `GroupMemberOutcomePresentationTests`, `ModerationReportTests` |
  | `Conversation/` media, attachments, handoff, caches | Direct `*Tests` + `AttachmentHandoffTests`, `AttachmentPolicyBridgeTests`, `AttachmentPolicyBridgeWiringTests`, `ConversationMediaPrefetcherTests` |
  | `Onboarding/` & `Profile/` | Direct `*Tests` + `AccountSetupTests`, `AccountSetupRuntimeTests`, `AccountSetupRelayRepairTests`, `ProfileEditSaveTests`, `ProfileReferenceResolutionTests` |
  | `Devices/` & `Settings/` | Direct `*Tests` + `DeviceLinkStoreTests`, `DeviceLinkPresentationTests`, `DeviceSettingsFlowTests`, `RelaySettingsTests`, `SettingsModelDeinitializationTests` |
  | `Shared/` & `NotificationServiceExtension/` | Direct `*Tests` + `AppContainerConfigTests`, `NotificationServiceProjectionTests`, `NotificationServiceWakeCoordinatorTests`, `NotificationPresentationTests`, `LocalNotificationSuppressionPolicyTests` |
  | `Shared/Localizable.xcstrings`, `Config/`, `scripts/`, `Packages/MarmotKit/` | `just checks` (`scripts/lint.sh`, `check-marmotkit-bindings.py`, `check-marmotkit-channel.sh`, `scripts/tests`) + affected feature suites |

- Tests that open or start a Marmot runtime take
  `.marmotRuntimeConcurrencyLimit`; never combine it with `.timeLimit`, which
  would count time queued behind the gate.
- The gate allows `max(1, cores/4)` runtimes. CI pins
  `TEST_RUNNER_WN_TEST_GATE_CORES=3` in `ios-ci.yml`, so it runs 1 permit on
  any runner. Locally, `scripts/test.sh` injects a simulator-only `mlock`/`munlock`
  interposer (`WN_TEST_FAST_SYSCALLS=1`) and runs 8 permits (`TEST_RUNNER_WN_TEST_GATE_CORES=32`),
  or 2 permits (`8`) with `WN_TEST_FAST_SYSCALLS=0`. To reproduce CI's exact
  single-permit, non-interposed behavior locally, set both
  `WN_TEST_FAST_SYSCALLS=0` and `TEST_RUNNER_WN_TEST_GATE_CORES=3`. It
  changes only the permit count, not the CPUs the simulator gets.
- On CI, `scripts/test.sh` boots the simulator after the build instead of
  alongside it; the comment there says why, and the measurements are in #1378.
- Open runtimes with `withTestClient`, `OwnedTestClient` (stored fixtures) or
  `TestRuntimeScope.own` under `.closesTestRuntimes`; reopen a root with
  `closing`. Never leave a `MarmotClient.testClient()` unclosed. SwiftLint's
  `no_unowned_test_client` rule enforces this outside `TestSupport/`.
- Wait with `TestLatch`/`eventually`/`settleLayout` or a layout callback,
  never a fixed sleep; only the `TestSupport/` helpers may sleep. SwiftLint's
  `no_test_sleep` rule enforces this; a deliberate sleep that is not a wait
  needs `// swiftlint:disable:next no_test_sleep` with the reason above it.
  Host views through `withHostedWindow`.
- Use `.timeLimit` only to end a hang, and give it five minutes. In a complete
  run it also counts the time a test waits for a free thread or the main
  actor, which on CI can be more than two minutes, and a default wait of 120
  seconds should still be able to fail first. When one limit is exceeded,
  Xcode ends the test process with all tests still in it.
- Don't add test-only hooks to app code: no `…ForTesting` members, and no
  `#if DEBUG` blocks that exist only so tests can pause, replace or inspect
  something. Take the dependency as an init parameter with the production
  default and inject a test double from the test. SwiftUI previews and
  intentional debug/release build flags are fine. SwiftLint's
  `no_test_hook_in_app_code` rule enforces this in `whitenoise-ios/`,
  `Shared/` and `NotificationServiceExtension/`; a deliberate exception
  needs `// swiftlint:disable:next no_test_hook_in_app_code` with the reason
  above it, on every line the rule flags. The rule's limits, and the
  policy's documented exceptions:
  - It catches only names containing `ForTesting` or starting with
    `forTesting`. Review covers the rest.
  - Files that still have hooks start with
    `// swiftlint:disable no_test_hook_in_app_code`, so a new hook in one
    of them passes. Never add that directive to another file; a hook that
    moves to a new file takes `disable:next` on each flagged line. When
    you change a hook or the code it serves, replace that hook with an
    injected dependency, and remove the directive once its last hook is
    gone (`superfluous_disable_command` fails the lint job otherwise).
  - A documented exception to this policy: `AppLanguage`'s
    `testCurrentOverride` (a DEBUG-only task-local language override) and
    `testDefaults` (a process-scoped preference suite, separate from the
    real App Group, used in unit-test processes) stay. The lint rule
    doesn't match these names, so they carry no directive. The default
    `L10n` entry points and `AppLanguage.currentLocale` defaults read the
    process-wide language, so injecting it would thread a language through
    all presentation code (#1241, item 3). Set a test's language with
    `withAppLanguage(_:perform:)` (TestSupport), or
    `AppLanguage.$testCurrentOverride.withValue` in async code; tests of
    preference writes still inject their own `UserDefaults` and
    `NotificationCenter` (see Code Style). Don't add other seams like them.
  - A second documented exception: `RuntimeLifecycle`'s pause points
    `afterBootstrapRuntimeStartForTesting` and
    `afterForegroundRuntimeCreatedForTesting`, and its
    `backgroundSuspensionWaitForTesting` observer, stay. They sit inside the
    launch, suspend and resume sequence, and the maintainers judged
    refactoring that sequence to inject them riskier than keeping them
    (#1241, item 19), so they are exempt from the replace-on-change rule
    above. Don't add more hooks there; lifecycle tests await the
    tasks `startRuntimeSuspension()` and `startForegroundActivation()` return
    and wait on observable state or injected calls.
  - A third documented exception: `AppState`'s
    `afterAccountExitClientCapturedForTesting`,
    `beforeUnreadSummaryRefreshForTesting` and
    `hasPendingUnreadSummaryRefreshForTesting` stay (#1241, item 21). The
    first pauses sign-out and the shared wipe (Sign Out & Wipe and removing
    an unlinked profile), each in its own copy of the push cleanup, after
    they read the native-push setting and before they cancel the
    registration task. An injected settings read could stand in for
    it; the maintainers preferred the explicit pause. The second holds a
    badge refresh before its client guard and account-attention early
    return, which no injected read would reach. The third shows that
    suspension took over the scheduled badge-refresh task, which nothing
    else exposes. The maintainers agreed to keep all three, so they are
    exempt from the replace-on-change rule above. Don't add more hooks
    there.
- No source-text assertions (see Architecture).
- Test the app's decisions, not other code. Most suites the audit deleted
  broke one of these rules:
  - Don't test MarmotKit through one-line `MarmotClient` pass-throughs or
    version-adoption smoke tests; MDK's behaviour belongs in MDK's tests.
  - Don't pin literals: no `constant == literal`, memberwise-init or
    synthesized-`Equatable` round-trips, or layout numbers restated from the
    code. Assert relations and invariants ("fits", "doesn't grow",
    "at least 44 pt").
  - Search for an existing suite before adding one and extend it; name the
    file after its suite. One behaviour, one owner.
  - Build records with the shared fixtures (`hex`, `timelineRecord`,
    `chatListRow`, `group`, `message`, … in `TestSupport/`); don't add
    private copies. Build `AppState` with `AppState.test()`, never
    `AppState(client:)`, and never touch `UserDefaults.standard` or other
    process-wide state.
  - When a decision only runs inside a view, a runtime or an async path,
    extract a small pure helper and test that instead of hosting a window
    or starting a runtime.
  - Add catalog, manifest and config checks as scripts in the lint job, not
    unit tests.
  - Keep waits loud: a timed-out wait must still fail the test. If you
    catch it (`try? await eventually`), assert the condition right after;
    never write a helper that returns quietly on timeout. Keep the default
    timeout unless a test has a reason.
- The October 2026 test audit (per-suite ledger, verdicts, measurement,
  mutation-probe and guardrail scripts) is archived on tag
  `test-audit-2026-10`; see #1202.

## Validation

Use the smallest test set that covers your change, then broaden when lifecycle, notification, or binding behavior changes.

The unit-test host shows no content and never bootstraps the production Marmot runtime: `whitenoise_iosApp` gates its window content on `ProcessEnvironment.isUnitTestHost()`. Add an opt-in only when a real launch-path test needs one.

Useful commands:

```sh
scripts/test.sh     # the whole suite on the Staging scheme, as CI runs it
```

```sh
xcodebuild test \
  -project whitenoise-ios.xcodeproj \
  -scheme "Whitenoise (Production)" \
  -destination 'platform=iOS Simulator,name=iPhone Air'
```

```sh
xcodebuild build \
  -project whitenoise-ios.xcodeproj \
  -scheme "Whitenoise (Production)" \
  -configuration Release-Production \
  -destination 'generic/platform=iOS'
```

```sh
git diff --check
```

For TestFlight-facing changes, also walk the relevant items in `docs/manual-tests.md`.

Keep permission descriptions aligned with the active APIs and translate them in
`whitenoise-ios/InfoPlist.xcstrings`. Run `scripts/check-privacy-release-config.py`
against both Release app bundles. See `docs/app-store-permissions.md` for host
privacy manifests and the separate native SDK/export/App Store Connect checks.

## Git Hygiene

The worktree may contain user edits. Do not revert changes you did not make. If a generated file changes, confirm whether it came from a published MarmotKit release installed by `scripts/sync-bindings.sh` before touching it.

Commit related work as one clear checkpoint when asked. Leave unrelated cleanup for a separate commit.

## Release Versioning and Tags

- Follow `docs/releases.md` and `docs/release-flow.md` for every release version/build bump.
- Never commit version bumps, build-number bumps, or release changelogs on `develop`.
- Keep app and notification extension `MARKETING_VERSION` (CalVer `YYYY.MM.DD`) and `CURRENT_PROJECT_VERSION` aligned in `Release-Production` and `Release-Staging`, and increment `CURRENT_PROJECT_VERSION` for each TestFlight upload on `master`.
- Tag `origin/master` with `just tag-release` **after** internal Production TestFlight soak passes (never tag before soak, because pushing `v*` triggers App Store promotion and GitHub Release creation).
- Use `v<MARKETING_VERSION>` for the first release of a marketing version, or `v<MARKETING_VERSION>-build.<CURRENT_PROJECT_VERSION>` for a same-day rebuild before App Store release. Never move or overwrite a published tag.
- Keep `CLAUDE.md` as a symlink to this canonical file.
