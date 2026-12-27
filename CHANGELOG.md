# Changelog

All notable changes to White Noise iOS are tracked here.

Format:

- Entries are grouped under `Unreleased` first, then by commit date until the
  repo starts tagging releases.
- Each section uses `Added`, `Changed`, `Fixed`, `Security`, and `Internal`
  where useful.
- This file was initially backfilled from the git log, so older entries are
  intentionally summarized rather than exhaustive.

## Unreleased

## 2026.12.28

### Added

- Browse files and media across all chats, with paginated Shared Media links and improved attachment and link search.
- Per-account relay health diagnostics, NIP-11 relay capability warnings, snoozable warnings, and one-tap relay list repair in Settings.
- Inline custom emoji previews in the message composer.
- Send text messages while a photo or attachment is still uploading.
- Highlight and copy `ws://` and `wss://` relay links in chat messages.
- Official badge for White Noise and White Noise Support accounts.

### Changed

- Upgraded MarmotKit to Stable `0.25.0` (from `0.24.0`), adding NIP-11 relay capability checks and repair, per-chat notification mode support, warmer publish relay connections, media upload retries, faster conversation loading and local audit storage, and improved push gossip resilience.
- Improved scrolling, message rendering, and conversation reopening responsiveness by reusing bubble measurements, Markdown projections, cached link previews, shared avatar/emoji reads, and single-message timeline updates, and skipping full resume work after brief interruptions.
- Allowed deleting solo groups directly from Group Info, added confirmation before removing a sticker pack, and clarified that offline recipients can miss disappearing messages.
- Tightened Lockdown Mode and media safety by removing HEIC/HEIF from automatic decoding and skipping in-process PDF previews under Lockdown Mode.

### Fixed

- Kept the timeline anchored on the newest message when chats are slow or after sending from the `+` menu, preserved scroll position while reloading messages, and loaded older history reliably when recent messages are hidden or MDK is busy.
- Improved push notification reliability across reconnects, reversible sign-out, onboarding defaults, inactive scenes, and extension database contention.
- Kept in-progress voice recordings safe when iOS interrupts or cancels a touch, and preserved unsent notification replies, in-flight sends across reconnects, and draft attachments by ID.
- Kept message delivery status aligned with MDK, surfaced unrecoverable chat repair prompts, and showed send and retry errors in populated chats.
- Fixed avatar and group picture loading across Forward, Groups in Common, New Chat, and two-person groups, plus tap-to-load reveal for policy-held avatars.
- Removed decrypted media when messages or chats are deleted, cleared all local state when removing a profile, timed App Lock with a continuous clock, and fixed filled button contrast in dark mode and code block copy visibility.

## 2026.12.18

### Added

- Post-quantum readiness, key package slots, chat encryption status, and unified encryption copy.
- Lockdown Mode and additional untrusted message content hardening.
- Double-tap to react with a configurable default emoji.
- Unread mention jump chip in conversations.
- In-app Markdown attachment reader.
- Automatic sequential playback for consecutive voice notes and reviewing locked voice notes before sending.
- Sharing Nostr user profile cards in chat and rendering contact details in received vCard message bubbles.
- Pasting file attachments directly into the conversation composer.
- Custom closing durations in the poll composer.
- Selecting a member or admin role when inviting people to a group.
- Typed shared-media counts in chat info, hiding empty sections.

### Changed

- Upgraded MarmotKit to Stable `0.24.0` (from `0.23.0`), adopting post-quantum and multi-device APIs and accepting stripped outbound image digests.
- Unified automatic media loading scopes, added avatar tap-to-load, and reorganized settings.
- Improved scrolling, search, and composer responsiveness by reusing chat rows, previews, unread labels, composer measurements, mention candidates, picker resources, recipient search results, and shared formatters, scoping profile observation, and streamlining text scanning.

### Fixed

- Avoided a Swift 6.4.2 compiler crash in `NativeAvatarBubble.load`.
- Recovered from stale draft revisions and kept conflict recovery usable.
- Stopped parsing received video containers with AVFoundation before tap.
- Required a confirmed "with me" answer before showing the device-link emoji.
- Cleared delivered notifications when this device is unlinked.
- Separated profile completeness from freshness to recover missing and stale avatars.
- Enabled Chat Info and detail navigation in iPad split view.
- Addressed the selected agent for slash commands in multi-agent chats.
- Added Liquid Glass chrome to the agent activity bar and warning banner.
- Coordinated pending chat push navigation with modal dismissal and guarded bar visibility.
- Kept the Add Profile sheet at full height, labeled the two-profile switch row "Switch Profile", and made enabled switches distinct from off tracks in dark mode.
- Made `ManageStorageModel` live dependencies `nonisolated`.

