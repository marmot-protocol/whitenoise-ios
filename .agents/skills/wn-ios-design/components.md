# White Noise iOS components

Check this list before building a control, and reuse the component instead of a custom look-alike. A
screen never mixes two answers for the same role. The rules for each role live in
[the design guide](../../../docs/ios-design.md); codes such as C05 or E03 point there.

This is a short list of roles that more than one screen shares, not an inventory. For a piece that
belongs to one place (the conversation, the composer, a setup step), look in that screen's folder.
When a change adds, replaces, renames or removes the component for a role, update its row in the same
PR. Paths are relative to `whitenoise-ios/` unless they start with `Shared/`.

## Buttons

| For | Use | Path |
| --- | --- | --- |
| The main action | `WNButton`: `.large` at the bottom of a screen, `.standard` inside a form, `.compact` in a toolbar or on its own in a banner or card (C04, C05) | `Components/WNButton.swift` |
| The main action in onboarding and recovery | `WNOnboardingButton` | `Onboarding/OnboardingComponents.swift` |
| A secondary action outside a card | `WNButton(emphasis: .secondary)` | `Components/WNButton.swift` |
| A secondary action inside a card | `WNGrayButton`, with `isDestructive` for red text (C05) | `Components/WNGrayButton.swift` |
| A confirmed action that destroys data | `WNButton(emphasis: .destructive)` | `Components/WNButton.swift` |
| An icon alone | `WNIconButton`, with `chrome: .container` in a toolbar; `.wnIconButtonChrome()` on a `ShareLink` (C02) | `Components/WNIconButton.swift` |
| Copy | `WNCopyButton`, which confirms in place; `CopyableValueChip` for a key shown as a pill (E03) | `Components/WNCopyButton.swift`, `Components/CopyableValueChip.swift` |
| A swipe action on a row | `WNSwipeActionButton` | `Components/WNSwipeActionButton.swift` |
| Actions pinned under scrolling content | `WNOnboardingActionBar` | `Components/WNOnboardingActionBar.swift` |

## Fields and choices

| For | Use | Path |
| --- | --- | --- |
| Text, secure or multi-line input | `WNInput`, with `surface: .filled` inside a card (C06) and `.wnInputRow()` in a form row | `Components/WNInput.swift` |
| Help or an error under an input | `WNInputWithFooter` or `.wnInputFooter(isError:)` (C08) | `Components/WNInputFooter.swift` |
| Search | `WNSearchBar` pinned to the bottom with its close button; `WNSearchField` anywhere else (C02) | `Components/WNSearchBar.swift` |
| On/off | `WNToggle` (C12) | `Components/WNToggle.swift` |
| Pick one value | Native `Picker`; `.wnPalettePicker()` to switch between two or three modes of one screen | `Components/WNPalettePicker.swift` |

## Rows

| For | Use | Path |
| --- | --- | --- |
| A section title | `.wnSectionHeader()`, outside the card (C08) | `Components/WNSectionHeader.swift` |
| Rounded group corners on iOS 18 | `.wnGroupedCardRow(_:)`; iOS 26 draws them itself | `Components/WNGroupedCard.swift` |
| A read-only name and value | Native `LabeledContent` | |
| A count or short state on a row | `WNBadge`; `UnreadCountBadge` for unread messages | `Components/WNBadge.swift`, `Components/UnreadCountBadge.swift` |

## People and pictures

| For | Use | Path |
| --- | --- | --- |
| A person's name | `IdentityPresentation`, never a raw key | `Shared/IdentityPresentation.swift` |
| An avatar MDK supplies | `NativeAvatarBubble`; `GroupAvatarBubble` for a chat | `Components/NativeAvatarBubble.swift`, `Chats/ChatRow.swift` |
| A member on the group or message info screen | `ConversationMemberAvatar` | `Components/NativeAvatarBubble.swift` |
| Any other small avatar | `AvatarBubble` | `Chats/ChatRow.swift` |
| The large avatar on an edit screen | `WNAvatarPreview` inside `WNAvatarPhotoMenu`, with `.wnPhotoSourceMenu(…)` for picking and cropping | `Components/WNAvatarPreview.swift`, `Components/WNPhotoSourcePicker.swift` |
| An avatar full screen | `.wnAvatarViewer(isPresented:)` | `Components/WNAvatarViewer.swift` |

## Feedback

| For | Use | Path |
| --- | --- | --- |
| Nothing here, or no results | Native `ContentUnavailableView` (W03) | |
| A brief message that needs no answer | `appState.present(_:)` with a `Toast`; not for success the screen already shows, or an error the person can fix (E01, E04) | `Core/AppState+Toasts.swift` |
| A photo that can't be used | `.photoSelectionFailureAlert(…)` (C11) | `Components/PhotoSelectionFailureAlert.swift` |

## Color, glass and size

| For | Use | Path |
| --- | --- | --- |
| The black or white accent | `.wnNeutralAccentTint()`, or `WNButton.Metrics.accent(for:)`; `WNNeutralAccent.foreground` for anything drawn on it (C04) | `Components/WNNeutralAccentTint.swift`, `Components/WNButton.swift` |
| Glass behind a custom control | `compatibleControlChrome(in:)` and its neighbors, which carry the iOS 18 fallback (C01) | `Core/ViewCompatibility.swift` |
| A label floating over a photo or video | `.wnLiftedChrome(in:)` | `Components/WNLiftedChrome.swift` |
| Taps on a custom field's padding | `.preservesKeyboardOnTap()` (K03) | `Core/KeyboardDismissOnTap.swift` |
| Readable width on iPad | `ChatSplitSelection.readableContentWidth` (L05) | `Chats/ChatSplitSelection.swift` |

## Don't use in new work

| Instead of | Use |
| --- | --- |
| `.borderedProminent` or `.glassProminent` | `WNButton`, or `.wnPrimaryButtonStyle()` for a label of its own; lint rejects the raw styles (C04) |
| A plain `Toggle` | `WNToggle` (C12) |
| `glassEffect` directly | The helpers in `Core/ViewCompatibility.swift` (C01) |
| A tap gesture on an image | `WNIconButton` or a `Button` (C02) |
