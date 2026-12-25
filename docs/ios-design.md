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
| N01–N05 | [Choose the native pattern](#choose-the-native-pattern) |
| C01–C12 | [Shared control styling](#shared-control-styling) |
| K01–K04 | [Keyboard and focus](#keyboard-and-focus) |
| L01–L09 | [iPad and regular width](#ipad-and-regular-width) |
| S01 | [Settings](#settings) |
| W01–W06 | [Write for the person using the app](#write-for-the-person-using-the-app) |
| E01–E07 | [Feedback and errors](#feedback-and-errors) |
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

## Settings

- **S01 Profiles at the top.** The top of Settings has two rows: the active
  profile, then **Add Profile**. With two or more profiles the second row is
  **Switch Profile** instead, with the standard disclosure chevron rather than a
  swap or dots icon, and Add Profile is in the sheet it opens. Do not add a
  permanent Add Profile row. *Decisions: I-4 (approved).*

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
