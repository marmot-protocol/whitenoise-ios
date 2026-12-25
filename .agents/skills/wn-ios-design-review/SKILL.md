---
name: wn-ios-design-review
description: "Review a White Noise iOS screen, flow or UI diff against the design guide and its design decisions: native components, iPhone and iPad fit, monochrome identity, restraint, states and unchanged behavior. Use for a requested design review, and as the design pass of a code review on UI changes. Reviews only; does not fix, build or run the app unless asked."
---

# White Noise iOS design review

A focused review of UI against [the design guide](../../../docs/ios-design.md), its design decisions
and [wn-ios-design](../wn-ios-design/SKILL.md) (identity, restraint, polish checklist). Read
`AGENTS.md` and the request first. A review request authorizes inspection. Fixes, GitHub comments,
builds, app launches and screenshot capture each need authorization from the requester.

## Evidence

- For a change, read the complete diff, relevant new files and the surrounding views. For a screen
  review, read the views and interaction paths that make up the requested screen.
- The screen plan and the issue, if there are any.
- Screenshots only when someone supplied them. Say what an image shows and what only code or running
  the app can establish. Without screenshots, review the source and say so; don't launch or capture
  the app to fill the gap.

## Lenses

Choose the guide rules for the requested screen or change.

| Change touches | Review against |
| --- | --- |
| Any screen | A01–A05, N01–N09: existing components, native containers, type, symbols, motion, sheets |
| Buttons, inputs, cards, switches | C01–C18: glass, monochrome roles, gray and delete buttons, filled inputs, alignment, badges, success, warnings |
| Text entry | K01–K04, C06, C08: dismissing the keyboard, focus, labels and errors under the field |
| Settings | S01–S12, W08, N02, N09, E11: profile rows, order, explanations, choices, native forms and lists, scanning |
| Chat list, New Chat, New Group | T01–T15: rows, badges, filter, selection, mute, starting a chat |
| People, Chat Info, Group Info | P01–P12, T15: avatars, names, members, blocking, shared media, pasted people |
| Images and photos | C07, C09–C11, P01, P02, P11, T31, T32: cards, URL field, preview, checks before Crop, avatars, waiting photos, albums, photo viewer |
| iPad or regular width | L01–L09: sidebar, detail column, readable width, shortcuts |
| Text of any kind | W01–W10: task first, action names, errors, destructive actions, capital letters, localization |
| Loading, saving, errors, copying | E01–E11: inline errors, alerts, progress in buttons, kept drafts, messages at the top |
| Conversation | T16–T47, P02, C01, C03, L05, R05: bubbles, reactions, message field, waiting photos, glass on controls only, composer width, reaction strip |

Apply these checks to the changed lines, or to the named screen when reviewing it directly.

1. **Native first.** Is each region a system component, one from
   [components.md](../wn-ios-design/components.md), or a component made for this screen? For each
   custom control: which system or White Noise component does it imitate, and is there a good reason
   it isn't that one?
2. **iPhone and iPad fit.** Back and swipe-to-dismiss, sheet heights, safe areas, keyboard, touch
   targets of at least 44 points (except the reaction strip, R05), and another way to reach anything
   offered by swipe or long press. At iPad widths, the sidebar and detail behavior in L01–L09.
3. **Identity.** Monochrome roles in light and dark, text styles, glass only on controls.
4. **Restraint and consistency** (`wn-ios-design` §3): filler; one role with two looks; spacing off
   the 0–24 scale or the same relationship spaced two ways; literal frames or radii without existing
   metrics or a guide rule.
5. **States and polish:** the `wn-ios-design` checklist items the change affects.
6. **APIs.** Each new Apple API has its availability checked. One newer than iOS 18 needs a fallback
   for the supported versions below it; one already in iOS 18 needs none. Check doubtful ones in
   Apple's API reference.
7. **Behavior unchanged:** same actions, consent, account, drafts, attachments and data.

Color that carries meaning (C04) is not a defect. Old mockups and existing code are evidence of the
current state, not requirements. Native controls keep their existing accessibility support.

## Findings

For each verified finding: the screen and element; what is non-native, inconsistent or unfinished;
the guide rule and decision number, checklist item or API it goes against; the evidence (file:line or
the supplied capture); and the smallest fix within scope.

- Keep defects apart from taste, and from what only the running app can show.
- One finding per shared cause. A problem inside a shared component is one finding about that
  component, to fix in its own change, not one per screen that uses it.
- When something looks wrong but no rule covers it, call it a suggestion. Only the designer turns it
  into a rule.
- Say plainly when nothing actionable remains, and list only checks you actually ran.

If fixes are requested, make bounded changes and re-review only what changed.
