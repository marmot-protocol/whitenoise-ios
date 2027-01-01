# Pull request triage

This repository's rules for the
[`pr-triage`](https://github.com/erskingardner/agent-tools/tree/master/skills/pr-triage) skill.

## Decided before

What we do not want, or want in one certain way, and why. A rule covers what it names and no more. If you
know a reason that the decision did not consider, say so on the pull request or on an issue.

- **No Android patterns.** We use the standard interactions of the platform. Message selection starts
  from the long-press menu, not from an overflow menu (#1040, #1483). A tap on the status bar or the
  tab scrolls to the top, not a floating button (#805, #1487).
- **Search across all chats waits for MDK.** It needs an index and a search API there first, so the app
  does not page back through every chat to look for a match (#1523, marmot-protocol/mdk#1363,
  marmot-protocol/mdk#2129). Search inside one chat does not have to wait.
- **The account and chat state that #1568 lists belongs in MDK**, not in a new store of this app: the
  notification mode of a chat, nicknames, hidden messages, quick reactions, chat folders and a few more.
  Then all White Noise apps share it (marmot-protocol/whitenoise-mac#1359). The stores that the app
  already has stay until each one has moved.
- **Nothing in an invitation loads by itself before it is accepted**, whatever the auto-download
  settings say: no media, no avatar, no group image. A download would show a stranger the IP address and
  hand their file to the image decoders. A tap loads it (#1513).
- **No automatic request for a bare domain** (`example.com`) that somebody types to find a person. In a
  private messenger, a name with a dot or a half-typed word must not go to an unknown server. How the
  apps offer such a look-up on request is still open (marmot-protocol/whitenoise-mac#1396).
- **No `UIBackgroundModes: audio` for Read Aloud yet.** Keep Read Aloud in the foreground while #1535
  and #757 stay on the backlog, to avoid adding App Store Review Guideline 2.5.4 justification and
  ongoing background audio-session maintenance (#1793, #1535, #757).
- **No iOS-local unread-count cache for cross-launch badge fallback.** Per-account last-known unread
  totals belong in MDK rather than `UserDefaults`, so the app and notification extension share one
  encrypted source of truth and avoid clearing the badge to zero while a secondary profile is
  unreadable (#1796, #1759).

## Needs a maintainer's decision

- Backups of the chat history (#1532). The Android app must not upload them to Blossom servers until
  there is a better design (marmot-protocol/whitenoise-android#6247).
- A thread view, or replies more than one level deep. Today, a message from an app with threads is shown
  as an ordinary reply (#1371), and marmot-protocol/mdk#2787 is an open request.
- A new store in this app for account or chat state that #1568 does not list.

## Automated pull requests

- `automation/marmotkit-rc` ("Pin MarmotKit …"): the
  [`bump-marmotkit`](https://github.com/erskingardner/agent-tools/tree/master/skills/bump-marmotkit)
  skill looks after it. Only report its state.

## Checks

- Green does not mean tested: pull requests into `develop` only get static checks, and the tests run
  after the merge ([CONTRIBUTING.md](../CONTRIBUTING.md)). If a change to code, tests or the build does
  not say how `just precommit` went, ask.