## 2026.12.09

### Added

- iPad split-view layout for browsing chats alongside open conversations.
- Full Marmot agents-in-chats protocol parity (`v0.1.0-rc.2`) with interactive agent session controls, prompts, and timeline hydration.
- Copy group member lists as CSV in Developer Tools.

### Changed

- Upgraded MarmotKit to Stable `0.23.0` (from `0.22.0`), including fixes for large-group reconnect storms, background convergence CPU spins, transient storage errors during live receive, external ratchet-tree invites, and NIP-13 proof-of-work support on outbound Welcomes.
- Tapping Sign In or Sign Up on the Welcome screen now accepts terms directly.
- Improved open-conversation responsiveness by keeping lifecycle reads out of view evaluation.

### Fixed

- Kept message actions available while reconnecting.
- Stopped auto-presenting incoming device link approval sheets over the current screen.
- Made disappearing-message controls visibly read-only for non-admins.
- Made both participants admins when starting a separate direct chat.
- Showed the latest system message as the chat-list preview and localized group disbanded and other system messages.
- Cleared manual unread reminders when opening a chat and preserved cleared state across local item rebuilds.
- Showed member names instead of `npub`s for mentions in notifications.

## 2026.12.06

### Added

- Play animated WebP attachments in message bubbles and the media viewer.
- Tap a reaction to see who reacted; touch and hold to open the reaction picker.
- Show a passphrase strength meter when exporting a key, and require at least 12 characters.

### Changed

- Upgraded MarmotKit to Stable `0.22.0` (from `0.21.0`), including smaller per-recipient Welcome messages, notifications for messages that arrived before their push, withheld notifications for messages deleted or expired before display, sends no longer held up by other groups' subscription repairs, and shorter catch-up work slices.

### Fixed

- Explain what to do in a group where you are the only member, instead of asking you to promote another admin.
- Turning on linked devices for a chat now shows as pending until the change is confirmed.
- Kept native push notifications off when they are turned off while being restored.

## 2026.12.04

### Added

- Offer White Noise in the iOS share sheet for sendable files.

### Changed

- Upgraded MarmotKit to Stable `0.21.0` (from `0.20.0`), including durable slow-group recovery route pacing, NIP-77 recheck storm fixes, stalled-relay member lookup fixes, Blossom upload token preflight, and Welcome send/size-check performance improvements.

### Fixed

- Prevented duplicate attachments and sends across draft restore, media retry, and timeline binding.
- Fixed Swift concurrency isolation for AVFoundation media objects and main-actor default arguments.

## 2026.12.01

### Added

- AI agent chats with interactive session controls, slash commands, approval/question prompts, and subagent thread views.
- Multi-device readiness UI, in-chat linked-devices prompts, and post-link chat sync status banners.
- Save gallery images and videos directly to the Photos library.
- Retry failed media sends from their staged bytes without re-picking attachments.
- Profile name setup prompt when signing in with an `nsec` that has no published profile.

### Changed

- Upgraded MarmotKit to Stable `0.20.0` (from `0.19.0`).

### Fixed

- Kept filled button labels legible in dark mode across controls.
- Kept the 7-emoji device-linking verification grid formatted 4 over 3 across all screen sizes and Dynamic Type settings, and stacked the "More info" action cleanly under the post-link banner.
- Prevented chats from hanging on the opening spinner or landing past the end of the timeline.
- Restored large video drafts without creating a second copy and cancelled in-flight copies when leaving a chat.
- Showed clear free-space guidance when saving media fails because Photos storage is full.
- Showed each undelivered group change notice before acknowledging it.
- Kept joined emoji sequences intact in chat list previews and kept message reactions anchored as the picker opens.
- Deduplicated message edit history versions before numbering.
- Scoped attachment policy bridges to their runtime owners and fixed concurrency isolation in link preview waiters and the notification extension wake queue.

## 2026-07-08

### Fixed

- Kept identity creation on the Marmot engine path for default pseudonyms and
  added coverage for the generated two-word profile.
- Refreshed group system row projections when the app language changes.
- Scoped stream fallback preview teardown.
- Cached group system row projection work.
- Bounded and consolidated timeline projection work across reply ordering,
  system rows, reactions, live streams, pagination, and update application.
- Sealed media export and recording lifecycle behavior.
- Hardened media downloads, media parsing, filenames, preview caching, and
  local playback/export paths.
- Vendored Marmot runtime support for preserving unrecognized profile metadata.
- Hardened profile references, relay hints, deep links, display normalization,
  and peer-controlled profile fields.
