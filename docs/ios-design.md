# iOS design guidance

Use this guide for focused UI and UX improvements to White Noise.
[AGENTS.md](../AGENTS.md) remains authoritative for architecture, security,
localization, lifecycle, and validation. The user is the final visual and product
acceptance authority.

## How to use the rules

Each rule has a fixed code, such as C05 or E03. Use it in issues, reviews, and pull
requests. A new rule takes the next free number in its section; a code is never
reused.

| Codes | Section |
| --- | --- |
| A01–A05 | [Start with the existing app](#start-with-the-existing-app) |
| N01–N09 | [Choose the native pattern](#choose-the-native-pattern) |
| C01–C18 | [Shared control styling](#shared-control-styling) |
| K01–K04 | [Keyboard and focus](#keyboard-and-focus) |
| L01–L09 | [iPad and regular width](#ipad-and-regular-width) |
| T01–T47 | [Chats and messages](#chats-and-messages) |
| P01–P12 | [People and groups](#people-and-groups) |
| S01–S12 | [Settings](#settings) |
| W01–W10 | [Write for the person using the app](#write-for-the-person-using-the-app) |
| E01–E11 | [Feedback and errors](#feedback-and-errors) |
| R01–R08 | [Review the running experience](#review-the-running-experience) |

**Design decisions.** Where the designer has decided something, that decision is
the rule. The rule ends with the decisions it carries, for example
`Decisions: I-1 (approved).`

- **Approved** decisions are settled.
- **Provisional** decisions are built the same way but may change when the designer
  polishes that screen. Name the decision in the pull request when a change
  depends on one.
- **One screen at a time.** Rules apply to the screen a change touches. Where
  another screen still differs, leave it for its own change.
- Only the designer approves or changes a decision. Add a new one in the same pull
  request as the code, with the next free number. Anyone else suggests one in the
  pull request description.
- When a decision replaces an earlier one, move the old one to
  [Replaced decisions](#replaced-decisions). I-3 is not used.

## Start with the existing app

- **A01 Task and outcome.** State the person's task and the visible outcome for
  one screen or bounded flow. Inspect its implementation, shared components, and
  open PRs before editing.
- **A02 Shared components.** Reuse [Components](../whitenoise-ios/Components),
  including `WNButton`, `WNInput`, and the shared section, icon, and photo
  controls. Follow
  [AppearanceTheme](../whitenoise-ios/Core/AppearanceTheme.swift) and the
  existing `appAppearance()` integration. Change shared styling deliberately,
  checking affected callers instead of adding a competing component or theme
  system.
- **A03 Production behavior.** Preserve real loading, cancellation, validation,
  navigation, consent, and error paths. UI polish must preserve account
  operations, cryptography, persistence, and runtime behavior. Flag a design
  that needs new behavior separately.
- **A04 Prototypes.** When a prototype reference is supplied, compare only the
  selected screen or flow and match it where production capabilities support it.
  Keep the prototype separate; do not require a personal checkout path or copy
  its mock state, platform assumptions, or different destructive-action
  semantics.
- **A05 Supported systems.** Check the project's deployment targets, device
  families, and CI toolchain. Currently the app supports iOS 18 and iPhone/iPad.
  The Tests job uses the newest Xcode 27 on GitHub's macOS 27 `xcode-27` runner,
  with an iPhone Air on the newest iOS 27 simulator. Preserve availability
  checks and older-system fallbacks for newer APIs and symbols; do not raise
  requirements as part of visual polish.

## Choose the native pattern

For a material platform choice, consult the current official Apple guidance and
the relevant [SwiftUI](https://developer.apple.com/documentation/swiftui/) or
[UIKit](https://developer.apple.com/documentation/uikit/) API documentation.
Include a supporting link and a short rationale in the PR when the choice needs
explanation. If custom UI is necessary, explain the gap and its accessibility
behavior there; a separate screen specification is unnecessary.

- **N01 Containers.** Use native navigation for hierarchy, sheets for bounded
  tasks, menus for compact commands, and alerts for consequential interruptions.
  Preserve Back, dismissal, safe areas, keyboard avoidance, and focus behavior.
  See Apple's
  [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets).
- **N02 Standard controls.** Prefer `Form`, `List`, `Picker`, `Toggle`, and
  other standard controls when their semantics fit. Let system controls own
  their spacing, sizing, shape, material, and interaction; use existing app
  metrics for custom compositions. Avoid reconstructing platform chrome with
  arbitrary padding or fixed screen sizes. See
  [Layout](https://developer.apple.com/design/human-interface-guidelines/layout).
- **N03 Type and color.** Use semantic text styles and colors, with a clear
  reading and action hierarchy. Let text grow and wrap. Keep the established
  brand treatment while checking custom colors in light, dark, and
  increased-contrast appearances. See
  [Typography](https://developer.apple.com/design/human-interface-guidelines/typography)
  and
  [Color](https://developer.apple.com/design/human-interface-guidelines/color).
- **N04 Symbols.** Use familiar [SF
  Symbols](https://developer.apple.com/design/human-interface-guidelines/sf-symbols)
  for interface actions, with appropriate scale, weight, and an accessible
  action name. Keep brand artwork distinct from interface symbols.
- **N05 Motion and haptics.** Prefer system navigation, presentation, and
  control motion. Custom motion should explain a change or follow direct
  manipulation, remain interruptible, and respect Reduce Motion. Use haptics
  sparingly with visible feedback. See
  [Motion](https://developer.apple.com/design/human-interface-guidelines/motion).
- **N06 Alert, menu or sheet.** Use an alert for a blocking decision or a
  serious loss, a confirmation dialog for a short choice, and a sheet when the
  person has to read details or type something to confirm. *Decisions: I-7
  (provisional).*
- **N07 Sides of a sheet's bar.** On a sheet with a task, **Cancel** or a close
  X is on the leading side, or Back on a later step. The button that finishes
  the task (**Save**, **Add**, **Create**) is on the trailing side. A sheet that
  only shows something has a close X and no Done button. *Decisions: I-8
  (provisional).*
- **N08 One symbol per action.** An action keeps its symbol across the app:
  `doc.on.doc` for copy, `square.and.arrow.up` for share, `arrow.clockwise` for
  retry, `trash` for delete, `eye` and `eye.slash` for showing and hiding a key,
  `bell.slash` for mute. Swipe actions use the filled version. *Decisions: I-9
  (provisional).*
- **N09 Hide or turn off.** Hide a control that has nothing to do, such as Reset
  while nothing has changed. Keep it visible but off when the person should see
  why it can't be used. *Decisions: I-10 (provisional).*

## Shared control styling

- **C01 Glass.** Use [regular Liquid
  Glass](https://developer.apple.com/documentation/swiftui/glass/regular) in
  both light and dark appearance for custom floating controls and input surfaces
  on iOS 26+, through the compatibility helpers. Do not switch dark-mode
  controls to clear glass or add a second surface inside a native toolbar. Keep
  prominent and destructive actions distinguishable, and preserve the iOS 18
  fallbacks.
- **C02 Search and icon buttons.** Reuse `WNSearchField`/`WNSearchBar` for
  custom search and `WNIconButton` for standalone icon actions. Interactive
  glyphs need at least a 44-point target; small artwork inside a larger target
  is fine.
- **C03 Rows, cards, and thumbnails.** Native form rows, content cards, and
  media thumbnails retain their own presentation.
- **C04 Monochrome.** Controls and accents are black and white. Color appears
  only where it carries meaning: destructive actions, links, avatars, and system
  status. The app's accent is black in light mode and **white in dark mode**.
  The system's `.borderedProminent` and `.glassProminent` styles draw a white
  label on the accent, so in dark mode the title disappears. Use `WNButton`
  (`size: .compact` inside banners and cards; C05 covers a card with two
  buttons); lint rejects the raw styles elsewhere. Anything else drawn on an
  accent or `Color.primary` fill takes `WNNeutralAccent.foreground`, never a
  hard-coded `.white`. *Decisions: I-2 (approved).*
- **C05 Buttons in cards.** A secondary button inside a content card is Apple's
  neutral gray button, `WNGrayButton`, with normal label text, or red text when
  destructive. It is never glass or tinted black. The main button in a card
  stays a filled `WNButton`: compact on its own, and the same width and height
  as the gray button when the card has both. *Decisions: I-1 (approved), I-5
  (approved).*
- **C06 Inputs in cards.** Inputs inside cards or other content containers must
  **never use glass**. Use `WNInput(surface: .filled)` with the semantic gray
  `WNInputMetrics.fill` in both light and dark appearances. Keep glass for
  floating controls and standalone inputs; do not put a second glass surface
  inside a card.
- **C07 Image and input cards.** Give image/input cards equal padding on all
  four sides of 20 points; native Form row defaults have unequal
  vertical/horizontal insets. Use the shared continuous corner radius for
  images.
- **C08 Label alignment.** Align an input's label and validation text with its
  editable text using `WNInputMetrics.leadingInset`, not with the capsule's
  outer edge. Section titles stay outside the card using the shared
  section-header style.
- **C09 URL image field.** URL image pickers place the labeled gray URL input
  directly on the background, without a surrounding card or clear-X button.
  Align its label with the input text. Keep the beginning of a long URL visible
  after pasting and when editing ends; allow manual cursor movement while
  editing. Keep validation/download errors beside the field.
- **C10 Image preview.** Show the Preview section title and a separate rounded
  white/semantic square card while a valid image URL loads, with a centered
  spinner and “Loading image”. Replace the loading content with the image in the
  same-sized card. The image fills it edge to edge with no internal padding.
  Hide the card for an empty or invalid URL and after a download failure.
- **C11 Before Crop.** Validate and decode selected images before navigating to
  Crop. Present failures over the picker and preserve the selection/search. Only
  enter Crop with a usable image, carrying the prepared image forward rather
  than decoding twice.
- **C12 Switches.** Use `WNToggle`. A switch that is on is black in light mode
  and neutral gray in dark mode, never green or another color. Dark mode uses
  gray because a white switch would hide its white knob. That gray must still
  look clearly different from a switch that is off. *Decisions: I-6 (approved).*
- **C13 How strong a delete button looks.** In a card, a secondary destructive
  button is gray with red text (C05). A main one, such as **Leave** or the last
  **Delete**, is solid red. In a list it is a row with red text. Erase App Data
  is pale red. Settings rows that lead to these pages stay neutral. *Decisions:
  I-11 (provisional).*
- **C14 Typed confirmation.** When the person types something to confirm, the
  button is right below that field and scrolls with it. *Decisions: I-12
  (provisional).*
- **C15 Badges.** A count that needs attention is a solid black or white badge
  and stops at 99+. A plain state such as “Read-only” is a gray badge. A small
  badge on a photo has no ring around it. *Decisions: I-13 (provisional).*
- **C16 Success.** Success is black or white, never green. That includes healthy
  relays, linked devices, a strong password and the quantum-safe lock.
  *Decisions: I-14 (provisional).*
- **C17 Warnings.** Orange is only for real warnings. Ordinary news such as
  “Chat muted” is black or white, or left out when the screen already shows it.
  The Admin label is gray. *Decisions: I-15 (provisional).*
- **C18 Keys, addresses and codes.** They use the normal font. The typewriter
  font is only for code inside messages. Numbers that keep changing, such as a
  timer, use digits of equal width. *Decisions: I-16 (provisional).*

## Keyboard and focus

- **K01 Dismissing the keyboard.** Across the app, tapping empty/background
  surfaces outside an input dismisses the keyboard and clears input focus,
  including inside sheets and forms.
- **K02 One root gesture.** Install `dismissesKeyboardOnTap()` once at the app
  root so its window-level gesture covers presented screens. Do not add
  competing screen-wide SwiftUI tap gestures or duplicate per-screen
  installations.
- **K03 Input chrome.** Custom input chrome and accessories use
  `preservesKeyboardOnTap()` so tapping the field’s padding or clear control
  does not dismiss its keyboard.
- **K04 Taps that keep working.** Keep taps within text fields/text views
  working, including switching directly between inputs. Background dismissal
  must not consume button/row taps or interfere with scrolling. Custom UIKit
  inputs must report end-editing back to their SwiftUI focus binding; dismissing
  the keyboard alone is insufficient.

## iPad and regular width

- **L01 Sidebar and conversation.** At regular width the chat list is the
  sidebar of a `NavigationSplitView` and the selected conversation fills the
  detail column. At compact width (iPhone, narrow Split View, Slide Over) the
  list stays a single `NavigationStack`, as on iPhone.
- **L02 Detail pages.** The detail column wraps its root screen in a
  `NavigationStack` that resets pushed pages when the selected detail identity
  changes, so Chat Info, Group Info, sender profiles, and Share & Connect's
  scanned profiles push within the detail column and clear cleanly when
  switching chats or Settings detail screens.
- **L03 Selection.** The selection is the chat list's navigation path. Both
  layouts read it, so a width change keeps the open conversation. An account
  switch clears it, and a left or deleted chat removes it.
- **L04 Settings on iPad.** At regular width Settings replaces the chat list in
  the sidebar, with a "Chats" back button. Devices and the active profile's
  Share and Connect show in the detail column, and opening Settings shows Share
  and Connect there. Other Settings pages push within the sidebar. Closing
  Settings returns the selected chat to the detail column.
- **L05 Readable width.** The composer and Settings detail are capped at a
  readable width (680 pt). The message bubble cap is separate and unchanged.
- **L06 Restored chat.** The selected chat is restored per scene with
  `SceneStorage` (group and account identifiers only, no message content), at
  regular width and only for the account it was stored under.
- **L07 Keyboard shortcuts.** Hardware keyboard: Command-N new message,
  Command-F search chats, Option-Up/Down previous/next chat, Command-W close
  chat. Shortcuts are attached to hidden buttons so they appear in the
  Command-key overlay.
- **L08 Pointer and file drop.** Pointer: chat rows use a highlight hover
  effect. Files can be dropped on the composer; they go through the same path as
  the file importer.
- **L09 One window.** Single window: the app does not opt in to multiple
  windows. It declares no `UIApplicationSupportsMultipleScenes`, so iPad shows
  one window. Account switch, app lock and sign-out therefore only need to clear
  one selection. Enabling multiple windows would require each scene to handle
  those three events itself.

## Chats and messages

### Chat list and starting a chat

- **T01 Chat row text.** A chat that is being left or has ended says so first.
  Otherwise the row shows an unanswered invitation, then what the person is
  writing or sending, then the last message. A newer draft shows instead of a
  message still being sent. “You:” marks your own messages; other senders' names
  show only in groups. *Decisions: I-17 (provisional).*
- **T02 Row badges.** The pin sits on the avatar, the crossed bell beside the
  name, and the unread count at the end of the preview. A muted chat keeps the
  same strong count. A chat marked unread with nothing new shows a dot, and an
  unanswered invitation a plus. *Decisions: I-18 (provisional).*
- **T03 Filter.** The filter button is a plain icon in the normal list. For
  Unread, Archived or Left it fills and shows the icon and the name together; no
  extra row appears above the list. An empty result says what is empty.
  *Decisions: I-19 (provisional).*
- **T04 Leave or delete.** Never offer both. While leaving is under way, show
  that and offer neither. Deleting the chat from this device comes only after
  the person is out of the chat, or when nobody else is left in it and they
  can't leave. *Decisions: I-20 (provisional).*
- **T05 Selecting chats.** Holding a row starts selection; there is no Edit
  button. The circle leads the row and the actions float at the bottom. Select
  All takes the chats the search or filter shows, and a chat that drops out of
  the list is no longer selected. *Decisions: I-21 (provisional).*
- **T06 Actions on a mixed selection.** Archive archives all and Mute mutes all.
  Leave says how many of the chats it covers. Deleting from this device is
  offered only when every selected chat allows it. *Decisions: I-22
  (provisional).*
- **T07 Swipe actions.** From the leading edge: read or unread, then pin. From
  the trailing edge: mute, leave or delete, and archive. Only the symbols show,
  without words. Leave and Delete are red; all the others are the same gray.
  *Decisions: I-23 (provisional).*
- **T08 Search.** In the chat list, New Chat and New Group the search field is
  at the bottom with a close X. Inside a chat it is under the header, and the
  number of matches with previous and next arrows replaces the message field.
  *Decisions: I-24 (provisional).*
- **T09 Pinned order.** Pinned chats can be moved only while selecting, in the
  normal list with no search. *Decisions: I-25 (provisional).*
- **T10 Mute lengths.** Where muting asks how long, offer 1 Hour, 8 Hours, 1
  Day, 1 Week and Always, with no date picker. Unmuting happens at once.
  *Decisions: I-26 (provisional).*
- **T11 Notices above the list.** Notices about the whole profile stay fixed
  above the chat list and don't scroll away. Notices about one chat stay in that
  chat. Their symbol is black or white and a small X dismisses them; only a
  possibly stolen key is red. *Decisions: I-27 (provisional).*
- **T12 New Chat.** People come first, with only New Group and Scan QR Code
  above them. Tapping a person opens their profile; no chat starts until
  **Message**. *Decisions: I-28 (provisional).*
- **T13 Message.** When there are already chats with just that person, archived
  and named ones too, ask which one to open or whether to start a new one.
  Someone who isn't set up on White Noise gets an invitation to share, not an
  error. *Decisions: I-29 (provisional).*
- **T14 New Group.** Two steps: choose people, then set up the group. Going back
  keeps the people already chosen, shown in a row of avatars with a small remove
  button each. People can go on without choosing anyone; only then is a group
  name required. *Decisions: I-30 (provisional).*
- **T15 Pasted or scanned people.** A pasted npub or address leads straight to
  that person: the search in Chats opens their profile, New Chat shows them as
  the one result, and New Group and Add Members choose them. *Decisions: I-31
  (provisional).*

### Messages

- **T16 Bubbles.** Your messages are black in light mode and white in dark mode;
  everyone else's are gray. All corners are equally round, with no tail. Less
  important text inside a bubble is a fainter version of the bubble's own text
  color. *Decisions: I-32 (provisional).*
- **T17 Messages in a row.** Messages from one person up to five minutes apart
  sit close together, until a new day or the unread line. In groups, the name
  shows above the first and the avatar beside the last. One-to-one chats show
  neither. *Decisions: I-33 (provisional).*
- **T18 Time and delivery.** They sit under the bubble, never inside it, and
  only under the last message in a row. A message that is sending, failed,
  edited, deleted or reported always shows its own line. A failed one says “Not
  delivered” in red, with **Retry** beside it when it can be sent again.
  Deleting it stays within reach. *Decisions: I-34 (provisional).*
- **T19 Days and events.** Day names and events such as “Ana joined” are plain
  centered gray text without a box. Only the date that stays at the top while
  scrolling has glass. *Decisions: I-35 (provisional).*
- **T20 Unread line.** An unread chat opens at the first unread message with an
  “Unread” line above it. Leave the line out when that message is already on
  screen. *Decisions: I-36 (provisional).*
- **T21 Deleted messages.** A deleted message stays in its place as a quiet
  bubble with a trash symbol and its time, without a delivery mark. *Decisions:
  I-37 (provisional).*
- **T22 Reactions.** They overlap the bubble's lower edge: up to four, then
  “+N”. Your own has a different gray, not a color. *Decisions: I-38
  (provisional).*
- **T23 Taps and swipes on a message.** Tapping a reaction shows who reacted;
  holding it opens the emoji picker. Double-tapping a message adds or removes
  the person's chosen reaction. Swiping a message toward the trailing side until
  a small buzz, then letting go, starts a reply. A swipe from the edge of the
  screen stays Back. *Decisions: I-39 (provisional).*
- **T24 Holding a message.** The message lifts, with reactions above it and
  actions below. Reply leads, or sending again when the message failed. Report,
  Block and Delete come last, with Block and Delete in red. *Decisions: I-40
  (provisional).*
- **T25 Mentions.** A mention is semibold on a soft pill in the bubble's own
  text color, with no blue and no underline. *Decisions: I-41 (provisional).*
- **T26 Links.** An ordinary web link opens right away. When the text hides
  where it goes or the address looks unusual, show the address first, shortened
  when long, with **Open Link** and **Copy Link**. A relay address can only be
  copied. *Decisions: I-42 (provisional).*
- **T27 Cards inside bubbles.** Quotes, link previews and files have the same
  small gap and corners that follow the bubble, with no outline. A poll sits
  directly in the bubble with the same gap. *Decisions: I-43 (provisional).*
- **T28 Poll votes.** The page with the votes says that votes aren't anonymous.
  Remove that line only once the poll itself says so before people vote.
  *Decisions: I-44 (provisional).*
- **T29 Edit history.** Earlier versions of a message show as normal bubbles
  with their dates. *Decisions: I-45 (provisional).*
- **T30 Emoji and stickers alone.** A message that is only one emoji or one
  sticker shows large, without a bubble. *Decisions: I-46 (provisional).*
- **T31 Photos.** One photo keeps its shape, within limits for very wide or tall
  ones. An album fills up to five tiles, with “+N” on the last. *Decisions: I-47
  (provisional).*
- **T32 Photo viewer.** Every photo opens in the same viewer, with the sender,
  the date and a close X. When there are more photos it shows the position, such
  as “2 of 5”. *Decisions: I-48 (provisional).*
- **T33 Files.** A file shows a symbol for its kind, its name and, when known,
  its size. *Decisions: I-49 (provisional).*
- **T34 Voice messages.** A plain play symbol without a circle, the waveform,
  the time left and the speed. When one ends, the next one in a row plays, if it
  is already here or may download by itself. *Decisions: I-50 (provisional).*
- **T35 Down arrow.** It goes one step at a time: back to where the person
  tapped a quote, then to the first unread message, then to the latest. Steps
  already passed are skipped. *Decisions: I-51 (provisional).*
- **T36 Selecting messages.** The circle leads each message, a close X at the
  top right replaces Back, and Delete, Copy and Forward replace the message
  field. Delete works only when every selected message can be deleted for
  everyone; never delete just some of them without saying so. The question says
  how many, and the button says **Delete for Everyone**. *Decisions: I-52
  (provisional).*
- **T37 Long messages.** Long messages are cut with **Read more**. Medium ones
  open in place; very long ones open in their own sheet. Copy always copies all
  of it. *Decisions: I-53 (provisional).*
- **T38 Disappearing messages.** The chat's timer shows once, under its name at
  the top, not on every bubble. *Decisions: I-54 (provisional).*

### Message field

- **T39 Message field.** The plus button is on the leading side. One spot at the
  trailing end changes: a microphone for voice messages while the field is
  empty, Send once there is something to send. *Decisions: I-55 (provisional).*
- **T40 Hold to record.** Hold to record, let go to send, slide left to cancel,
  slide up to lock. Once locked, Stop keeps the recording to listen to first,
  and the arrow sends it. While recording, the microphone, the dot, the time and
  the cancel X are red; everything else stays black, white or gray. *Decisions:
  I-56 (provisional).*
- **T41 Dictation.** On iOS 26 and later, when dictation is on, holding the
  message field while the keyboard is hidden works like recording. If the text
  was changed meanwhile, it waits to be checked instead of being sent.
  *Decisions: I-57 (provisional).*
- **T42 Replying.** The message being answered shows in a strip inside the top
  of the message field, with an X to drop it. *Decisions: I-58 (provisional).*
- **T43 Long drafts.** A long draft gets a button inside the field that opens it
  full screen. *Decisions: I-59 (provisional).*
- **T44 Editing a message.** Editing puts the unsent draft aside and brings back
  all of it, with its reply and attachments, after Cancel or Save. *Decisions:
  I-60 (provisional).*
- **T45 When you can't write.** One bar replaces the message field and says why,
  with the action that helps: Accept and Decline for an invitation, View Profile
  and Unblock for someone you blocked, the reason for a group you left. The
  secondary button is on the leading side and the filled one on the trailing
  side. The field stays when only sending is blocked. *Decisions: I-61
  (provisional).*
- **T46 Invitations.** The invitation is in normal reading size, not small gray
  text, and says what Decline does. *Decisions: I-62 (provisional).*
- **T47 A message that can't be sent.** If it is too long, the text goes back
  into the field with what to do. If the person has already started something
  new, that stays and the message waits in its failed bubble. People never lose
  what they wrote. *Decisions: I-63 (provisional).*

## People and groups

- **P01 Without a photo.** A person or group without a photo shows one white
  letter on a color. The color stays the same for that person everywhere; their
  name in groups has a readable shade of it. While editing a photo, the large
  preview is black or white. *Decisions: I-64 (provisional).*
- **P02 Photos that wait.** A photo held back for privacy keeps the letter. A
  small hand badge shows where one tap can load it. Someone you blocked has no
  hand badge. *Decisions: I-65 (provisional).*
- **P03 Names.** Your nickname for a person replaces their own name, and their
  profile shows “Name from profile” under it. *Decisions: I-66 (provisional).*
- **P04 Chat Info and Group Info.** A chat without a name and with exactly two
  people opens **Chat Info**, about the other person, with no member list. Any
  other chat opens **Group Info** and keeps its own name. *Decisions: I-67
  (provisional).*
- **P05 Opening people and pages.** The name at the top of a chat opens Chat
  Info or Group Info. In a group, a sender's avatar opens their profile. A photo
  on a profile or an info page opens large. *Decisions: I-68 (provisional).*
- **P06 Members.** You come first, then admins, then everyone else, each by
  name. Six show until the person asks for all; a search shows every match.
  Tapping a member opens their normal profile; your own row does nothing.
  *Decisions: I-69 (provisional).*
- **P07 Adding people to a group.** Adding someone to an existing group ends on
  Review Invite, where each person starts as a Member and can be made an Admin
  before the invitation goes out. *Decisions: I-70 (provisional).*
- **P08 Timer only admins can change.** In Group Info, everyone sees the
  disappearing messages timer, and the page says only admins can change it.
  Don't hide it or show a dead button. *Decisions: I-71 (provisional).*
- **P09 Blocked people.** Message is hidden and following or adding them to a
  group is off. Their nickname and the groups you share stay. *Decisions: I-72
  (provisional).*
- **P10 Shared media in Group Info.** Photos and videos show as small pictures.
  Without any, name and count the one kind there is, such as “3 voice messages”.
  Leave the section out when nothing was shared. *Decisions: I-73
  (provisional).*
- **P11 Public and private photos.** Before a profile photo is uploaded, say
  that it is public. Group photos are private, so they don't need the warning.
  *Decisions: I-74 (provisional).*
- **P12 Chat Info works like Group Info.** Both have the same round buttons and
  the same mute lengths. Both show shared media the same way, and the
  disappearing messages timer even when only admins can change it. *Decisions:
  I-75 (provisional).*

## Settings

- **S01 Profiles at the top.** The top of Settings has two rows: the active
  profile, then **Add Profile**. With two or more profiles the second row is
  **Switch Profile** instead, with the standard disclosure chevron rather than a
  swap or dots icon, and Add Profile is in the sheet it opens. Do not add a
  permanent Add Profile row. *Decisions: I-4 (approved).*
- **S02 Your profile row.** Tapping your profile at the top of Settings opens
  Share & Connect. Editing the profile has its own row below. *Decisions: I-76
  (provisional).*
- **S03 Order.** Settings goes from the person to the app: profile and keys
  first, then how the app behaves, then help and extras. Delete Profile and Sign
  Out come last, in normal text. *Decisions: I-77 (provisional).*
- **S04 Switching profiles.** The sheet opens at half height for up to three
  signed-in profiles and full height for more. The active profile is first with
  a checkmark, and Add Profile stays at the bottom. *Decisions: I-78
  (provisional).*
- **S05 Leaving.** Sign Out keeps local data unless the person turns on wiping
  it and types the profile's name. Delete Profile has its own page and asks for
  the name. Erase App Data asks for three generated words. *Decisions: I-79
  (provisional).*
- **S06 Explanations.** A switch's explanation sits under its own label and
  doesn't change when the switch flips. The footer is for the whole section.
  *Decisions: I-80 (provisional).*
- **S07 Choices.** A few choices that need no explaining show in the list.
  Lengths of time use a menu. Choices that need explaining get their own page,
  save on tap, and stay open so the checkmark shows. *Decisions: I-81
  (provisional).*
- **S08 This profile or this device.** Where both appear on a page, don't mix
  them in one section, and say which one a section is about. *Decisions: I-82
  (provisional).*
- **S09 Viewing and editing a profile.** The photo and fields keep their order
  and size when Edit is tapped. Editing only adds the photo button, the note
  that the profile is public, and errors. *Decisions: I-83 (provisional).*
- **S10 Profile keys.** The private key starts hidden. Showing, copying or
  saving it without a password asks first and explains the risk. Backing up with
  a password comes first. *Decisions: I-84 (provisional).*
- **S11 App Lock.** Turning it on or off, or making it lock later, asks for Face
  ID, Touch ID or the passcode. Making it lock sooner doesn't. Someone who
  removed their passcode can still turn it off. *Decisions: I-85 (provisional).*
- **S12 Density.** Compact, Standard and Comfortable change the space in the
  chat list and chats and the size of the chat list's avatars, never the text
  size or other screens. Compact shows one line of preview, the others two.
  *Decisions: I-86 (provisional).*

## Write for the person using the app

Keep copy calm, direct, and useful, following Apple's
[Writing for interfaces](https://developer.apple.com/videos/play/wwdc2022/10037/).

- **W01 Lead with the task.** Lead with the task or outcome in familiar words.
  Keep established product terms consistent; avoid protocol jargon, marketing
  claims, blame, and false reassurance.
- **W02 Action names.** Name actions precisely, such as **Sign In**, **Retry**,
  or **Open Settings**. Keep field labels available after typing; add hints only
  when they prevent errors.
- **W03 Progress and empty states.** Put progress and validation near the
  initiating action. Explain an empty state and offer a useful next step when
  one exists. Do not announce success before the operation succeeds or repeat it
  when the resulting screen already explains it.
- **W04 Error copy.** Explain what could not be completed, a useful known
  reason, and an available recovery action. Check the existing [error
  catalog](error-catalog.md) and presentation helpers before changing error
  copy; do not expose new raw backend text or invent retry behavior.
- **W05 Destructive actions.** For destructive actions, name the exact loss, its
  scope, and recoverability. Preserve the production confirmation and
  cancellation requirements in AGENTS.md. Permission explanations must match the
  [active APIs](app-store-permissions.md).
- **W06 Localization.** Use the existing string catalogs and localization
  helpers. Allow longer translations and right-to-left layouts; keep visible and
  spoken action names consistent. Use non-sensitive sample content in review
  captures.
- **W07 Quantum-safe.** Say “quantum-safe”, never “post-quantum”. *Decisions:
  I-87 (provisional).*
- **W08 Deleting older things now.** A change that deletes older messages, media
  or logs right away says so and asks first. Keeping them longer, or turning a
  timer off, just saves. *Decisions: I-88 (provisional).*
- **W09 Capital letters.** In English, buttons, menus, page titles and setting
  names use Title Case. Explanations, errors and full questions are sentences.
  *Decisions: I-89 (provisional).*
- **W10 One name for one thing.** “Retry”, never “Try Again”. “Delete Chat”,
  never “Delete Local Copy”; the confirmation says it is only on this device.
  *Decisions: I-90 (provisional).*

## Feedback and errors

Follow Apple's [Feedback](https://developer.apple.com/design/human-interface-guidelines/feedback)
and [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts)
guidance. Feedback is a design principle, not a native toast component.

- **E01 Fixable errors.** Show fixable errors inline near the field or action.
  Keep them visible until resolved or retried; a disappearing banner must not be
  the only explanation.
- **E02 Alerts.** Use native alerts for blocking problems that require an
  explicit decision. Give each action a clear outcome; do not use alerts for
  routine confirmations.
- **E03 Copying.** Confirm copying on the initiating control with a temporary
  checkmark or “Copied” label and a VoiceOver announcement. Keep the control
  usable for repeated copies and cancel delayed feedback when it disappears.
- **E04 Success.** Let successful navigation or updated content confirm
  completion. Do not add a success toast when the resulting screen already
  communicates success.
- **E05 Progress in buttons.** Keep progress inside the initiating button for
  longer operations, preserving its size and the surrounding layout. Brief
  sign-in/reset alert actions dismiss immediately; disable the underlying form
  until completion without a spinner or layout change. Present a retry alert if
  reset fails. Do not replace short alerts with sheets just to show progress, or
  insert a separate progress footer.
- **E06 Saving.** During saves, show progress and prevent duplicate submissions.
  Exit editing only after confirmed success. On failure, preserve the draft,
  keep the editor open, and offer retry beside a persistent error. Keep field
  validation beside its field, separate from loading and saving failures.
- **E07 Existing errors.** Apply these patterns per flow; do not globally
  suppress existing errors or remove feedback without providing an appropriate
  replacement.
- **E08 Sheets while saving.** A sheet can't be swiped away while it is saving
  or sending. *Decisions: I-91 (provisional).*
- **E09 Loading, failed and empty.** They look different from each other. A page
  that is still loading never says it is empty. What is on screen stays while it
  refreshes, as long as it still belongs there. *Decisions: I-92 (provisional).*
- **E10 Messages at the top.** Short messages appear at the top, above any
  sheet, and leave by themselves; errors stay longer. Technical details show on
  a tap, and the message waits while they are open. *Decisions: I-93
  (provisional).*
- **E11 Scanning a wrong code.** In Share & Connect the camera keeps scanning,
  with one steady message and one buzz. No alert. *Decisions: I-94
  (provisional).*

## Review the running experience

- **R01 States to check.** Check the applicable loading, disabled, empty,
  success, error, offline, permission, destructive, and recovery states with the
  existing production flow. A screenshot of the happy path does not verify the
  interaction.
- **R02 Devices and appearance.** Inspect the current build at relevant iPhone
  and iPad sizes, in light and dark appearance, and at large and accessibility
  Dynamic Type sizes. Check clipping, contrast, keyboard/focus behavior, and
  whether primary actions remain reachable.
- **R03 Light and dark.** At the same Dynamic Type and accessibility settings,
  switching light/dark may change colors and materials, never control
  dimensions, padding, typography, or placement. Compare matching states in
  light and dark, including switching appearance while a form or sheet stays
  open. Check normal and Increased Contrast; measure rendered text against its
  actual background (4.5:1 for ordinary text). Test native menu symbols under
  the presented menu's tint as well as the app's accent. Asset-color checks
  alone are insufficient.
- **R04 Accessibility.** Check VoiceOver labels, values, traits, grouping,
  order, and actions, plus Voice Control names where relevant. Aim for at least
  44-by-44-point touch targets with adequate separation. Keep essential commands
  available beyond gestures, and convey state through more than color, sound,
  haptics, or motion alone. Follow
  [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility).
- **R05 Reaction strip.** The chat reaction strip uses 44-point-tall touch
  targets, with the extra height below each capsule. A target spans its capsule
  and reaches halfway into the 3-point gap to its neighbor. Two minimum-width
  capsules (34 points each) have centers 37 points apart. Centered 44-point-wide
  targets would overlap by 7 points. Reserving a separate 44-point slot for each
  would widen the visible gap to 13 points. Keep this horizontal exception
  specific to the reaction strip.
- **R06 Responsiveness.** Treat reproducible delayed feedback, blocked input,
  and visible hitches as usability defects. Follow the existing performance and
  async rules in AGENTS.md.
- **R07 Comparing with a reference.** Compare screenshots or recordings with the
  supplied reference in matching states. Identify a concrete cause and make a
  bounded change before checking again. Distinguish required corrections from
  usability improvements and optional polish; report evidence, user impact, and
  an observable expected result.
- **R08 Evidence in the PR.** Follow the existing validation guidance and
  relevant [manual tests](manual-tests.md). Upload screenshots directly as PR
  attachments and embed them in the PR description alongside validation notes.
  Do not commit review screenshots to Git or create per-change Markdown reports
  or screenshot READMEs in the repository. Keep temporary captures in an ignored
  local directory. If direct attachment upload is unavailable, report it rather
  than committing images. Include concise before/after evidence for visual
  changes and identify the build, device/OS, and states inspected. State what
  remains unverified, including any device or assistive-technology checks. A
  build or unit-test pass alone is not visual verification or product
  acceptance.

## Replaced decisions

None yet. List each replaced decision here with its number, what it said, the
decision that replaced it, and the rule it belongs to.
