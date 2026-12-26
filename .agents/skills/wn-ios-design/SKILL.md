---
name: wn-ios-design
description: The main skill for White Noise iOS UI, UX, interaction and copy work. Use it for any screen, flow, sheet, form, list, toolbar, menu, Settings page, chat list, conversation, composer, onboarding or iPad layout change, and for screen plans. Native iOS components and APIs with the White Noise monochrome identity; builds to the rules and design decisions in docs/ios-design.md. Not for backend, MDK or protocol work.
---

# White Noise iOS design

Goal: screens that feel like Apple built them, wearing White Noise's monochrome identity. System
components first; custom UI only where the system has nothing, and then say why. The app runs on
iPhone and iPad, from iOS 18 up.

## 1. Read for the task

1. `AGENTS.md`, in full (architecture, MDK boundary, localization, validation).
2. [The design guide](../../../docs/ios-design.md): its introduction, then the sections for the
   surface you touch. Each rule has a code such as C05, and carries the design decisions behind it.
3. [components.md](components.md): the existing component for each role.
4. Apple knowledge, only when a choice needs it:
   - The HIG and API reference on developer.apple.com (the guide links the pages it relies on), or
     whatever Apple-documentation tool your agent has.
   - The installed SDK's `.swiftinterface` files when availability or an overload matters.

## 2. Who wins when sources disagree

1. The current request.
2. `AGENTS.md`'s architecture and MDK rules. A design choice never justifies changing persistence,
   notifications, sync, lifecycle, networking or MDK ownership.
3. The design guide. Its decisions (tagged `Decisions: I-…`) are set by the designer.
4. The HIG and Apple's design guides.

**Decision status.** Build to approved and provisional decisions alike; the guide's introduction
says what each means and how new ones arrive. Rules apply to the screen your change touches; a fix
elsewhere leaves other screens as they are. If your work needs a choice no rule covers, suggest one
in the PR description; it isn't a rule until the designer approves it.

**Keep these files current, in the same PR as the code.** When the designer decides something during
the work (a correction, an answer, a pick between options), write it into the rule it belongs to with
the next free I number; when it changes an earlier decision, move that one to Replaced decisions.
When a shared component is added, renamed, removed or changes its role, update
[components.md](components.md).

## 3. Identity and restraint

- **Monochrome** (C04). Controls and accents are black in Light and white in Dark. Color appears only
  where it carries meaning. Switches are gray in Dark, never green (C12).
- **Text** uses Apple's text styles, never fixed point sizes, and it wraps and grows (N03).
- **Glass** belongs to floating controls, never to content such as bubbles, rows and cards, and never
  sits on more glass (C01, C06).
- **Copy** is calm and direct (W01–W06). Use "…", never three periods.

**Minimal: every element earns its place.** If removing an element loses no information and no
action, remove it. Typical filler: an explanation line that repeats its label, a header on a one-row
group, decorative icons or art, a subtitle that restates the title, extra dividers or cards, a button
that duplicates a toolbar or menu action on the same screen, a confirmation for a change the screen
already shows, placeholder or "coming soon" controls.

**Consistent: one pattern per role.** The same role looks the same on a screen: same component and
variant (see `components.md`), one control size per group, one text style per role, one symbol per
action across the app. No hand-picked corner radii. Before making a variant, copy the nearest sibling
that plays the same role; if a new one is truly needed, say why in the PR.

**Spacing and sizing.** Let containers space things: `Form`, `List`, `Section`, `LabeledContent`,
native control sizes, `.padding()` with no number, stacks without `spacing:`. When a number is
unavoidable, use 0, 4, 8, 12, 16, 20 or 24, and the same value for the same relationship on the
screen; repeated numbers belong in existing metrics such as `WNInputMetrics`, not in scattered
literals. No fixed width or height for text or controls, except sizes the guide or a component sets.
Align separators, footers and nested rows to the label text, as Apple does.

These apply to lines your change adds or edits. Existing code stays until its screen is the task.

## 4. Before code: screen plan

For a new screen, sheet or flow (not a small tweak), write this first, in the PR or the chat:

- Surface and entry points; the existing actions and state owner (unchanged).
- Container and Apple component per region, with the guide rule and the HIG/API page you checked.
- Reused components from `components.md`; any custom view and the system gap that justifies it.
- States: empty, loading, error, offline, long content, disabled.
- Interaction: how it opens and closes, Back and swipe-to-dismiss, what happens to unsaved input,
  sheet heights, keyboard and focus, swipe actions, and what the iPad layout does (L01–L09).
- The API list (§5) and open questions, including any provisional decision it depends on.

## 5. API list

For every Apple API new to the change that you are not certain of: the exact overload, its doc page,
availability, and, when it is newer than iOS 18, the fallback for the supported versions below it.
Newer APIs go behind `if #available`; use the existing compatibility helpers first (`components.md`).
If you can't confirm an API exists, say so; never invent one.

## 6. Polish checklist

- [ ] Every region is a system component, one from `components.md`, or a component this screen already
      has. A new custom view has a stated reason (§4).
- [ ] Nothing is filler; same role, same component, size and style.
- [ ] Spacing from containers or the 0–24 scale; no literal frames or radii without existing metrics
      or a guide rule.
- [ ] Empty, loading, error and disabled states exist and read well.
- [ ] Long names, long text and many items don't break the layout, on iPhone and at iPad widths.
- [ ] Light and Dark both work, with the same sizes and positions (R03).
- [ ] iOS 18 fallbacks for every newer API.
- [ ] Touch targets are at least 44 points (C02, R04), except the reaction strip (R05).
      Nothing important is reachable only by swipe or long press.
- [ ] The keyboard never covers the field or its action, and tapping outside dismisses it (K01–K04).
- [ ] Sheets keep Back, Cancel and unsaved input as the flow did before (N01, E06).
- [ ] Copy follows W01–W06 and goes through the string catalogs.
- [ ] Existing actions, consent and behavior unchanged.

## 7. Behavior stays put

A clearer button can call the same action; a redesign can't silently change consent, notifications,
sync, retention, keychain access, retries or MDK ownership. If the UI needs behavior that doesn't
exist, build the UI that doesn't depend on it, describe the missing contract in the PR, and don't ship
a control that pretends to work.

## 8. When done

Report what changed per region (component, guide rule, HIG/API page), the API list, provisional
decisions it relies on, and the checks you actually ran. For a requested review, use
[wn-ios-design-review](../wn-ios-design-review/SKILL.md). This skill doesn't authorize builds, running
the app, commits, pushes or posting to GitHub; follow the requester's permissions.