- Unified notification presentation policy and hardened notification lifecycle
  coordination.
- Kept left groups as inactive local history with explicit local delete.
- Blocked self and existing recipients while staging new chat members.
- Rendered unread mention badges in the chat list.
- Kept chat-list projections live and fresh after subscription failures,
  profile refreshes, archive transitions, and group-detail refreshes.
- Serialized conversation read-mark flushing.
- Preserved profile drafts and profile queue task ownership.

## 2026-07-07

### Changed

- Dropped the PR coverage regression gate from CI.

### Fixed

- Discarded stale settings reloads and queued rapid relay swipe deletes.
- Guarded async settings and group mutations against duplicate in-flight work.
- Localized presentation count labels for unread badges, gallery page counts,
  and relative time.
- Centralized safe audio duration labels and hardened toast duration conversion.
- Kept runtime warmup active through foreground catch-up.
- Guarded suspended runtime read paths.
- Kept background tasks alive through runtime suspension.
- Shut down the stored runtime during suspension instead of rebuilding it.
- Serialized foreground runtime resume.
- Tailored inactive chat-list swipe actions to membership state.
- Restored profile picture URL editing.
- Kept the member-picker QR scanner open across sheet re-renders.
- Limited media type length.

## 2026-07-06

### Changed

- Migrated iOS to MDK bindings and Marmot links.
- Bumped the build number.
- Lowercased the telemetry tenant name.

## 2026-07-03

### Added

- Added a CI coverage step.

### Changed

- Removed Python use from the simulator picker script.

### Fixed

- Sanitized editable relay rows.
- Fixed stale localized titles after changing language.

## 2026-07-02

### Changed

- Removed source-scraping tests and replaced them with behavior-oriented
  coverage where possible.

## 2026-07-01

### Added

- Autodetected and staged valid npub references when adding members.

### Fixed

- Improved reaction toggle performance.
- Loaded current account metadata in settings.
- Restored unread count badges in the accounts view.

## 2026-06-30

### Changed

- Reworked settings navigation and surfaced the edit-profile option.
- Strengthened agent guidance against source-text assertions in tests.

## 2026-06-29

### Changed

- Swapped the splash and welcome surfaces to the White Noise icon.
- Updated versions and Marmot bindings.

## 2026-06-27

### Changed

- Updated Marmot and enabled full data mode for logs.

## 2026-06-26

### Added

- Added CI test workflow support.
- Set flavor-specific display names and native push public keys.

### Fixed

- Re-armed bootstrap background suspension.
- Avoided duplicate media cache probes.
- Preserved confirmed sends during window refresh.
- Guarded concurrent account activation.
- Leased composer draft playback sessions.
- Guarded group archive actions.
- Localized group notification previews.
- Guarded non-finite audio duration labels.
- Guarded duplicate identity imports and identity creation reentry.
- Sanitized decoded IDN host display.
- Guarded profile publish reentry.
- Evicted departed account profile projections.
- Bounded stream debug timeline rows.

## 2026-06-25

### Added

- Added SwiftLint and lint CI wiring.

### Changed

- Cleaned up White Noise iOS schemes.
- Set up flavors and White Noise icons.

### Fixed

- Removed left chat rows after swipe leave.

## 2026-06-24

### Changed

- Extracted `RuntimeLifecycle` from `AppState`.
- Extracted `NotificationCoordinator` from `AppState`.
- Locked raw Marmot access behind `MarmotClient`.
- Extracted shared recipient staging helpers.
- Pinned timeline projection cache boundaries.

### Fixed

- Gated sensitive clipboard clearing on real paste change counts.
- Cached failed remote avatar loads.
- Prevented stale notification settings reloads.
- Guarded group image web searches.
- Downloaded remote images via chunked `URLSessionDataDelegate`.
- Cached resolved group display names.
- Bounded reply preview media parsing.
- Guarded profile-message group creation against duplicate work.
- Memoized notification-service settings reads.
- Stabilized timeline row identity for confirmed records.
- Serialized notification settings actions.

### Security

- Hardened pasteboard handling so typed or unrelated clipboard contents are not
  wiped after nsec import flows.

## 2026-06-23

### Added

- Added the thin-shell refactor plan for pushing projections into Rust and
  decomposing app state.

### Changed

- Refreshed MarmotKit bindings.
- Bumped version metadata.

### Fixed

- Included videos in fullscreen media galleries.
- Bounded peer-controlled profile image URL display.
- Recomputed only changed reaction targets.
- Pruned chat-list enrichment caches on snapshot replacement.
- Sanitized transcript export group names.
- Made chat destination lookup O(1).

## 2026-06-22

### Changed

- Refreshed MarmotKit and improved chat loading.
- Prevented runtime reopen during background suspension.

### Fixed

- Added `Copy npub` to group member contextual menus.
- Used stable per-position identity for sanitized relay rows.
- Gated settings reads during runtime suspension.
- Sanitized published relay lists in relay settings.
- Cleared profile projection cache on sign-out.
- Kept non-previewable message kinds out of chat-list preview bodies.

## 2026-06-21

### Added

- Added chat-list DM titles and identity key export UI.
- Adopted MarmotKit v0.2.0 account and push lifecycle APIs.

### Fixed

- Charged avatar cache entries by decoded bitmap cost.
- Ran decrypted-media cache I/O and eviction off the MainActor.
- Validated HTTP 2xx status for remote image fetches.
- Pruned optimistic reaction removals after confirmed un-react.
- Bounded profile projection load-version bookkeeping.
- Made native push runtime rebuild best-effort.
- Cached media attachment projections.
- Reconciled failed optimistic outgoing echoes.
- Sanitized image-search result titles.
- Avoided repeated image alt length scans.

## 2026-06-20

### Changed

- Bumped version to 2026.6.20.
- Switched chat-list unread state to Marmot account unread summaries.
- Disabled the composer for inactive groups.

### Fixed

- Cancelled received-audio load and playback tasks on view disappearance.
- Fixed build warnings and confirmation dialogs.
- Improved slow first chat-open after foreground resume.
- Released onboarding-phase runtimes on background suspension.
- Configured audio sessions for video attachment playback.
- Stripped residual invisible format characters from relay and URL display.
- Offloaded profile reference resolution.
- Rejected SIIT and NAT64 profile image hosts.

## 2026-06-19

### Changed

- Refreshed Marmot bindings.

### Fixed

- Cached profile QR image rendering.
- Fixed chat media bottom anchoring.
- Offloaded account relay-list FFI in profile paths.
- Bounded conversation read-mark deduplication.
- Offloaded chat-list and relay-list reads.
- Closed push re-registration windows during sign-out teardown.
- Blocked IPv6 multicast, 6to4, Teredo, and other reserved hosts in SSRF
  allowlists.
- Let remove-image bypass draft validation.
- Avoided regex recompilation in message semantics.
- Guarded transcript export pagination cursor progress.
- Offloaded chat-list subscription snapshots.
- Capped notification-service additional presentations.
- Prepared received-audio playback off the MainActor.
- Reduced media grid clipping work.
- Used durable system event timeline timestamps.
- Removed dead profile edit success state.
- Cached chat-list preview text.
- Preserved paginated timeline history on live updates.
- Reset notification retry backoff on subscribe.
- Rolled back native push default-enable failures.

## 2026-06-18

### Fixed

- Avoided stream bubble timeline scans.
- Sanitized peer-controlled agent timeline text.
- Precomputed lowercased mention-filter fields.
- Sanitized group relay rows against bidi and zero-width spoofing.
- Bounded punycode host decode cost in link confirmations.
- Budgeted markdown table display cells.
- Capped profile reference parsing before URL fallback.
- Showed unclassified key packages.
- Bounded decrypted media caches.
- Disambiguated media and text pending bubbles in the reconciler.
- Rejected SVG and non-image bytes in media thumbnail decoding.
- Offloaded live subscription snapshots.
- Capped DuckDuckGo image-search results.
- Blocked CG-NAT and other reserved IPv4 ranges in SSRF allowlists.
- Capped remote image fetch response bytes.
- Parsed markdown off the MainActor in send paths.

## 2026-06-17

### Fixed

- Threaded display scale and geometry into message-media thumbnail loaders.
- Read display scale from environment in remote group thumbnails.
- Clamped relay-influenced size and timestamp values in key-package rows.
- Configured voice playback audio sessions.
- Preserved just-sent media when upload returned no message id.
- Guarded punycode code-point accumulation against overflow.
- Skipped re-scanning finalized stream anchors on each page.
- Drained prior native-push tasks before rescheduling sync.
- Normalized staged recipients off the MainActor.
- Charged markdown node budget per list item.
- Stopped background suspend racing foreground resume into stuck suspension.
- Removed dead incremental timeline-update paths.
- Decoded fullscreen images off-main, bounded, and only once.
- Cleared stream watch task entries when watches end naturally.
- Normalized uppercase npub member references.
- Guarded notification presentation during suspension.
- Bounded message media thumbnail decoding.
- Rejected numeric profile address domains.
