# White Noise iOS — Manual Test Matrix

These checks complement the automated test suites (`whitenoise-iosTests`
Swift Testing module and `marmot-uniffi`'s Rust integration tests). They
cover the user-visible flows that aren't economical to automate yet.

Run them whenever the FFI surface or onboarding flow changes, and once
before every release tag.

## Setup

- Two simulators (or one simulator + one device) on the same network with
  outbound access to your default relay set. Spin up a second simulator
  with: `xcrun simctl boot "iPhone 17 Plus"` then `xcodebuild` the app
  for both targets.
- Clean install on each: `xcrun simctl erase <udid>` between runs.

## App Review demo environment

- [ ] Sign in or create a fresh reviewer profile, then open Settings →
      Developer Tools → Create Demo Environment. Confirm the disclosure and
      leave the app in the foreground while setup runs.
- [ ] Verify setup creates exactly one additional local profile named Johnny
      Appleseed, completes its KeyPackage publication, and returns to the
      original profile without showing the normal onboarding flow.
- [ ] Verify the app opens a direct conversation with Johnny containing real
      messages from both profiles, a reply from each profile, and reactions from
      both profiles. Switch profiles and confirm both sides can read the thread.
- [ ] Interrupt once after setup moves on from creating Johnny and once after the
      conversation is created. Reopen Developer Tools and Resume Demo Setup; it
      must reuse the same profile, conversation, messages, replies, and reactions
      rather than duplicating them.
- [ ] Interrupt while Johnny is still being created, then add a profile of your
      own and resume. Setup may create another Johnny, but must not rename your
      profile or send messages from it.
- [ ] After completion, Open Demo Conversation returns to the original profile
      and opens the same thread. Clear Saved Demo Setup removes only the resume
      record; it must not delete either profile or published conversation data.

## Sign Out and profile deletion

- [ ] Settings shows one **Sign Out** row. It opens a large sheet with the active
      profile, **Wipe Local Data** off, and a leading Close button.
- [ ] Settings shows a neutral **Delete Profile** row immediately above **Sign Out**
      in the same group. Profile no longer has a deletion button. Delete Profile
      pushes a full page with a standard Back button, without a wipe toggle or
      sheet close button. One continuous white/semantic card contains Share &
      Connect's large avatar, name, and npub, the large title and complete gray
      summary, short explanations, profile-name input, and red confirmation.
      Sections appear in this order: Chats and media, Secret key, Groups,
      Profile settings, Copies elsewhere, If you sign in again.
      The last section explains that a saved secret key preserves the Nostr
      identity, but deleted chats/media do not return and groups require new
      invitations. Copies held elsewhere may remain; other profiles are unaffected.
      The action scrolls with the page. Focusing the name field reveals the input,
      helper text, and action with padding above the keyboard.
      Back and reopening clears the input. Failure preserves it with an inline
      error. Back is unavailable while deletion is running.
- [ ] Delete a profile with another signed-in profile remaining: return to the
      Settings root with **Choose a profile** presented as a sheet. It cannot be
      dismissed without selection; no remaining profile is automatically activated.
      Choosing a profile opens its Settings root, never its profile editor or the
      old deletion page. If cleanup is incomplete, show the report first; closing
      it reveals the chooser in the same presenter. Swiping down on that report
      must not dismiss it while a profile still needs to be selected.
      With no signed-in profiles
      remaining, return to Welcome (after acknowledging any cleanup report).
- [ ] With wiping on, verify the short disclosure explains permanent local data
      and secret-key removal, leaving groups, chats not returning after signing in again, and needing a new
      invitation to each chat. The same warning explains that copies held by
      other people or relays are not erased.
      The warning uses a monochrome outline triangle and the heading **You’ll lose all chats**.
      The warning, gray profile-name field, and red action share one card;
      the required name in its helper text uses the primary text color.
      The final button uses a flat red fill with white text when enabled and
      native muted colors when disabled.
      **Sign Out and Delete Data** stays disabled until the displayed profile name matches exactly
      (case and all spacing, including surrounding whitespace, must match).
      Extra spaces before or after an otherwise matching name show a hint;
      removing them enables confirmation.
      Focusing the profile-name field scrolls to the bottom of the card so both
      the field and destructive button are visible above the keyboard in both flows.
      For a lowercase profile name, the keyboard must not automatically capitalize it.
- [ ] Turn wiping off: the name field disappears and its input clears. The footer
      says the profile and local data stay on this device. Turning wiping back on
      requires entering the name again. The action uses the normal primary style
      when keeping data and a flat red fill when wiping.
- [ ] Close or swipe down before submitting: the profile and local data remain.
      Reopening starts with wiping off and no retained confirmation.
- [ ] Sign out with wiping off, then sign back in and verify chats remain.
- [ ] Sign out with wiping on. Verify groups are left, published KeyPackages are
      removed where reachable, and local chats, drafts, media, settings, push
      registration, and device keys are removed. Remaining signed-in profiles go
      to the profile chooser; with none remaining, the app returns to Welcome.
      Successful completion shows no toast.
- [ ] During either operation, the button keeps its size and selected treatment
      with an inline spinner (white on red when wiping), including while the
      keyboard dismisses. Repeated taps do nothing, inputs are disabled, and the
      sheet cannot be closed.
      A failed operation keeps the sheet and input with an error so the action can
      be retried, without a duplicate error toast. Successful completion keeps
      the loading treatment until dismissal.
- [ ] Interrupt relay access during wiping and verify local removal still
      completes while the same root-hosted sheet changes to the outcome report,
      identifying unfinished relay work. Verify the report remains visible over
      Welcome or the remaining-profile chooser and closes normally.

- [ ] After either Sign Out or Delete Profile, verify the report is titled Cleanup Details.
      Groups and Key Packages show completed counts and failures; On This Device
      shows whether data was wiped, kept, or incompletely cleaned, and any failures.
      Each section previews at most three failures;
      Show N More opens a separate full list, which remains open until closed.
      Closing it returns to the report and allows reopening it.
- [ ] When local cleanup succeeds but refreshing profiles fails, the report says
      Couldn’t refresh profiles and retains the successful local-cleanup checkmark.
      A refresh failure after signing out without wiping says local data was kept.
      Cleanup failures still show warnings when a profile-refresh failure also occurs.

## Apple Pay donations

- [ ] With the runtime configuration endpoint unavailable, malformed, or returning
      the wrong Stripe mode/key prefix, open Settings → Donate. The form remains
      usable for reviewing amounts and disclosures, a temporary donation-unavailability
      message appears, and no donation website fallback is offered. A failed runtime
      configuration load offers Try Again; after restoring the endpoint, retry must
      enable payment without reopening Donate. Missing build configuration has no retry.
- [ ] Verify the heart and short nonprofit introduction keep system text margins.
      The larger frequency switcher, compact single-line preset cards, always-visible
      plain filled capsule Custom amount field with a US$ suffix, and native capsule Donate with Apple Pay button sit
      together inside one white grouped card. Presets have
      an empty circle and border; the selected preset has a checkmark and stronger
      border. Spacing between presets and the custom field is consistent, with a
      larger gap before the payment button. The input has no glass effect or
      persistent helper text; validation errors appear
      below it, aligned with the entered text and wrapping without truncation.
      Typing a third fractional digit must leave the amount and caret unchanged.
      Pasting an amount with extra decimals must preserve the previous text, show
      “Use up to two decimal places.”, and block payment until the input is corrected
      or a preset is selected. Test decimal comma, decimal point, localized digits,
      selection replacement, deletion, and pasted invalid text. Never round amounts. There is no
      selectable Custom row. Typing clears the preset selection; focusing alone does
      not. Choosing a preset clears the field. About your donation is a separate gray
      section below the button, with headline/body typography and a tight title-to-body
      gap. Monthly selection shows the billing helper below the cadence tabs,
      using centered footnote text, including when it wraps onto multiple lines. The
      management link appears only in the monthly-support card, never below the helper.
      Payment errors and availability messages use the same footnote styling and
      equal side insets as amount helpers. Verify long messages wrap within the
      button width at large text sizes.
      There is no extra Donate/Amount heading, and no donation website link appears
      in any state, including lost-access recovery.
- [ ] With no device donor credential, Donate shows no claimed subscription or
      payment history and does not look up a donor by email or White Noise identity.
      After a new Sandbox gift, verify the live screen loads Stripe-backed status
      on re-entry. If several monthly subscriptions exist, each gets its own card.
      Check active, cancellation scheduled, overdue/unpaid, incomplete, ended, and
      unknown states without treating a scheduled cancellation as already ended.
- [ ] In the example monthly supporter preview, verify the thank-you card appears
      above the donation controls. All three statuses use “Thank you for your support”
      as the title. Active copy includes the monthly amount; overdue copy asks the
      donor to check their payment method; scheduled cancellation explains that
      support is ending. Keep the title and body together, with a larger gap before
      footnote-sized payment details and the management link. Active shows the next
      payment date; scheduled cancellation shows its own known stop date; overdue
      shows no date. Never infer the stop date from the next payment date. The card
      remains available on either cadence tab. Check wrapping at large text sizes.
- [ ] With a saved donor credential, verify the card below the donation controls
      shows the newest three billing records, each marked One time or Monthly. See all
      billing activity opens the paged list, newest first. Pending, failed, credited,
      and manually paid invoices must not appear to be successful gifts. Only this list has
      tappable rows with chevrons; each opens an Invoice sheet with Share at the top
      right when a document is available. Test loading, pending, unavailable,
      retry, page-load failure, sharing, and closing back to the same list.
      No history card appears without records. Check accessibility text sizes.
      Real review data reloads from Stripe via the device's Keychain donor grant;
      no donor details, Stripe Customer ID, or payment history are stored in app defaults.
- [ ] Tapping Donate opens Apple Pay without inserting a Completing donation row.
      While Apple Pay configuration loads, show only a centered spinner inside
      the standard primary button, with no visible Loading label or separate row.
      Repeated taps stay disabled during payment; cancellation restores the button,
      and failures stay inline. Both successful one-time and monthly payments show
      a compact opaque thank-you sheet with a green checkmark, no invoice action,
      and a top-right Close button, with no Done button. Verify the monthly sheet
      says “Thank you for your commitment” and uses the monthly giving copy.
      Check that underlying content does not show through in light or dark mode,
      and verify Close and pull-down dismissal.
      Dismiss it, reopen an invoice through Payments, and return
      without dismissing Settings or showing the success sheet again.
- [ ] Focus Custom amount from different scroll positions. No Done toolbar appears.
      After the keyboard opens, the form aligns the payment button above it with
      standard bottom padding, keeping the custom field visible too. Repeat after
      dismissing and reopening the keyboard. Check again when an amount
      error appears, with a hardware keyboard, and after rotation. Dragging the form
      still dismisses the keyboard interactively.
- [ ] On iPhone and iPad, verify one-time/monthly selection, $10/$25/$50/$100
      presets, locale-specific decimal entry, the $1–$5,000 boundaries, keyboard
      dismissal, Dark Mode, all Dynamic Type sizes, and VoiceOver labels/values.
      Invalid and fractional-cent custom amounts must keep Apple Pay disabled.
- [ ] On a signed staging build, verify `/v1/apple-pay/config` returns `test` plus
      a `pk_test_` key and the signed app has the Apple merchant entitlement, then
      complete Apple Pay Sandbox authorization for a one-time gift.
      Confirm the backend receives integer cents, `one_time`, a fresh attempt ID,
      no donor object, the Stripe PaymentMethod ID, and a fresh 43-character
      donor-access nonce. Retrying the one bounded network request must retain
      the same attempt, nonce, and PaymentMethod IDs. A subsequent donation must
      send the Keychain donor token instead of a new nonce.
- [ ] Verify the donor credential is not saved when Apple Pay is canceled or fails,
      but is saved after confirmation succeeds. Reopen Donate to verify on-demand
      support/history reads, hosted document lookup, and history pagination. Return
      from Stripe management after canceling or updating a card and verify refresh.
      Test a revoked/expired grant: old history is not shown as an empty new-donor
      state, and a new gift does not silently merge with the old Stripe Customer.
      Verify the production flavor cannot use a staging credential.
- [ ] After a confirmed gift, refresh support while Stripe history is delayed and
      verify the new receipt remains available on that screen. Erase App Data and
      verify Donate no longer loads donor history in either flavor on that device.
- [ ] Verify a monthly gift requests only name and email, shows the amount as a
      monthly recurring payment, supplies the management URL, and completes with
      `monthly` plus donor contact. Missing name/email must be handled in Apple Pay,
      with no duplicate contact error below our button after dismissal. The form
      must allow retry without recording a successful payment.
      Confirm a new authorization uses a new attempt ID.
- [ ] Remove eligible Wallet cards and verify the native Set Up Apple Pay button
      opens Apple's Wallet setup. Return to the app after adding a supported card
      and verify the button refreshes to Donate with Apple Pay. On a device without
      Apple Pay (or where payments are restricted), verify a disabled flat gray capsule
      labeled Apple Pay unavailable appears, without glass, a border, a logo, or duplicate helper
      message. It must not open Wallet or a payment sheet. No link to the IPF
      website or any other payment method appears when Apple Pay is unavailable,
      needs setup, or is unconfigured.
- [ ] After payment succeeds, verify the thank-you sheet. From See all billing activity,
      open the payment's Invoice sheet. Receipt lookup starts only when the invoice
      is opened; a slow lookup must not delay the success sheet or keep Donate busy.
      The invoice starts with a loading indicator, without flashing an error.
      An available hosted receipt opens only on an approved Stripe HTTPS host;
      a pending or temporarily failed lookup offers Try Again and performs no
      automatic background polling. Dismissing a loading invoice must not mark it
      failed, and an older lookup must not replace a newer retry result.
      Sharing uses the service-provided document URL.
- [ ] Cancel a payment and start another. A late callback from the first attempt
      must not clear the newer attempt, show its error, or record a payment for it.
      Each success sheet must use that completed payment's cadence, even if the form
      selection changes afterward.
- [ ] Exercise a declined/cancelled payment, backend non-2xx response, malformed
      success response, timeout, and offline state. The UI must show only localized
      app-owned copy and never backend or Stripe error text.
- [ ] Before release, verify Stripe test-mode completion and hosted receipt,
      recurring renewal and portal cancellation, then one live payment. Finalize
      the tax/recurring copy with legal/accounting and repeat the App Store build
      on a signed physical device.

## Data & Storage

- [ ] At the default auto-download settings, Reset Auto-Download Settings is
      hidden. Change one media type: Reset appears. Tap it: the default choices
      return and Reset disappears.
- [ ] Photos, Audio, Videos and Files each offer Never, Wi-Fi Only, and Wi-Fi
      and Cellular. Their helper text appears below the choices and explains
      the Wi-Fi Only exclusions. Audio includes voice notes.
- [ ] Sent Media Quality offers only Standard and High. Select each and reopen
      the screen: the selected value remains. The helper describes outgoing
      photos and voice notes, with videos sent unchanged.
- [ ] Upgrade installations with Low and Original previously selected: they
      now show Standard and High respectively, including after relaunch.
      Reading the preference leaves the stored legacy value unchanged; choosing
      Standard or High saves that choice. Existing Standard and High selections
      stay unchanged.
- [ ] Data & Storage has no Download Storage entry. Previously saved MDK download
      limits remain in effect; removing the entry does not reset those limits.

## Hold to dictate

Needs a physical iPhone on iOS 26 or later; the simulator has no usable
microphone on a Mac without one.

- [ ] On iOS 18–25, Settings → Appearance has no Dictation section and holding
      the message field behaves as before.
- [ ] On a fresh install, Settings → Appearance → Hold to Dictate is on.
      Speech Model shows Ready, or Downloading… and then Ready, for the first
      enabled keyboard's language. An unsupported language shows Not available
      for your language.
- [ ] Turn Hold to Dictate off: the resting field reads "Message" and a hold
      does nothing. The choice survives a relaunch.
- [ ] With the keyboard down and an empty draft, the field reads "Tap to type,
      hold to dictate"; with the keyboard up it reads "Message".
- [ ] With the keyboard down, hold the message field: after a short hold the
      field shows a pulsing microphone and Listening…, the + button becomes a red
      ✕, and words appear as you speak (the unsettled guess dimmed). Release:
      the text is sent at once, after any existing draft text with one space.
      Silence sends nothing.
- [ ] Hold and slide left: dictation is discarded and nothing is sent.
- [ ] Hold and slide up: dictation locks. Lift the finger and keep speaking;
      the send arrow sends the text and the ✕ discards it.
- [ ] While holding (dictation or voice message), a lock pill with an up
      chevron floats above the thumb, nudging unless Reduce Motion is on, and
      disappears once locked.
- [ ] Hold the voice icon: a red bubble grows under the thumb and follows the
      slide; the field shows a blinking red dot, the elapsed time and
      "‹ Slide to cancel", which follows the finger left and fades. Release:
      the voice message sends at once. Slide left past the prompt: nothing is
      recorded or sent. Slide up to lock: the field keeps the timer, ✕
      discards, and the send arrow sends at once.
- [ ] Lock a voice recording, then receive a call. Repeat by going to the Home
      Screen instead, and by locking the phone. Each time, the recording up to
      then waits in the composer: it plays, and can be sent or removed. The same
      happens while still holding the voice icon, and nothing is sent when the
      finger lifts. Leave a locked recording running for longer than the phone's
      Auto-Lock: the screen stays on.
- [ ] Hold the voice icon and open Control Center with the other hand: the
      recording ends and waits in the composer, and nothing is sent.
- [ ] While editing a sent message, releasing (or ✓ when locked) only adds the
      text to the field; Save stays a separate tap.
- [ ] With the keyboard up, holding the field still moves the cursor (loupe);
      a quick tap on the resting field still opens the keyboard.
- [ ] First use asks for microphone access only. Denying it shows "Couldn't
      dictate" with the microphone explanation.
- [ ] Holding while the model is downloading shows "Getting dictation ready",
      then "Dictation is ready" when the download finishes.
- [ ] Background the app, take a call, or leave the chat while dictating:
      dictation stops and nothing is inserted. A voice message can't start
      while dictating, or the reverse.
- [ ] VoiceOver: the message field's Dictate action starts hands-free
      dictation; Finish dictation and Cancel dictation are announced.
- [ ] Airplane mode: dictation still works once the model is installed.

## Large attachments

- [ ] Pick a video of 300–500 MB from Photos and another from Files. Each
      appears in the composer with its thumbnail, the app stays responsive, and
      it sends with upload progress. A recipient can play it.
- [ ] Pick a file over 512 MB, or an image over 50 MB: it is refused as too
      large before any upload.
- [ ] Add a video of about 300 MB with a caption and leave the chat:
      reopening it shows the caption and the video. Force-quit and relaunch:
      both are still there. Do the same with a video of about 20 MB.
- [ ] With a saved draft holding a video of about 450 MB, leave the chat and
      reopen it at once. Until the video shows you can type, but Send stays
      dimmed and Camera, Photos and Videos, Files and Contact in the + menu
      open nothing. Then the video and what you typed both show. If the
      video shows before you can try, the check isn't done: retry with a
      larger file.
- [ ] Remove the video from a draft where it came back on reopen, then leave
      and reopen the chat: the caption is there and the video stays gone.
- [ ] With a saved draft whose video came back on reopen, background the app
      and return, then leave and reopen the chat: the caption and video are
      both there.
- [ ] In a chat with an empty composer, type a new caption, add a video of
      about 300 MB and background the app straight away. On return the app
      responds at once.
- [ ] Repeat, but force-quit the app from the switcher instead of returning
      to it. Relaunch and open the chat: the caption is there. The video may
      or may not be, depending on whether its copy finished first. (Leaving
      the chat after a return saves the composer's video again, so only a
      force-quit shows what backgrounding saved.)
- [ ] Add two videos of about 450 MB each: the second is refused as too large
      to send together.
- [ ] Send a reply with a video over 50 MB: it sends as a reply, the saved
      draft is gone afterwards, and reopening the chat mid-upload shows an
      empty composer.
- [ ] Background the app while a video over 50 MB uploads: the bubble shows a
      failed or uncertain send, and the composer does not offer it again.

## MarmotKit 0.10.4 upgrade

- [ ] Back up the app's shared data before opening an existing installation with
      0.10.4. Migrations 87–89 are forward-only; do not run an older MDK against
      the upgraded store or remove migration records to attempt a downgrade.
- [ ] Send text, replies, voice notes and an album while relays are slow/offline.
      Each tap appears immediately once; local acceptance keeps the sending
      indicator until the timeline reports delivery. Resume/relaunch and verify
      retained submissions appear once, with newer composer typing intact.
- [ ] Interrupt a media send. Reopening must recover MDK's durable timeline;
      uncertain submissions must not offer a fresh upload as an automatic retry.
- [ ] Set Audio to Never: received voice notes and other audio both wait for a
      deliberate tap. Test independent image/video/document preferences too.
- [ ] Change Wi-Fi/cellular/Low Data Mode during automatic attachment acquisition,
      then background/resume and sign out/in. Old permission callbacks must not
      restart network work; a new runtime evaluates current settings afresh.
- [ ] Remove/cancel an attachment, evict presentation caches, and reopen the chat.
      Automatic loads must not reacquire it. Test an explicit Download again.
      Verify exhausted and completed-but-unretained transfers remain terminal
      until deliberate retry, including across relaunch.
- [ ] Open an album with removed or never-downloaded neighbouring images. Only
      selecting a page may request an explicit download; adjacent page creation
      must not fetch. Revisit ready pages offline and verify retained bytes work.
- [ ] Set Documents to Wi-Fi Only, then Never. Visible PDF/document bubbles
      automatically acquire only when permitted, without opening a share sheet.
      Removed/exhausted files stay unavailable until explicitly opened or retried.
- [ ] Pinch and double-tap fullscreen images to zoom, then pan in all directions.
      Panning while zoomed must neither change pages nor dismiss the viewer.
      Zoom back to fit, then verify paging, single-tap controls and swipe down to
      dismiss. Repeat on iPad, after rotation, with Reduce Motion and VoiceOver's
      adjustable zoom actions. Save/Share/Forward must still use original bytes.
- [ ] Leave Chats visible until its latest disappearing-message preview expires.
      Content and sender disappear without an incoming event; search no longer
      matches the preview. Repeat with the app backgrounded across expiry.
- [ ] On a signed staging build, repeat Native Push off/on after optimization,
      foreground/background receipt, and Notification Service Extension checks.

## MarmotKit 0.11.0 upgrade and polls

- [ ] Open an existing 0.10.4 installation. Accounts, chats and history load;
      catch-up and background/foreground cycles leave no chat stuck behind.
- [ ] An upgraded 0.10.4 account with an overflow marker shows a "History may be
      incomplete" banner at the top of Chats shortly after upgrade. Dismiss
      removes it and it stays gone across relaunch. A group epoch-gap notice
      shows in that conversation's recovery banner instead. A second device's
      dismissal or new evidence refreshes the list; relaunch with an existing
      notice still shows it. Diagnostics logs "history notices changed".
- [ ] In a group, **+** → Poll opens New Poll. Validation stays inline (empty
      question, fewer than two options, duplicates, over-long text) and the sheet
      closes only after the send succeeds. Poll is also offered in direct
      messages (MarmotKit 0.13), and a direct-chat poll votes and closes the same way.
- [ ] In New Poll, choose **Ends** → **Custom Time**: native Duration (`numberPad`)
      and Unit (Seconds, Minutes, Hours, Days) controls appear. Verify invalid
      inputs (blank, `0`, `31` days, `721` hours) show an inline localized range
      error without clamping; switching to a preset (e.g. **1 Hour**) and back to
      **Custom Time** preserves the entered custom amount, unit, question, and
      options. Send a short custom poll (e.g. `15` seconds), wait while composing
      for ~10 seconds before tapping Send, and confirm the poll stays open for the
      full 15 seconds after Send (not from sheet open) and closes voting without
      changing the chat's disappearing-messages timer. Check VoiceOver (unit and
      validation text read cleanly), Dynamic Type, RTL, and Light/Dark on iPhone
      and iPad.
- [ ] Send single-choice and multiple-choice polls. On a second account, vote,
      change the vote, and confirm tallies, voter count and your selection update
      live on both devices. A single-choice tap on the current answer does
      nothing; a multiple-choice poll never lets the last selection be removed.
- [ ] A poll with an end time shows "Ends …", then "Poll closed" after the
      deadline, and no longer accepts votes, including while it stays on
      screen across the deadline. Relaunch before and after expiry.
- [ ] A malformed kind-1068 row shows "This poll can’t be displayed." rather
      than its raw question.
- [ ] View votes (MarmotKit 0.12.0): in a group with at least three accounts,
      vote on a multiple-choice poll from each. **View votes** (in the bubble
      once someone voted, and in the long-press menu) opens a sheet that says
      votes aren’t anonymous and lists each voter with name, avatar and vote
      time under every option they chose, with **You** on your row. Options
      nobody chose show "No votes"; with no votes at all it shows "No votes
      yet". Leave the sheet open while another account changes its vote: the
      voter moves to the new option without reopening. Block one voter from
      their profile: they stay listed, marked **Blocked**, with a monogram
      avatar. Delete the poll as its sender or an admin while the sheet is
      open: it shows "Poll unavailable", not an error. Check Light/Dark, a
      large accessibility text size, and VoiceOver (each row reads name,
      You/Blocked and time; option headers read as headings).
- [ ] Edit a text or reply while it is still sending (relays offline). The edit
      appears at once, survives relaunch, and publishes after the original.
      Rapid repeated edits that hit MDK's rate limit keep the edit text for a
      retry.
- [ ] The chat list shows "📊 Poll: <question>". A reply quoting that poll shows
      the same chart icon as the poll header beside "Poll: <question>".
      Polls offer no Edit or Forward. Check a group with media disabled for the Poll entry.
- [ ] Existing users with usage sharing on see the consent sheet once, because
      the metrics destination changed; declined users are not re-prompted.
- [ ] With usage sharing on, launch, switch profiles, open chats (including
      Archived), page history, send text and media, open a profile, open New
      Chat, view images, and change a preference. Developer Tools → Diagnostics
      then lists `[runtime] host_*` rows for window/runtime init, account
      load/switch, chat list, archived chat list, contacts, profile load/read,
      timeline open/page/apply, message send, media load/cache read/prepare/
      decode and settings save. Frame, fonts, search, media queue, handoff and
      media apply stay at zero.

## MarmotKit 0.12.0 attachment taps

- [ ] Throttle the network (Network Link Conditioner) and let a large received
      video or image start downloading automatically. Tap it while it is still
      downloading. The download continues rather than starting over, and the
      message's Info → Downloads shows one transfer, not two. Tap it repeatedly;
      it still finishes once and opens.
- [ ] Make a received attachment fail (for example, every Blossom server returns
      404, or it reaches its retry limit offline). Tap the bubble once: it shows
      its failure/Retry state and does not start downloading again on its own.
      Navigate away and back; it stays failed.
- [ ] Then tap that bubble's Retry (or Download again in the message's Info →
      Downloads). This is the only action that starts a fresh download; with the
      network restored, the attachment downloads and opens. Repeat for a voice
      note, a document and a fullscreen gallery page's Retry button.
- [ ] Set image and video auto-download to Never, then open a group's details
      and View Shared Media. Uncached tiles show a download arrow and fetch
      nothing until tapped; a tap downloads and opens. Restore auto-download:
      visible tiles load on their own. A tile whose automatic load failed does
      not show Retry and stays failed when scrolled away and back; its first
      tap surfaces the failure, and only the following Retry tap starts a fresh
      download.

## MarmotKit 0.14.0 upgrade

- [ ] Upgrade a signed-in install in place. Accounts, chats and notifications
      keep working (the deployment keeps the existing keychain service), and a
      new group can still send photos and set a group image.
- [ ] Turn on Airplane Mode, create a group, and send a message in it. The
      message stays pending instead of failing, and delivers once the device
      is back online (mdk#2562).
- [ ] Make a group change while the group is catching up (for example, admin
      device offline while two other admins change the group, then reconnect
      and immediately rename). MDK first tries a short single-chat catch-up
      (`catchUpGroup`) and publishes automatically when it catches up. When the
      chat is still behind after the budget (for example, with the group's
      relay still unreachable), the "This chat may be out of date" alert
      appears over whichever screen made the change (Group Info, Edit, Add
      Members, Disappearing Messages, or a member's profile). Wait changes
      nothing and shows an inline note without an error toast; Continue anyway
      publishes. An invite uses the stronger invitation warning.
- [ ] With two linked devices on the same profile, open a stuck or diverged
      chat's Group/Chat Info on the affected device while keeping White Noise
      open on the healthy device, tap **Repair from Another Device**, and
      confirm. Progress updates live while staying on Info (and in the
      conversation recovery banner). When MDK requires pre-grant consent
      (`awaitingGrantConfirmation`), confirm with **Confirm Repair** (or cancel
      with **Cancel Repair** / **Cancel** without changing local state); when
      post-grant confirmation is required, finish via **Review Rejoin
      Invitation**; existing message history stays on the device.
- [ ] Block one group relay right after a group change, wait two minutes, then
      make another change. "Last group change not delivered" appears; Continue
      anyway publishes the change.
- [ ] Invite someone whose only KeyPackages are outdated: the copy asks them to
      update their app instead of saying they aren't on White Noise.
- [ ] Fill the device until a tapped download can't fit. The bubble shows Retry
      with a "Not enough storage" toast, Info → Downloads says "Not enough
      storage", and after freeing space a Retry tap downloads it.
- [ ] In Settings → Apple Account → iCloud → Manage Storage → Backups, the
      device backup size does not include White Noise attachments.

### Manage Storage

- [ ] Open Settings → Data & Storage → Manage Storage with a profile that has downloaded photos,
      videos, voice notes and files in several chats. Storage Used shows
      Attachments (with a count) and Messages and Chat Data; Cache shows Profile
      and Group Pictures. Chats are listed largest first with their real names
      and avatars (a direct chat with a nickname shows the nickname), never a
      group ID. A chat whose picture was not downloaded yet shows it once it
      arrives, and renaming a chat elsewhere updates its row, without leaving
      the screen. Pull to refresh reloads every figure.
- [ ] With more than 50 chats or attachments holding files, scroll to the end
      of Chats and of Largest Attachments: further pages load once, with no
      duplicate rows, and the spinner disappears at the end.
- [ ] Clear Cache: progress shows in the button, the cache figure drops,
      pictures on the screen blank while it runs, and avatars in Chats and
      Settings reappear on demand.
- [ ] In Largest Attachments, swipe a row and tap Remove. The row disappears,
      Storage Used drops, and the message in its chat shows the attachment as
      removed with Download again. Download again restores it. Photos you
      viewed in other chats and other profiles still open at once, without
      decrypting again.
- [ ] Open a chat's row, tap Remove All Attachments and confirm. The dialog
      names the chat; afterwards the chat's list is empty, the chat leaves the
      main list, and its media in the open conversation shows as removed (no
      stale thumbnails). Cancel leaves everything in place.
- [ ] Remove Older Attachments → Older Than 1 Week (account-wide and inside one
      chat). The confirmation names the cutoff date; only attachments received
      before that day go, and ones received on it or later stay. Leave the
      dialog open past midnight before confirming: it still removes before the
      date it shows.
- [ ] Switch to another profile while Manage Storage is open: figures and chats
      reload for the new profile and never mix profiles. Background and
      foreground the app: the screen reloads after the runtime resumes.
- [ ] Upgrade an install whose attachments predate the media store (MarmotKit
      0.13 or earlier). While bodies move, Updating Attachment Storage shows the
      remaining size and refreshes on its own; it disappears when done. If the
      device is nearly full, the paused row says how much space is needed.
      After a removal or freeing space elsewhere, the row switches back to
      updating within about 15 seconds without pull to refresh. Reclaiming
      Space may appear briefly.
- [ ] On that upgraded install (live data over 64 MiB, so MDK doesn't compact
      it), remove attachments that were still in the chat database. Messages
      and Chat Data stays the same size; Unused Database Space appears with the
      space the database file still holds.
- [ ] Turn on airplane mode and remove attachments: removals still work
      because they are local.
- [ ] Keep Media shows Forever on a profile that never changed it. Choose 30
      Days on a profile with attachments received over a month ago: the
      confirmation names 30 days, and Cancel leaves Forever selected with
      nothing removed. Confirm: the row shows progress, then a toast says how
      many attachments were removed, Storage Used drops, and those messages
      show Download again.
- [ ] On a profile with nothing older than 30 days, choose 30 Days from
      Forever and confirm: the toast says "No attachments were old enough to
      remove."
- [ ] Change Keep Media from 30 Days to 1 Year and to Forever: no confirmation,
      no toast, and an open chat's images don't reload. Choose 6 Months from 1
      Year: it asks first. Switch profiles
      and back: each profile shows its own choice, and it survives relaunch.
- [ ] With Keep Media at 30 Days, download one of the removed attachments
      again. It stays after the app is backgrounded and reopened (a later
      download restarts its age).
- [ ] Settings → Data & Storage no longer offers Download Storage. Keep Media and
      attachment removal remain available in Settings → Data & Storage → Manage Storage.
- [ ] Check VoiceOver on chat and attachment rows (name, count/date and size
      read together; Remove is offered as an action), Dynamic Type at an
      accessibility size, and light and dark appearance.

### Document sharing through MDK handoff leases

Tapping a received document, or its share button in View Shared Media → Files,
shares MDK's leased copy under the account's `handoff/` folder. In the
simulator, find that folder with
`find "$(xcrun simctl get_app_container booted dev.ipf.whitenoise.ios groups | awk '/group.dev.ipf.whitenoise.ios/ {print $2}')" -path '*handoff*'`.

- [ ] Tap a received PDF that has already downloaded. The share sheet names the
      file by its original name (not a hash), and Save to Files and AirDrop
      each deliver an intact, openable PDF.
- [ ] While the share sheet is up, `<account>/handoff/<lease>/<name>.pdf`
      exists. Close the sheet with its close button, by swiping it down, and by
      completing an action: each time the lease folder is gone within a second.
- [ ] Tap a received PDF that has not downloaded yet (Documents auto-download
      set to Never). It downloads, then the share sheet opens; nothing is left
      under `handoff/` after dismissal.
- [ ] On a device, open a document's share sheet, lock the phone for a minute,
      then unlock. Save to Files still delivers an intact PDF (the copy is
      `.complete`, unreadable only while locked), and dismissal removes it.
- [ ] Share a large document, then background the app for a minute and return
      before dismissing. The share still completes, and dismissal still removes
      the copy (released through the reopened runtime, not the suspended one).
- [ ] Fill the device so the attachment fits but a copy of it does not. The tap
      shows a "Not enough storage" toast, no share sheet and no Retry state, and
      leaves nothing under `handoff/`. After freeing space a tap shares it.
- [ ] Remove a document (Info → Downloads → Remove), then tap it. It shows the
      Retry state instead of a share sheet; Retry downloads it again and shares.
- [ ] Send a PDF, wait for its delivered check, then tap your own bubble in the
      same conversation. The share sheet shows the original name from a lease
      under `handoff/`, not a hash-named file under `Caches/EncryptedMediaPlayback`.
- [ ] A document still uploading from this device (before it sends) can still
      be shared from its bubble.
- [ ] As a group admin, open Group Info → Moderation and tap a reported PDF.
      It shares through a lease under `handoff/` with its original name.
- [ ] Force-quit with a share sheet open, relaunch and open the account. The
      leftover copy under `handoff/` is removed.

## MarmotKit 0.19.0 upgrade

- [ ] Run [In-place MarmotKit upgrade](#in-place-marmotkit-upgrade) from the
      last build on MarmotKit 0.18.0. Account databases advance from schema 216
      to 218 and the chat list rebuilds once, so time the first open of the
      largest profile on a real device. The 0.18.0 build must refuse the
      upgraded store.
- [ ] A chat where an agent used to stream live previews shows its replies as
      ordinary messages, once each. Chat Debug Mode shows no QUIC rows.
- [ ] Threads (needs White Noise Linux): reply in a thread to an iOS message,
      then reply to that reply. On iOS both show inline, each quoting its
      parent; the chat moves up, counts them as unread (and as a mention when
      they mention you), notifies in the foreground and in the background, and
      reading them clears the unread count. A thread message from Linux before
      2026-11-17 shows as a reply after the upgrade, not "Unsupported event".
      Delete the parent: the quote reads as deleted.
- [ ] Drafts: attach a photo and a large video (over 50 MB), leave the chat,
      reopen it and type before the attachments appear; leave and reopen again.
      Both attachments survive. Remove each one, leave and reopen: they stay
      removed. Clear the composer: nothing comes back.
- [ ] Linked devices: link A and B, then have someone invite the account to a
      group. Accept on A while renaming B on B at the same moment, so the device
      group forks. B shows the invitation answered within seconds, and both
      list the group. Repeat with a decline: B shows it declined within
      seconds, and neither device joins the group.

## In-place MarmotKit upgrade

Run this before releasing any MarmotKit bump that advances the account storage
schema. Check the "Storage upgrade" section of MDK's integration guide for the
new release. The case installs a build on MarmotKit N over a populated install
on N−1 without erasing it. MDK migrations are forward-only, so take the backup
before the new build first opens the store.

### Builds

- **From (N−1):** the last release tag pinned to the old MarmotKit. Find it with
  `git tag --sort=-creatordate`, then
  `git show <tag>:Packages/MarmotKit/Package.swift | grep marmotKitReleaseID`.
  Build it from its own worktree, for example
  `git worktree add ../wn-<tag> <tag>`. The binary pin and checksum come from
  the tag, so SwiftPM fetches the matching XCFramework. Use a separate
  `-derivedDataPath` so the two builds don't share package caches. Copy your
  ignored `Config/TelemetrySecrets.xcconfig` into that worktree only if the run
  needs telemetry.
- **To (N):** the release candidate on the new MarmotKit, in the **same flavor**.
  Production and staging use different bundle IDs and App Groups, so a
  cross-flavor install never touches the old store. Give the candidate a higher
  `CURRENT_PROJECT_VERSION` than the old tag. TestFlight requires it, and it
  keeps the two builds apart in the results.
- The forward upgrade can use TestFlight or Xcode. The downgrade check cannot
  use TestFlight: it rejects a lower build at install time, before the old
  binary opens the store, so that rejection is not the schema refusal. Install
  the old tag over the existing container with Xcode or `xcrun devicectl`,
  which can replace a higher build number without removing the app. Never
  delete the app between builds; that deletes the store.

### Fixture

- [ ] On the old build, populate a test device with at least three profiles,
      each with direct messages and groups of 3+ members. Include a long
      conversation that needs several pages of history.
- [ ] Leave state in flight. Include an attachment still pending because the
      device was offline, an attachment parked because its media type is set
      to Never, a failed or cancelled attachment, and a message still sending
      (relays offline).
- [ ] Leave unsent drafts in several chats. Mute one chat, set another to
      mentions only, and archive one. Give at least one profile a custom relay
      list that differs from the defaults.
- [ ] Record the fixture shape for the results template: profiles, chats per
      profile, the offline-pending, Never-parked and failed attachments,
      drafts, mutes and custom relays.
- [ ] Take the backup. On a device, make an **encrypted** Finder backup so
      Keychain account secrets are included. A restore brings App Group data
      back only for an app iOS reinstalls. An Xcode-installed build may not
      return, so note which you used. If a simulator copy of the fixture also
      exists, shut it down and `xcrun simctl clone <udid> <name>` it. The clone
      keeps the old build and its data, giving a reliable rollback.

### Upgrade and exercise

- [ ] Install the new build over the old one and cold-launch it. Every profile
      opens without a migration error, startup failure screen, re-import prompt,
      or a full history replay.
- [ ] Switch through every profile. Chat titles, avatars, unread counts, pins,
      archive state and last-message previews match the fixture.
- [ ] Open the long conversation and page back to its start. No gap, duplicate
      or reordered message. Drafts are where they were left.
- [ ] Send and receive text, a reply, a reaction and media in a DM and a group
      with a second device. Each message appears exactly once on both sides.
- [ ] Bring relays back online. The message left sending delivers once. The
      offline-pending attachment completes, or ends in a clean failed state
      with a deliberate retry. None spins indefinitely or re-uploads by itself.
      The failed or cancelled attachment stays terminal until you retry it.
- [ ] The Never-parked attachment stays parked with relays online: Never is
      still honored after the upgrade. Then tap it, or set its media type to
      allow downloads, and confirm it completes.
- [ ] Notifications: foreground and background receipt, including the NSE.
      Muted and mentions-only chats keep their modes.
- [ ] Settings → relays shows each profile's custom relay list unchanged.
- [ ] Force-quit and relaunch twice. Each launch opens the same state with no
      new migration work, duplicated rows or lost drafts.

### Expected results

- Every profile opens on the first launch without a migration error or replay.
- History, drafts, mutes, notification modes, archive state and relay lists
  survive intact.
- Offline-pending attachments complete, or fail cleanly within the new
  release's retry policy. A Never-parked attachment waits until you tap it or
  allow its media type.
- Nothing is duplicated: messages, chats, reactions, uploads or notifications.

### Downgrade check

Do this last, after recording the upgrade results, on the test device or the
simulator clone.

- [ ] Install the old tag over the upgraded store with Xcode or
      `xcrun devicectl`, not TestFlight. It must refuse the store,
      either with the startup failure screen or with the affected profiles
      unavailable. It must not open chats, show empty history, or rewrite data.
      Do not use Sign Out, Delete Profile, Erase App Data or nsec re-import
      while the old build is installed.
- [ ] Reinstall the new build. It opens the upgraded store unchanged.
- [ ] Confirm the only way back to the old build is the pre-upgrade backup.
      An encrypted Finder backup restores app data and Keychain, not an
      Xcode-installed binary. Restore it, install the N−1 build, then launch
      that build and check that it opens the fixture as recorded. Do not
      install or launch the N build first: it re-runs the migration and the
      pre-upgrade fixture is gone. Booting the simulator clone is the other
      path; it already contains the old build and its data. Never remove
      migration records to force a downgrade.

### MarmotKit 0.11.0 → 0.12.0

- **From:** `v2026.9.29`, White Noise 2026.9.29 (43), the last release tag on
  MarmotKit 0.11.0 (`marmotkit-v0.11.0`). **To:** a 0.12.0 release candidate
  from `master` with its build number above 43. `master` still carries 43 from
  the last release.
- Account databases advance from schema 98 to 101 on first open:
  - **0099** adds a `preparation_deferrals` counter. Missing-key attachment
    deferrals back off and fail on the sixth consecutive miss.
  - **0100** replaces an attachment-priority trigger. A tapped attachment keeps
    its explicit priority when its history row is reprojected.
  - **0101** adds bounded outgoing-upload retention records, at most 256
    outstanding, for genuinely sent files.
- These add a column, a trigger and small tables; they do not rebuild message
  history. First launch should feel like a normal cold start.
- [ ] **0099:** no screen shows the deferral count. Leave an attachment
      pending on a missing key and wait 10 minutes; deferrals back off from
      15 to 240 seconds and fail after about eight minutes. It reaches a
      terminal failure and stays there. An attachment whose key does arrive
      still completes.
- [ ] **0100:** not observable from the UI. Scrolling is not a reprojection,
      no screen shows queue order, and a single tapped attachment outranks
      automatic jobs even with the old trigger. Record it as covered by MDK's
      released regression test
      `explicit_priority_survives_same_source_reprojection`. A UI refresh does
      not count as a pass.
- [ ] Only once taps use `requestExplicitAttachment` (#1133) is in the build:
      tap two slow attachments while they download; both complete. This does
      not verify 0100.
- [ ] **0101:** send a file, relaunch, turn the network off, and open the
      sent file on the sender. It opens from the local copy. The 256-record
      cap needs no manual run.
- Results rows: "0099 missing-key attachment fails and stays failed",
  "0100 explicit priority (covered by MDK test)" and "0101 sent file opens
  offline".

### Results template

Copy this into the release issue or PR.

```markdown
### In-place MarmotKit upgrade: <from MarmotKit> → <to MarmotKit>

- From build: <version> (<build>), tag <tag>, MarmotKit <version>
- To build: <version> (<build>), commit <sha>, MarmotKit <version>
- Flavor and install method: <Production/Staging>, upgrade via
  <Xcode/devicectl/TestFlight>, downgrade via <Xcode/devicectl>
- Devices and iOS versions: <device, iOS x.y>; <device, iOS x.y>
- Backup: <encrypted Finder backup / simulator clone / both>
- Fixture: <n> profiles; <n> DMs and <n> groups per profile; longest chat
  <n> messages; offline-pending attachments <n>; Never-parked attachments
  <n>; failed/cancelled attachments <n>; messages left sending <n>; drafts
  <n>; muted/mentions-only/archived chats <n>; custom relay lists <n>

| Step | Result | Notes |
| --- | --- | --- |
| Cold start, no migration error or replay | Pass/Fail | |
| Profile switching | Pass/Fail | |
| Chat list | Pass/Fail | |
| Conversation paging | Pass/Fail | |
| Drafts intact | Pass/Fail | |
| Send/receive, no duplicates | Pass/Fail | |
| Offline-pending attachments complete or fail cleanly | Pass/Fail | |
| Never-parked attachment stays parked, completes after tap/allow | Pass/Fail | |
| Failed/cancelled attachments stay terminal | Pass/Fail | |
| Release-specific: <check> (one row each) | Pass/Fail/Covered by MDK test | |
| Notifications, mutes and modes | Pass/Fail | |
| Relay settings intact | Pass/Fail | |
| Force-quit and relaunch (1) | Pass/Fail | |
| Force-quit and relaunch (2) | Pass/Fail | |
| Old build refuses upgraded store | Pass/Fail | |
| New build reopens upgraded store | Pass/Fail | |
| Backup restored the pre-upgrade store | Pass/Fail/Not run | |
| Reinstalled old build opened restored fixture | Pass/Fail/Not run | |

Notes: <anything unexpected, with diagnostics log excerpts>
```

## MarmotKit 0.12.0 custom emoji (NIP-30)

Two devices in one group: the iOS build under test and a 0.12.0 client that can
send custom emoji (Android or another MDK client). Image auto-download allowed
on the current network unless a step says otherwise.

- [ ] From the 0.12.0 client, send `hi :party: there` with a custom `:party:`
      image. On iOS the image renders inline at text size between the words,
      not as a media tile, in light and dark mode. A photo sent in the same
      message still shows as a tile.
- [ ] Send text whose shortcode has no matching image (or a typo such as
      `:partyy:`): iOS shows the literal `:partyy:` text. While an image is
      still loading, or with image auto-download off for the current network,
      the literal `:party:` shows instead of a spinner or blank space.
- [ ] Increase Dynamic Type to an accessibility size: the inline image grows
      with the text. Switch the app to an RTL language (Arabic): the image
      stays in reading order inside the sentence.
- [ ] VoiceOver on the bubble reads the shortcode name (“party”) where the
      image sits.
- [ ] Send `[here](https://example.com/:party:)` with the `:party:` image
      attached: the link reads “here” and the image stays visible as a media
      tile (it is not drawn inline and does not disappear).
- [ ] From the 0.12.0 client, react with `:cat:`. The reaction chip and the
      reaction details sheet show the `:cat:` text (known limitation: MDK
      0.12.0 exposes no host-managed slot for kind-7 reaction images; tracked
      in marmot-protocol/mdk#2151 and #1137), and VoiceOver reads “cat”.
      Unicode reactions are unchanged.
- [ ] Account isolation: sign in a second iOS profile that is not in the group
      (or is in a different group), switch to it and back. No emoji image from
      the first profile's chat appears in the other profile; switching mid-load
      leaves no stray image, and returning reloads the first chat's emoji.
      Background long enough for the runtime to suspend, then foreground with
      the chat open: emoji briefly show their text and reload.
- [ ] Background the app while emoji are loading, then foreground: emoji either
      render or show their text; nothing stays blank. Relaunch offline: emoji
      already downloaded render from local storage.

### Sending custom emoji

Same two devices. Before each step, the 0.12.0 client has sent a message with a
custom `:party:` image that renders inline on iOS. Besides the built-ins
(`:marmot:` and `:wn:`), the emoji iOS can send come only from custom emoji
already shown in that chat.

- [ ] Built-ins: in a chat with no custom emoji, `+` → Custom Emoji shows
      Marmot and White Noise first; `:party:` joins them only in the chat
      where it arrived. Send `:marmot: :wn:`: both devices show the images, and
      White Noise for Android and Linux show the same artwork. A plain-text
      `:marmot:` from Android (no image attached) also renders the Marmot on
      iOS, and VoiceOver reads it as Marmot.
- [ ] Composer `+` → Custom Emoji opens the emoji picker with a Custom
      section first. Tap `:party:`: `:party:` is added to the draft (with a
      space before it if needed) and the keyboard returns. Add text and send.
      The Send button shows progress, the bubble appears with the image inline
      on both devices, and the draft clears only after the send succeeds.
- [ ] Type `:party:` by hand and send: it goes out as the image too. Send a
      message without custom emoji: it sends instantly through the normal path
      (bubble appears at the tap).
- [ ] Reply to a message with `:party:` in the text: both devices show it as a
      reply with the inline image.
- [ ] Custom emoji reactions (#1137): when the other client reacts with
      `:party:`, the reaction pill on both devices shows the image, not the
      text. Long-press → More emoji has a Custom section with `:party:`; pick
      it on iOS and the other client shows the image reaction. Tapping the
      `:party:` pill adds and removes your reaction. The quick-reaction editor
      still offers no custom emoji, and a picked custom emoji is not added to
      recent reactions.
- [ ] Reactors list (tap and hold a `:party:` pill → reactions sheet): the
      filter chip and every reactor row show the image. With Photos
      auto-download off, the pill shows `:party:` as text until allowed.
- [ ] Turn on Airplane Mode and send a message with `:party:`: an inline error
      appears above the composer, the draft stays, and Send retries once back
      online without uploading the image again.
- [ ] Send `:party:` on a slow network and go back to the chat list while Send
      shows progress. Reopen the chat after it lands: the message is in the
      chat and the composer is empty (the draft is not offered again). Repeat,
      but type more text before the send finishes: that edited text stays in
      the composer.
- [ ] Send `:party:` on a slow network, go back, and reopen the chat before it
      lands: the draft shows, but Send stays disabled and no photo can be
      added. When the send lands, that reopened composer clears itself, and
      leaving and reopening again does not bring the text back.
- [ ] Reply to a message with `:party:`, send on a slow network, and cancel the
      reply before it lands: the message goes out as a reply, and the composer
      keeps its text without the reply.
- [ ] If the 0.12.0 client sent one image under two shortcodes (`:party:` and
      `:celebrate:`), send `:party: :celebrate:`: both render inline on both
      devices with no extra media tile.
- [ ] While Send shows progress, Send stays disabled and choosing a photo
      from the `+` menu adds nothing.
- [ ] Attach a photo and add `:party:` to the caption, then send: an inline
      error says to send custom emoji separately and nothing is sent.
- [ ] Start a send with `:party:` on a slow network and immediately switch to
      another profile: nothing is sent into the other profile's chats.
- [ ] VoiceOver: the composer picker reads each custom emoji by its shortcode
      name (“party”) with a “Custom emoji” hint, and the inline error is
      announced.
      Check the picker at an accessibility Dynamic Type size, in RTL (Arabic),
      and in light and dark mode.

## Stickers (Sonar packs)

Two devices in one chat; the second can be Sonar or another MDK client. Have a
Sonar sticker pack link ready.

- [ ] Composer `+` → Stickers with nothing installed shows No Stickers and a
      Browse Sticker Packs button. The `+` menu has no Stickers row while
      editing a message.
- [ ] Sticker Packs: Discover lists the Sonar packs your relays carry, names
      and counts only, no artwork, or says your relays have none yet. Search
      narrows it. Offline, pull to refresh shows Couldn't check your relays
      with Try Again, and keeps any packs already listed.
- [ ] Open a pack (from Discover or Add by Link): its stickers load, with the
      IP-address disclosure under them. Add installs it; back in the picker it
      is the first tab.
- [ ] Open that pack again and tap Remove: it asks first. Cancel keeps the pack,
      and Remove takes it out of the picker.
- [ ] Paste the pack link under Add by Link → Open Link: the pack opens. A
      malformed link shows an error and opens nothing.
- [ ] Tap a sticker in the picker: the sheet closes and the sticker appears
      in the chat without a bubble on both devices. The chat list and a
      notification on the other device say “Sticker”.
- [ ] On the receiving device with the pack not installed, the sticker shows
      Tap to load sticker and loads on tap. With the pack installed and Photos
      auto-download allowed, it loads by itself; with Photos set to Never it
      waits for a tap.
- [ ] Airplane Mode: an unloaded sticker shows Tap to retry and loads once back
      online. Sending a sticker offline shows a “Couldn’t send sticker” toast.
- [ ] Swipe to delete an installed pack under Sticker Packs: it leaves the
      picker. On a second signed-in device of the same account, Sync shows the
      same installed list.
- [ ] VoiceOver reads a sticker by its description (or “Sticker”), and the
      tap-to-load hint names the pack's server.

## Emoji sets (NIP-51)

Two devices in one chat. Have an emoji set `naddr` ready (any kind-30030 set
on the White Noise relays).

- [ ] The reaction picker and the composer Custom Emoji picker show an Emoji
      Sets button beside search. Emoji Sets lists sets by name and count only,
      with no images, and the footer says images reveal your IP address.
- [ ] Search narrows Discover; pasting an author's npub fetches that author's
      sets. Offline, pull to refresh shows Couldn't check your relays with
      Try Again and keeps listed sets.
- [ ] If your account's public emoji list names sets, they appear under From
      Your Emoji List. Installing one doesn't publish anything.
- [ ] Open a set: previews load, and a failed one shows a retry arrow. Install
      shows progress with Cancel. Cancel stops it and nothing is installed.
- [ ] After Install, the picker shows a section titled with the set's name.
      Picking one inserts `:shortcode:`, and sending shows the image on both
      devices. Typing `:shortcode:` without the picker sends it too. Reacting
      with one shows the image on both devices.
- [ ] A set with hyphenated shortcodes says how many won't appear in the
      picker, and those don't.
- [ ] Swipe to delete an installed set, or Remove in the set: it leaves the
      picker. Messages already sent still render it.
- [ ] After the author publishes an update, the installed row shows Update
      available, and Update installs the new version.

## Device linking

Needs two devices (or a device and a simulator) on MarmotKit 0.18.0 or later,
where multi-device is always on. Settings → Devices must appear without any
Developer Tools setting.

- [ ] Device A: an existing profile with chats. Device B: sign in with the same
      nsec; setup passes "Chats on this device" without asking.
      After Open Chats (and the consent sheet), B alone asks "Signed in on
      another device?"; Link This iPhone starts the link. A never asks this.
      Fallbacks: Devices → Link to Another Device on B; Add a New Device, or
      tapping B's sign-in, on A shows the steps and waits.
- [ ] B: Start Linking shows Waiting for Your Other Device. A does **not**
      auto-present Link New Device over the current screen; instead, A surfaces
      the request in the Chats banner and Devices → Link Requests. Tapping the
      request opens Link New Device showing the same seven emoji as B, and the
      Link button stays disabled for about 1 second after the emoji appear.
- [ ] Name the device on A, keep both toggles on, tap They Match — Link Device;
      tap They Match on B. B goes through Confirm on Your Other Device and
      Linking… to Device Linked; A shows Device Linked.
- [ ] Both Devices screens list both devices with the right names and platform.
      B's existing chats appear over the following minutes, with history.
- [ ] Rename B from A and toggle a setting; both devices show the change once it
      settles. Remove B from A: B shows Device Unlinked. Later leaves the profile;
      Remove from This Device deletes B's copy. Signing in on B again offers
      Remove Unlinked Profile?, then sets up afresh and can link again.
- [ ] Another profile: with a second profile active on A, start a link for the
      first profile from B. A does **not** auto-present a modal alert; A shows a
      Chats banner naming the profile and lists the request under Devices →
      Other Profiles. Tapping Review switches profiles and shows the emoji.
- [ ] Repeated link requests:
      - Benign retries: let a link request time out, cancel on the new device,
        or be answered on another linked device, then trigger another request
        for the same profile; the Chats banner stays on the normal link-request
        prompt.
      - Approving-device refusal: on the approving device, refuse a request with
        Not Now, They Don't Match, or I Didn't Start This / Someone Asked Me to
        Do This, then trigger another distinct request within an hour. If you
        used I Didn't Start This or Someone Asked Me to Do This, dismiss the
        higher-priority compromise warning in Settings → Devices first so it no
        longer shadows the repeated-request banner. While a request is still
        waiting, the Chats banner escalates to the repeated-request warning;
        once no waiting request remains, the banner clears.
      - New-device mismatch: tap They Don't Match on the new device (which
        cancels the attempt on the approving device and records the refusal on
        the new device), then send a distinct incoming link request to that
        device within an hour; the warning escalates on the device that recorded
        the mismatch.
- [ ] Names: approving a first link asks for this device's name too; afterwards
      no device reads "Unnamed device" on either side. Device Linked on the new
      device offers Name This iPhone; Save renames it on every device.
- [ ] History: with Bring Chat History on, a chat still receiving shows
      "Bringing earlier messages from your other device…" in the conversation; afterwards a divider
      reads "Messages above came from <device>" where live messages begin, and
      follows that device's rename.
- [ ] Sign Out & Wipe on a linked device: the warning says the other devices
      keep the chats they're in; progress mentions about 30 seconds. With the other device
      offline, the report says they couldn't be reached.
- [ ] Mismatch: tap They Don't Match on either side. Neither links; A's alert
      points to sign-ins, B explains the risk. Not Now on A ends B's attempt.
- [ ] Put a request away on A by swiping the sheet down or with Close on an
      outcome; the Chats banner and Devices →
      Link Requests reopen a request still waiting.
- [ ] Background B mid-link and return: the sheet stays and shows how MDK resumed
      (usually Not Linked with Try Again).
- [ ] Sign-ins: sign in on A, then on B before linking. B's new sign-in appears
      on A under Sign-Ins to Review. Not Now and This Wasn't Me (confirm; a
      compromise warning appears on both devices' Chats and Devices) behave as
      labelled. A sign-in linked or rejected on another device shows plain text
      with only Dismiss. On a fresh, unlinked device, No, Start Fresh hides the
      link suggestion.
- [ ] Chat details on an older chat: an admin sees "Linked Devices Are Ready"
      only when MDK reports every member eligible; Turn On asks first, then the
      nudge disappears. Non-admins, and chats not yet eligible, show nothing.

## Onboarding

- [ ] Cold launch on a clean install lands on **Welcome** within ~1s.
- [ ] **Create New Identity** generates a new account, shows the npub, and
      Continue lands in the empty Chats screen.
- [ ] **Import Existing nsec** with a valid `nsec1…` succeeds and lands in
      Chats; the account appears in Settings → Accounts.
- [ ] Pasting a `npub1…` into the import flow cannot be submitted; npub values
      are public identifiers, not sign-in credentials.
- [ ] Importing with garbage (random string) surfaces an error toast at
      the top of the screen and stays on the Import screen.
- [ ] On a signed device, save a valid nsec as a password in Apple Passwords
      and in one third-party provider (e.g. 1Password or Bitwarden). On both
      iOS 18 and the latest iOS, open Sign In from the Welcome sheet and from
      Add Profile, focus Private Key, and fill it from the QuickType Passwords
      key for each provider, starting from a fresh launch so the first fill is
      checked. The first attempt fills the key and enables Sign In, the app
      never crashes, the key renders as bullets, the paste control becomes the
      clear button, the keyboard stays up, and Sign In submits once. Copy
      unrelated text first and confirm it is still on the clipboard after
      sign-in. If iOS offers to save the key as a password, Not Now dismisses
      it and sign-in completes normally.
- [ ] With the same providers: cancel the picker, choose an entry whose
      password is empty or not an nsec, reopen the picker several times in a
      row, background the app while the picker is up, and dismiss Sign In right
      after a fill. Each case leaves Sign In responsive, shows the matching
      validation copy, and creates no account.
- [ ] Force-quit + relaunch after onboarding lands directly on Chats; the
      Welcome screen does not reappear.

## Imported-account setup

- [ ] Import an identity whose relay lists exist only on public discovery relays.
      Verify the lists are found without publishing defaults, including on Ditto
      and Primal.
- [ ] Use Default Relays on an existing valid list needing another route: existing
      entries and read/write roles remain, and only missing defaults are appended.
      Include `ws://…onion` relay and inbox entries; their schemes and roles survive publication.
      Include Tailscale, custom-TLD, retired, and unparseable entries: original tags
      survive publication. Unusable entries remain informational once a working
      route exists; a proposal containing no supported route must fail before publication.

- [ ] Import a valid nsec: the setup checklist opens before network preflight,
      and the key field and matching clipboard contents are cleared.
- [ ] A healthy account progresses to the one-device notice. Continue
      publishes the first local KeyPackage without a second approval; Open Chats
      becomes available only after MDK reports ready.
- [ ] Test all device-discovery outcomes: none found, possible other installation,
      and inconclusive. None found uses Continue; the other two use Continue
      anyway. Every outcome requires the notice. A possible other installation
      may show when its messaging keys were last published, but no physical
      device or last-active time is inferred from public package records. The
      copy treats this sign-in as a separate installation with its own chats and
      never says the device is added, linked or synced to the account.
- [ ] Missing or unreadable follows are skipped automatically without publishing
      a list. Empty follows are valid. Skipped rows show a neutral dash.
- [ ] A missing profile offers Update profile or Not now. Update opens the same
      avatar/name/about form as sign-up, without creating another identity. Save
      publishes the entered profile and dismisses only after success; a failed
      save keeps the form and draft visible. Not now publishes nothing.
- [ ] A failed relay lookup offers retry/discovery-source changes without
      treating the failure as missing settings. A missing relay/inbox list offers
      Look on another relay or Use default relays. The latter explains publication
      and shows relay.eu.whitenoise.chat and relay.us.whitenoise.chat before saving.
- [ ] Enter another discovery relay: lookup does not publish any settings. A failed
      or inconclusive lookup does not enable default-relay publication.
- [ ] Import a profile with both default relays marked read-only and only an onion
      write relay. Use default relays is absent; Edit Relays opens an explicit
      editor. Read and write fields remain separate. Review Replacement publishes
      nothing; review the roles, then approve to replace the list. Closing the
      editor or cancelling the proposal preserves the original list. Repeat for
      inbox relays; invalid/private/retired selections fail without publication.
- [ ] Import a profile whose relay list has a retired relay or lacks a write
      route, plus unrelated tags or duplicate entries. Suggest a Fix is the main
      button when Use Default Relays isn't offered (Try Again and Search Default
      Relays stay below it when the step allows them), and secondary otherwise.
      Suggest a Fix publishes nothing; it shows Will be added / Will be removed /
      Unchanged rows and what an added relay lets the profile do. Save Relay Changes publishes only that diff;
      other tags, duplicates, marker spelling and content survive. A list with no
      safe automatic fix shows Current relays and no save action: Edit Relays opens
      prefilled with the current list, and Replace With Default Relays leads to a
      reviewable diff. Saving an unchanged edit keeps the editor open. Any invalid
      published address (such as a retained `ws://…onion`) blocks the whole save.
      Repeat on the Inbox Relays step, where saving is labeled Use These Relays.
- [ ] For both relay-list and inbox-list recovery, search a reachable relay that
      returns no declaration. After any earlier checks finish, Use default relays
      remains available alongside Look on another relay. Defaults publish only
      after the user chooses them; a timeout is not an empty result.
- [ ] For both relay-list and inbox-list recovery, make the lookup inconclusive
      (no defaults offered). Search Default Relays searches only the two seed
      relays and publishes nothing; Try Again stays available beside it. Before
      any explicit search, Try Again repeats the broader indexer-backed lookup;
      after one, it repeats the chosen search relays for the rest of the attempt.
      After a failed custom search, neither step dead-ends.
- [ ] Change a record while its form/card is open: MDK rejects stale publication
      instead of silently overwriting the changed record.
- [ ] Attention rows open native decision sheets; the underlying checklist keeps
      all rows and scroll position. No decisions expand between rows.
- [ ] Keep Save visible above the profile editor keyboard. A failed save retains
      entered text and image; successful saving dismisses the editor.
- [ ] Background/resume during the active attempt preserves its in-memory state.
      Force-quit/relaunch returns to Welcome, without restoring a setup screen or
      automatically opening Chats, including readiness reached before Open Chats.
- [ ] Close setup and explicitly sign in again: fresh checks run, and previously
      published profile/relay changes remain. There is no Later or Finish Setup.
- [ ] Cancel an approved unfinished publication with MDK 0.9.20. Host callbacks
      invalidate before cancellation, and cancellation finishes before another
      attempt begins. A failed cancellation stays retryable; never sign out,
      reuse the old checkpoint, or wipe to escape setup.
- [ ] Ready removes the checking subtitle/spinner, retains Skipped results, and
      enables the full-width Open Chats action. Required failures still gate entry.
- [ ] Verify large text, VoiceOver, Reduce Motion, Light and Dark appearances,
      long relay addresses, optional skipping, and failed discovery lookups.

## Device diagnostics and data removal

- [ ] Fresh app root: Welcome presents Help Improve White Noise before Sign In
      or Sign Up. Both sharing choices start off, work without a profile, and
      remain independent. The consent and account-entry sheets never overlap.
- [ ] The top-right checkmark (Done) without a usage grant saves a decline.
      A successful grant survives Done. Failed saves remain visibly unsaved with
      Retry; swipe dismissal cannot bypass persistence. Relaunch before signing
      in and verify no repeat after a saved decision. Add Profile preserves it.
- [ ] Upgrade an old analytics opt-in: sharing stays off until expanded consent
      is accepted after Chats/navigation are visible. Verify the explanation.
- [ ] Opt in before Sign Up/Sign In and inspect onboarding observations. Decline
      and verify no collection or later replay. Suspend while the sheet is open,
      resume, and verify it remains actionable without losing the saved choice.
- [ ] Privacy & Security → Diagnostics & Improvements controls the same runtime
      settings for every profile. Developer Tools never owns/gates either choice.
- [ ] Logging off retains local logs; Clear Diagnostic Logs clears every profile's
      logs without changing the preference. The runtime rotates active files.
- [ ] Developer Tools shows retained nonempty files even with logging off. Export
      Latest Audit Log opens the native Files picker with the most recently
      modified file's original `.jsonl` filename. Verify the export contains full
      JSON records, including context and event payloads, and no summary header.
- [ ] Tap an older audit segment to export that exact file. Compare its bytes
      with the source while recording is off. Cancel the picker and export again;
      the next export must use fresh data. Export while logging is active and
      around a rotation; verify complete JSONL records and no silent truncation.
- [ ] With MarmotKit 0.9.21 and logging enabled, export a newly recorded
      file: its name ends in `-v4.jsonl` (or a v4 segment suffix), records declare
      `marmot-forensics-audit/v4`, and source metadata contains system hardware
      model, platform, and app version without account/device names or labels.
      Logging remains off for users who have it disabled. On upgrade/startup,
      MDK removes legacy v1-v3 audit files and segments even with recording off;
      existing v4 files remain. The app implements no cleanup or filtering.
- [ ] Sign Out defaults **Wipe Local Data** off. With wiping on, exact profile-name entry
      enables **Sign Out and Delete Data** in the same sheet; mismatched case/name stays disabled.
      Turning wiping off requires no typed confirmation and preserves local data.
- [ ] Sign-out failures retain the sheet. With surviving signed-in profiles, show
      their chooser; choosing one opens its Settings. Otherwise show Welcome.
      Relaunch at the chooser and select a profile: open Chats without reopening Settings.
- [ ] Erase App Data requires the displayed three-word phrase. Test with signed-in,
      signed-out and unfinished profiles; verify keys, chats, media, drafts,
      settings and diagnostics choices are removed, and the app returns to Welcome.
- [ ] Interrupt erasure or force an NSE root-lock collision: no concurrent root
      deletion occurs, incomplete erasure is reported, and Retry remains available.
      Retry keeps its progress/error sheet visible. Termination after normal preferences
      are cleared still offers recovery. Avatar loads cannot recreate caches during erasure.

## Multi-account

- [ ] Settings → Accounts → Add launches the Welcome flow inside a sheet.
- [ ] Creating a second account flips the active account ref to the new
      one; Chats now shows that account's (empty) list.
- [ ] Tapping the chats toolbar avatar shows the account switcher menu
      with both accounts; switching updates the chats list.
- [ ] Each account's chats are isolated — a group created from account A
      does not appear in account B's list.

## Chats & messaging (2-member group, DM appearance)

- [ ] On device A, **New chat** → paste device B's npub → Create. Toast
      reports success.
- [ ] Device A sees the new chat in its list with device B's identity
      rendered as the row title.
- [ ] Device B's chat list shows the new group within a few seconds
      without a manual refresh (Welcome flow).
- [ ] Device A sends a message; device B sees it in their conversation
      view within a few seconds. Sender bubble is right-aligned on A,
      left-aligned on B.
- [ ] Reverse direction works too.
- [ ] Force-quit + relaunch device A; conversation history reappears
      from local SQLCipher storage.
- [ ] Send a message long enough to wrap and expand it with **Read more**:
      body text uses the bubble's available width, metadata remains trailing
      below it, and the visible timeline position does not jump.
- [ ] Reply to a very short message with a long response. The response can use
      the same width as an ordinary long message, including after **Read more**.
      Check sent and received replies on iPhone and iPad, narrow windows, larger
      text, dark mode and right-to-left layout. Short responses stay compact;
      quoted previews fill the bubble width within their normal inset, and media
      captions remain inside their bubbles.
- [ ] Reply with a voice note, with and without a caption, on iPhone and iPad.
      A short quoted preview stays compact below the audio player; a long caption
      can widen the response, and the preview fills that response's width.
- [ ] Enable link previews and reply with a link in a narrow iPhone window.
      Once loaded, the link card fits inside the reply bubble without clipped edges.
- [ ] Reopen a long conversation containing multiple wrapped messages and
      media rows: the latest messages are visible immediately at the bottom;
      the timeline never opens blank or requires a scroll gesture to recover.
- [ ] In a conversation with more than 100 messages, reopening at the bottom
      does not load older pages offscreen. Scroll to the top to load history,
      then back down through newer pages; both edges load again after leaving
      and returning. Images finishing layout keep the bottom pinned unless
      you have deliberately scrolled away to read older messages.
- [ ] Open a chat with unread history: the unread divider is aligned at the
      top. Open a fully-read chat: the latest-message sentinel is aligned at
      the bottom. Neither entry path flashes or later jumps to another anchor.

## Draft conflicts and send recovery

- [ ] With a conversation open, update its draft through another editor sharing
      the same MDK store. Editing the original composer must offer conflict
      resolution and preserve both drafts until a choice is made.
- [ ] Interrupt connectivity during a draft send. A later delivery error must
      not add a locally retryable duplicate beside the MDK message. Reopen the
      conversation: an unaccepted draft remains available; an accepted message
      stays in the timeline without restoring its submitted composer.
- [ ] Leave a draft with a photo in a chat, open it and send on a slow
      connection, then go back to Chats before the upload ends. The row shows
      “You: …” for the sent message instead of “Draft: …”, and does not flash
      the draft back when the send is accepted. Make a send fail before
      acceptance (offline upload): the row returns to “Draft: …” and reopening
      the chat restores the draft. On iPad, type a new draft after sending: it
      shows as “Draft: …” once saved, even with the same text.

### Oversized attachments and text

Generate fixtures with `python3 scripts/make-size-limit-fixtures.py <dir>`,
then AirDrop or drag them into Files on the device or simulator.

- [ ] Attach `at-limit-exactly-50MiB.pdf` with a caption and send. It uploads.
- [ ] Try to attach `over-limit-50MiB-plus-1-byte.pdf`. The picker rejects it
      with “That attachment is too large to send.” and the typed text stays.
- [ ] Attach `under-local-limit-45MiB.pdf` with a caption, on a media server
      whose upload cap is lower. On rejection, “Attachment too large” explains
      it was removed; the caption is back in the composer with any other
      attachments, no failed bubble remains, and a text-only Send works once.
- [ ] Repeat the previous step, but type a new message before the upload fails.
      The new text is untouched and the failed bubble keeps the original.
- [ ] After a restored rejection, leave and reopen the conversation. The
      caption is still in the composer and the rejected file is not.
- [ ] Paste `message-over-limit-8001-chars.txt` into the composer. It is capped
      at 8000 characters; `message-at-limit-8000-chars.txt` sends as-is.
- [ ] Interrupt connectivity during an attachment send. An uncertain outcome
      never restores the composer, so no duplicate can be sent.

### File-backed media upload (MarmotKit 0.13.0)

Videos, documents and any batch of 4 MiB or more upload from a protected
temporary file through `uploadMediaFiles`; small photos and voice notes keep the
byte-array path.

- [ ] Send a single 30–50 MiB video. The pending bubble's spinner becomes a ring
      that fills through preparation and upload; the video then delivers and
      plays on a second device.
- [ ] Send two videos together. The bubble keeps the plain spinner and both
      deliver.
- [ ] Attach a large video, then remove it from the composer while it is still
      pre-uploading. Nothing is sent, and a later send of another file works.
- [ ] Forward a received video to another chat. It arrives and plays there.
- [ ] After these sends, `tmp/WhiteNoiseMediaUploads` in the app container
      (Xcode > Devices > Download Container) holds no leftover files.

## Conversation keyboard avoidance

- [ ] Open a conversation at the latest message and tap the composer. The
      composer and bottom of the timeline stay above the keyboard; the final
      message remains visible without manually scrolling. Check this immediately
      after opening the chat, without first nudging the timeline to its bottom.
      The timeline moves smoothly with the keyboard instead of snapping; check Reduce Motion
      with the system keyboard transition as well.
- [ ] Open the attachment menu, dismiss it, and focus the composer again.
      Repeat with a multiline draft and while reading older messages. Keyboard
      presentation must preserve the reading position and leave no covered rows.
- [ ] Dismiss the keyboard interactively and reopen it. Check both portrait and
      landscape, and iPad with software and hardware keyboards.

## Avatar loading

- [ ] With default download settings, check an accepted direct chat, a member
      of an accepted group and a person you follow. Use profile pictures on
      public HTTPS hosts outside the default servers. The pictures load without
      a tap in Chats, the conversation and the corresponding profile.
- [ ] Choose a group member with a known directory picture who is absent from
      the loaded messages. Check their picture in Group Info, the @-mention
      picker and their profile. Set Chat Avatars to Off and confirm a tap on
      their profile reveals the picture. Restore default settings.
- [ ] For an uncached picture held by policy, tap the hand badge once. The
      picture appears on the same screen when the download finishes. Revisit
      the accepted chat, then quit and reopen offline. The stored picture
      appears without tapping again. Repeat for one member on their profile
      and check that another held member still needs a tap.
- [ ] Set Chat Avatars to Contacts and Chat Attachments to Accepted Chats,
      then try the reverse. MDK shares a sender policy across those settings,
      so even an in-scope avatar can be held. Check that a tap in the chat or
      member profile loads that picture without allowing automatic attachments
      from a restricted sender. Open the full-size picture and check sharpness.
- [ ] A blocked peer has no load badge. A pending invite makes no automatic
      request before a tap. Switch to a second account and check that the
      first account’s tap has granted it no access to the picture.

## Conversation back navigation vs. swipe-to-reply

- [ ] Open a long-running agent conversation from Chats while its avatar is
      already visible. The avatar stays visible while the first timeline
      window loads, and the chat-list controls retain their normal navigation
      animation. Repeat with a short chat, Back, completed
      and cancelled swipe-back gestures, and search results on iPhone and iPad.
- [ ] Change the peer's avatar, then reopen the conversation. The new native
      projection wins; a removed avatar stays a placeholder. Switching profiles
      or erasing app data must not reuse another account's decoded avatar.

UIKit decides the final recognizer and keyboard ordering here, so these checks
have no XCTest UI coverage. Run them on a notched or Dynamic Island iPhone, on
both the iOS 18.0 deployment target and the newest installed iOS.

- [ ] Open a chat, tap the composer so the keyboard is up, then swipe back
      from the leading screen edge and complete the pop. The chat list
      appears with no keyboard, composer pane, or reply preview flashing
      behind or after the transition.
- [ ] Repeat with a reply already staged (swipe a message to reply, keep the
      preview visible): completing the edge pop returns to the chat list with
      no reply-preview or keyboard flash, and no message row animates as if
      swipe-to-reply had fired.
- [ ] Start the edge swipe over a message bubble and complete it. The row
      under the finger must not slide right or show the reply arrow.
- [ ] Type a draft, attach a photo, stage a reply, focus the composer, then
      start the edge swipe and release it back to cancel the pop. You stay in
      the chat with the same draft text, the same attachment, the same reply
      target, and the keyboard back up.
- [ ] Cancel an edge swipe with the keyboard **down**: you stay in the chat
      and the keyboard stays down. No reply target appears.
- [ ] Swipe a message to reply starting well away from the leading edge
      (mid-bubble): the reply preview appears and the keyboard comes up once.
- [ ] Tap the header back chevron with the keyboard up: same result as the
      completed edge swipe — no keyboard or reply UI behind the pop.

## Chat-list search

Chats is the root of its navigation stack, so a search surface without a
visible exit cannot be escaped except by force-quitting. The bar is app-drawn
on every version, because `SearchFieldPlacement` has no bottom option before
iOS 26 and UIKit takes over the navigation bar when a native field activates.

- [ ] In each scope (Chats, Unread, Archived, Left), tap **Search**: a search
      bar rises from the **bottom** with the keyboard, carrying the field and
      an **✕** beside it. The magnifier leaves the trailing toolbar; Profile,
      Filter and New Message stay put. Repeat with an empty list and with a
      query that matches nothing.
- [ ] No navigation-bar drawer and no **Cancel** word on either version.
- [ ] On iOS 26 the field pill and the ✕ are Liquid Glass: chat rows are
      visible refracting through them, both react to touch, and they read as
      one piece of glass rather than two separately sampled ones. On iOS 18
      they are the material capsule and the filled 44pt circle.
- [ ] Scroll the list while search is open: content passes under the glass
      without a hard edge or a second fade appearing.
- [ ] Tap the **✕**: the keyboard drops, the query clears, the bar goes away,
      and the magnifier is back with the scope unfiltered.
- [ ] Type a query, then tap the field's **⊗** clear button: the query empties,
      the bar stays up, and the field keeps focus.
- [ ] Swipe the list to dismiss the keyboard: the bar and its ✕ stay visible
      and still work. Tap the field to bring the keyboard back.
- [ ] Search, tap a result: the conversation opens; on **Back**, search is
      closed and the ordinary toolbar is showing.
- [ ] Search, then change scope from the Filter menu: the bar stays up and the
      query filters the newly selected scope.
- [ ] Enter selection mode while search is active: the selection bar takes the
      bottom inset and the search bar does not stack underneath it.
- [ ] Search, background the app, foreground it: the bar is still up and the ✕
      still exits. Force-quit and relaunch: search is closed.
- [ ] Search, then switch profiles from Settings: the new profile's list is
      unfiltered with search closed.
- [ ] Tap **Search** again while it is already open: the typed query and the
      keyboard survive.
- [ ] With VoiceOver on and Dynamic Type at an accessibility size, the ✕ reads
      out as **Close search**, is reachable, and keeps a 44pt target.
- [ ] In the Unread scope with unread chats, **Read All** and the search bar
      do not overlap or clip each other.

## GIF search and remote playback

- [ ] With a local `GIPHY_API_KEY_WHITENOISE_IOS` configured, open the
      composer **+** drawer and choose **GIF**. The sheet explains the GIPHY
      network disclosure and shows the required GIPHY branding.
- [ ] Search for a phrase containing spaces or punctuation, choose a result,
      and confirm visible search tiles begin looping promptly. Choose a result
      and confirm it sends as one message whose bubble loops without sound.
- [ ] Under Lockdown Mode (or with Settings → Privacy & Security → Remote GIFs
      set to Off), opening a chat does not contact or load the GIF. Tapping
      **Load GIF** loads and loops it; the chat-list preview says
      **GIF via GIPHY** instead of exposing the media URL.
- [ ] Set Settings → Privacy & Security → Remote GIFs to Contacts or Accepted
      Chats and confirm matching received GIFs load on opening a chat. Set it
      back to Off and confirm the tap-to-load behavior returns.
- [ ] Reply to a message and choose a GIF. Confirm the reply context remains
      attached and the GIF bubble renders without shifting nearby rows.
- [ ] Send landscape, square, and portrait GIFs. Confirm each follows its
      source aspect ratio, meets the bubble's rounded edges without
      letterboxing, and loads visibly sharper than its search thumbnail.
- [ ] With no GIPHY key configured, the GIF drawer action explains that search
      is unavailable and no network request is made.

## Markdown rendering

- [ ] Send `**bold** _italic_ ~~strike~~ \`code\``: both sides render
      styled text (no literal asterisks); the sent bubble stays white-on-
      gradient, received stays primary-on-gray, in light and dark mode.
- [ ] Send a fenced code block, a `> quote`, a bulleted + numbered list,
      and a `- [x]` task list: block chrome renders (code background,
      quote bar, markers) and the bubble does not balloon to full width.
- [ ] Make list items and formatted lines long enough to wrap: no text is
      clipped at the trailing edge before or after expanding the message.
- [ ] Send `[label](https://example.com)`: link is underlined; tapping
      opens Safari; long-press on the bubble still opens the actions
      sheet.
- [ ] Send `[x](javascript:alert(1))`: renders as plain text, nothing
      happens on tap.
- [ ] Send a message with an image attachment plus a markdown caption:
      caption renders styled under the media grid.
- [ ] Chat list row and reply quote show the message with markdown
      syntax stripped (`bold text`, not `**bold** _text_`).
- [ ] An npub mention of a group member renders as bold `@Display Name`
      and opens their profile on tap; an unknown npub shows the truncated
      `@npub1…` form (and upgrades to the name once the profile fetch
      lands); a `nostr:note1…` reference renders monospaced and inert.
- [ ] Chat-list preview and reply quote show `@Display Name` for
      mentions, not the npub.
- [ ] Send `<t:1767225600> <t:1767225600:t> <t:1767225600:F> <t:1767225600:R>`:
      each renders as a subtly tinted time in the device's language, date
      order and time zone (`F` includes the weekday; `R` reads like
      "9 months ago"); `<t:1767225600:x>` and `` `<t:1767225600:R>` `` stay
      literal. With VoiceOver, the paragraph offers "Exact time" with the
      full date and time under More Content.
- [ ] Send `<t:N:R>` where `N` is a couple of minutes ahead
      (`date -v+2M +%s`): while the bubble is on screen it counts down
      ("in 2 minutes", "in 1 minute", "in 50 seconds", "now",
      "10 seconds ago") without scrolling or reopening the chat. It stops
      updating while scrolled off screen or backgrounded and is current again
      when it returns.
- [ ] With such a chat open, change Settings → General → Date & Time
      (24-Hour Time, Time Zone) and the region or in-app language, then return:
      every timestamp in the open chat, its reply quotes and the chat list
      re-renders in the new format without reopening the chat. Messages
      without timestamps do not flicker.
- [ ] The chat-list preview, reply quote and notification for a message with
      `<t:…:R>` show an absolute date and time, never a relative phrase or the
      raw `<t:…>` syntax.

## Groups (3+ members)

- [ ] From Group Info, open another member's profile. Message, New Group,
      and Add to Group retain the three-button row and use matching neutral
      colors in light/dark mode, including accessibility text sizes.
- [ ] Add to Group opens even before group loading completes. Verify the
      loading indicator, retryable load error, and explanatory empty state.
      Eligible groups require admin membership and must not already contain
      the person. After adding them, reopening the picker excludes that group.

- [ ] Device A creates a 3-member group (B + C). Roster on A shows
      all 3 members. Group renders by name (not DM-style).
- [ ] B and C both see the group within a few seconds.
- [ ] B sends a message; A and C both receive it; the sender bubble
      shows B's display name (when projected via kind:0).
- [ ] A invites a 4th member (D); A/B/C see the roster grow plus an
      inline row that says who added D.
- [ ] Group Details: an admin can add members using npub/hex/profile
      links, promote a member, remove admin status, and remove a member.
- [ ] Group Details: a non-admin sees the member list but no add/manage
      controls.
- [ ] Non-admin disappearing-message controls: in a 3+ member group with a
      non-admin account, open Group Info (both with disappearing messages Off
      and with an active timer such as 1 day). Verify the header Disappearing
      item is visually read-only without relying only on opacity or color
      (dashed ring + lock badge + compact current duration), never opens the
      editor or triggers haptics/loading on tap, and the Settings row shows the
      current duration with "Only admins can change this." and no chevron.
      Verify live promotion to admin enables both controls without reopening
      Group Info, and live demotion while the retention editor sheet is open
      dismisses the sheet and reverts both controls to read-only. Confirm an
      ended/disbanded group shows read-only status without the admin-only
      explanation, and a 2-member direct message still allows editing
      disappearing messages. Check Light/Dark mode, Increased Contrast,
      Differentiate Without Color, Bold Text, accessibility Dynamic Type (AX3),
      compact iPhone, iPad, RTL, a verbose localization (such as German),
      VoiceOver (announced as static text with duration and admin-only reason,
      no Button trait), and Voice Control (not numbered as a tappable button).
- [ ] Group Details: an admin who isn't the last admin leaves directly (MDK
      steps them down); the last admin cannot leave or step down until another
      admin exists.
- [ ] Blocked leave (MDK demotes a nonlast admin itself and leaves
      directly): admins A and B leave at
      nearly the same time with A offline, so A's pending leave becomes the
      last active admin's. A reconnects: the Chats row still reads Leaving,
      Group Details and the composer say "Can't leave: you're the only admin",
      and Cancel Leaving rejoins the chat on that device (A can send again;
      nothing is published). A Cancel tap after the leave stopped being
      blocked warns "This leave is no longer blocked." and refreshes.
- [ ] D launches the app and sees the group materialize without manual
      refresh.
- [ ] A removes C; C loses access; A/B see the system row.
- [ ] A leaves the group; B/C see the system row; A's row vanishes
      from their Chats list.

## Settings & profile

- [ ] Compare public profiles from New Chat search, Chat Info → About, group
      members, blocked users, and QR/profile links with the prototype: one-third
      width avatar, name, centered bio card, verified address and compact npub,
      then grouped Groups in Common/Add to Group, Follow/Unfollow, and Block.
      Message is a full-width primary action below, omitted in Chat Info → About.
      Nickname is editable in the action card; when set, the header also shows
      the published profile name. The own-profile edit form stays unchanged.
      No banner, Create Group, website, or Lightning address appears.
- [ ] Groups in Common shows overlapping avatars and opens a separate group list
      with names/member counts and Add to Another Group. Direct-message chats do
      not appear here. Invite a peer and verify the shared/available lists refresh.
      Add to Group remains a separate action with zero or many groups in common,
      while loading, and after a failed lookup. Its picker explains empty/error
      states and only offers eligible groups.
- [ ] On first profile/Chat Info load, the groups row shows progress until the
      result is known; a failed lookup offers Retry. Refresh or background and
      foreground the same profile: Groups in Common keeps its previous result
      while loading. Switch account or peer: the previous result is cleared.
- [ ] Chat Info stays separate: shared identity header, About/Mute/Disappearing/
      Search controls, grouped relationship actions, Shared in Chat category links,
      and Chat Actions. Mute's menu retains Notifications. Verify categories,
      archive, leave confirmations, and group moderation still operate normally.
- [ ] Review on iPhone and iPad in light/dark and large Dynamic Type: no clipping,
      readable names/bio, copyable npub, and reachable actions. Check VoiceOver
      order, action names, verified-address badge, and copy confirmation.
- [ ] Follow/unfollow a person from each entry and from Chat Info. The action reflects
      the saved follow relationship after reopening; failed loads offer Retry and
      failed publishes retain the previous state. Other accounts stored on this
      device still show the Follow and Block rows, disabled under the current
      eligibility rules. Developer integration must enable these cases only after
      resolving that policy; UI visibility must not imply a successful mutation.
- [ ] From a fresh account with no published follow list, try Follow and
      reopen the profile to verify persistence. If MDK returns
      `FollowListUnavailable`, the alert explains that the relay follow list is
      unavailable and suggests checking connection/relay settings; the previous
      relationship remains unchanged. Escalate a persistent fresh-account failure
      to MDK integration rather than treating the UI error copy as a backend fix.
- [ ] A blocked peer retains the full action card: group rows stay browsable but
      Add to Group / Add to Another Group are disabled; Follow is disabled;
      Unblock remains available; and Message stays hidden until unblocked. With a
      blocked peer who shares at least one group, Groups in Common opens its list
      and a group opens its chat.
- [ ] Switch accounts or suspend/resume while follow state is loading or saving;
      an old completion must not change the new account's displayed relationship.
- [ ] Leave and reopen a profile while its Nostr address is being verified; a
      cancelled lookup retries. Removing/changing the address or switching the
      target account never restores a stale verified badge.
      Repeat in direct Chat Info, including scrolling its identity section offscreen.
- [ ] Switch accounts during an invitation, group lookup, Message action, or
      Block confirmation. Old work must not navigate, announce success, or act
      on the replacement account. Invitation failures remain visible even if
      the eligible-group list becomes empty.
- [ ] Set, edit, and clear a nickname from public profiles and direct Chat Info.
      Chat titles, search, mentions, profiles, and sender-revealing notifications
      use the active account's private nickname; clearing restores the profile
      name. Generic notifications still hide the sender. Switch accounts while
      editing: the old draft must not be saved under the replacement account.
      Existing saved nicknames remain available. Blocked-peer actions remain gated.

- [ ] Settings → AI Agents shows the introduction, Hermes, OpenClaw, OpenCode,
      Codex, and manual setup. Expand/collapse each prompt and copy it; pasted
      text matches the preview and contains the active profile's public npub.
      The selected connector's title and subtitle stay fixed while the prompt
      opens below them. The npub copy control has no pill background.
- [ ] Switch profiles and reopen AI Agents: prompts and Copy npub use the newly
      selected profile. The documentation link opens the MDK connector guide.
- [ ] Check AI Agents in light/dark appearance and large Dynamic Type. Long
      prompts remain readable and selectable, and VoiceOver identifies each
      connector's show/hide and copy buttons. Manual setup refers to New Chat.

- [ ] Settings → account row → **Edit**: filling in display name + about and
      tapping **Done** shows a success toast. There is no **More** section and
      no picture/banner URL fields; an existing banner survives the republish.
- [ ] In that editor, **Add Photo**/**Change Photo** opens the same menu as Sign
      Up (Photos, Files, Find Image on Web, and Remove Photo once one is set).
      Photos and Files show the public-avatar alert first, then the crop editor;
      the avatar updates after the upload and **Done** publishes it.
- [ ] After publish, the profile name appears in conversation sender
      labels for that account on a fresh device.
- [ ] Settings → Relays: adding `wss://…` or `ws://…` accepts, publishes
      through Marmot, and refreshes the published NIP-65/inbox
      lists; other schemes reject.
- [ ] Settings → Identity: tapping the Public key and npub rows copies the
      full value and shows the inline **Copied** state.
- [ ] Settings → QR button opens **My Code**; tapping the npub copies it,
      the share button shares a `whitenoise://profile/<npub>` link, and
      Scan QR Code routes a valid profile QR to the profile sheet.
- [ ] Settings → Sign Out uses the single confirmation sheet. Wiping removes
      the profile and local keys; retaining data keeps them available for sign-in.
      Remaining signed-in profiles go to the chooser; otherwise show Welcome.
      Settings → Delete Profile opens a full-page deletion confirmation
      with the same destructive operation and post-deletion routing.
- [ ] Group Details → Set/Edit group image rejects non-HTTPS, localhost,
      private-address, and invalid URLs; a public HTTPS image URL previews
      and saves.
- [ ] Group Details → Set/Edit group image → Search the web shows the
      DuckDuckGo/image-host disclosure, returns selectable results, and
      saves the selected public HTTPS result.

## Privacy, audit, and telemetry

- [ ] First-launch consent follows the checks above. Existing saved choices
      survive profile switches; scope changes require fresh explicit acceptance.
- [ ] Settings → Privacy & Security → Diagnostics & Improvements: **Share usage
      and diagnostics** persists without restarting the runtime. Saved consent
      is separate from each exporter's current readiness.
- [ ] **Share Diagnostic Logs** creates local files after activity. Turning it off
      retains files; **Clear Diagnostic Logs** clears them independently.
- [ ] Switch profiles and background/relaunch: both diagnostics choices remain
      device-wide. Enable/disable each independently without restarting the runtime.
- [ ] With configured credentials and logging enabled, verify v5 audit records
      reach Loki (`{service_name="whitenoise-audit"}`) via
      `otlp.whitenoise.chat/v1/logs` after MDK's batching window. The receiver's
      v5 contract pin must match the bundled MDK, or batches are refused and
      retried. Toggle off and verify later automatic passes stop.
- [ ] Verify metrics reach `otlp.whitenoise.chat/v1/metrics` with the shared
      metrics token and the correct `deployment.environment.name` per flavor, and
      separate Aptabase applications. The audit and metrics tokens are separate.
      Inspect persisted synthetic staging events, not just HTTP success; never
      copy keys.
- [ ] Verify operator/retention disclosure against the deployment and run
      `scripts/check-analytics-release-config.py <built-app/Info.plist>` for each
      flavor. The development fallback text is not a distribution-ready policy.
- [ ] Rapid background/foreground with a stalled collector still releases storage.
      Frozen notification runtimes emit no analytics. Revocation clears queued
      observations; re-enabling rotates diagnostic identity. See
      `docs/usage-diagnostics-integration.md` for rollout gates.
- [ ] Settings → Developer Tools: Developer mode reveals Streaming debug and
      **Open Diagnostics**. Disabling it leaves both diagnostics preferences intact.
- [ ] With Developer mode on, Group Details → Export Conversation
      Transcript opens the share sheet for a JSON file; dismissing the
      share sheet removes the temporary export file.

## Concurrent group changes

- [ ] With MarmotKit 0.9.19, exercise concurrent group updates from two members.
      A superseded change that MDK reissues needs no banner. Other outcomes show
      **Review group changes** without requiring Developer Tools to be open.
      Check invitation/removal guidance and the current chat membership before retrying.
- [ ] Background and foreground during recovery: the event observer follows the
      current runtime. Signed-out profiles and events from a released runtime
      must not show notices. Diagnostics includes the change kind and recovery outcome.

## App lock

Run on a device with a passcode set (and Face ID/Touch ID enrolled for the
biometric paths); the simulator can fake enrollment via Features → Face ID.

- [ ] Settings → Privacy & Security: enabling **Require Face ID** prompts
      for authentication first; cancelling the prompt leaves the toggle off.
- [ ] With the lock enabled, opening the app switcher covers the app's
      card with the splash-style shield; no chat content is visible.
- [ ] With Auto-lock **Immediately**, backgrounding and returning shows
      the locked shield and auto-prompts Face ID; unlocking reveals the
      app in its previous state.
- [ ] With Auto-lock **After 1 minute**, backgrounding and returning
      within a minute skips the prompt; returning after a minute locks.
- [ ] Cancelling the unlock prompt keeps the shield up; **Unlock** retries
      authentication. Content underneath (sheets included) stays hidden.
- [ ] Force-quit + relaunch with the lock enabled starts locked regardless
      of the Auto-lock setting.
- [ ] While locked, a tapped notification still routes to the right chat
      after unlocking.
- [ ] On a device without a passcode, the toggle is greyed out with the
      explanatory description.

## Screen privacy

- [ ] Enable **Hide Sensitive Content** in Privacy & Security. Background
      the app from a conversation, a QR sheet, and a full-screen cover: the app
      switcher shows only the privacy cover. Returning restores the same content.
- [ ] With the setting on, start screen recording or mirroring: once iOS reports
      capture, the cover hides the content on both the device and the recording.
      Stop capture and confirm content returns without relaunching.
- [ ] Ordinary screenshots remain possible, as the toggle description explains.
- [ ] With the setting off, recording and the app-switcher preview work normally
      unless the separate app-lock setting requires its own shield.
- [ ] Repeat with app lock on/off, authentication prompts, rotation, large text,
      VoiceOver, and iPad windows. The cover never steals keyboard focus and does
      not expose a sheet while transitioning to the background.
- [ ] Sign-out of the last profile and reactivation from Settings → Profiles
      restores live foreground notifications (send a message from another
      device) and disappearing-message sweeps without relaunching.

## Per-chat notification controls & avatars

Run with a second device sending into a shared chat; native push enabled on
the test device.

- [ ] Chat details → Notifications shows All messages / Only mentions /
      Nothing; the chosen mode persists and the details row summarizes it
      (On / Mentions / Muted).
- [ ] "Only mentions": a plain message from the second device arrives
      silently (no banner/sound, lands in Notification Center); a message
      @-mentioning you banners normally.
- [ ] "Nothing" behaves like mute; the chat-list swipe Mute/Unmute stays in
      sync with the details picker.
- [ ] Mentions in muted chats (two devices, native push on): on device B mute
      a shared chat three ways in turn — swipe Mute → 1 Hour, Mute → Always,
      and Notifications → "Nothing". With Settings → Notifications → Mentions
      in Muted Chats ON (the default on a fresh install and on upgrade), device
      A sends a plain message and then one @-mentioning B, with B foregrounded
      on the Chats list, foregrounded in a different chat, backgrounded, and
      force-quit. Only the mention notifies, with sound, in every state; the
      plain message stays silent (foreground: no banner; background/killed: a
      quiet Notification Center entry at most). With B viewing the muted chat
      itself, neither shows a banner. The mute picker message and the
      "Nothing" footer say mentions still notify.
- [ ] Repeat with Mentions in Muted Chats OFF: neither message notifies in any
      state, the mute picker and "Nothing" footer drop the mention sentence,
      and turning Local Notifications off disables the toggle. After a 1 Hour
      mute expires, both messages notify normally whatever the toggle.
- [ ] With local notifications OFF and native push ON, an incoming message
      produces no audible banner — the generic record lands quietly in
      Notification Center (#675). Currently expected to FAIL (audible generic
      banner): the engine discards suppressed records and reports the wake as
      an unattributable empty collection, which stays audible by design. Gated
      on mdk#888.
- [ ] Message notifications render the sender's avatar (or an initials
      monogram) via communication notifications, in both DMs and groups;
      group notifications keep the group name alongside the sender.
- [ ] A sender with no profile picture still notifies normally (monogram);
      a hostile/invalid picture URL never delays delivery.

## Notifications

- [ ] Settings → Notifications: enabling Local notifications prompts for
      system notification permission and persists the enabled state.
- [ ] Settings → Notifications: enabling Native push requests an APNS token,
      syncs a redacted token fingerprint, and does not expose the raw token.
- [ ] On an optimized device build, turn Native push off and back on. Both
      operations complete without a cancellation error, registration returns,
      and the enabled setting survives leaving Settings and relaunching the app.
- [ ] Settings → Notifications → Preview starts on Generic on a fresh install
      and on upgrade, and the example row matches the selected option.
- [ ] With Preview set to Sender and Message, a message from device A while
      device B is outside the app produces a generic APNS wake that the
      Notification Service Extension rewrites into sender/message text.
- [ ] With Preview set to Sender Only, the same notification names the sender
      (avatar still rendered) and its body says only that an encrypted message
      arrived — on the Lock Screen, in the banner, and in Notification Center.
- [ ] With Preview set to Generic, that notification reads
      "White Noise / New encrypted message" with no sender name or avatar, and
      an offline backlog delivers only generic extra notifications.
- [ ] Put device B in Airplane Mode outside the app, send five messages to it
      across two chats from device A, then turn Airplane Mode off. The wake
      plays one sound and shows one banner. The other messages appear
      silently in Notification Center, stacked under their chats, each with
      its own preview and actions.
- [ ] Turning Local Notifications off disables the Preview options; the
      selection survives the app being force-quit and relaunched.
- [ ] The app-icon badge increases to the locally computed unread total after
      that background push; the generic Transponder/APNS payload contains no
      account identifiers or unread count.
- [ ] Reading the message in-app, or using the notification's Mark as read
      action, decrements or clears the app-icon badge without requiring a
      relaunch.
- [ ] With two signed-in accounts, the app-icon badge reflects their combined
      unread total and foreground account switching does not reset it.
- [ ] Tapping that notification opens the matching chat for the matching
      account.
- [ ] With device B outside the app, have an admin remove B from a group,
      promote B to admin, and remove B's admin role in separate groups. Each
      change produces the matching local notification copy, opens the correct
      chat when tapped, and offers no Reply or Mark as read actions.
- [ ] Sending a message in a chat that device B is already viewing does not
      show a duplicate local banner while the app is foreground-active.
- [ ] A generic APNS wake with no local notification update shows a coherent
      generic fallback notification, not a blank title/body.
- [ ] Replying from the notification (long-press → Reply) while the app is
      fully backgrounded delivers the reply, marks the notified message read,
      and dismisses the conversation's notifications; reopening shows the
      reply in place. A failed reply surfaces the "Reply not sent" fallback.
- [ ] Marking read from the notification while backgrounded clears the
      conversation's notifications and unread badge. (Both action paths run on
      a short-lived frozen-cursor runtime that must not disturb the suspended
      app runtime — after the action, backgrounding stays clean and a later
      foreground resume still catches up normally.)

## Diagnostics

- [ ] Settings → Privacy & Security → Developer mode → Open Diagnostics.
      **Live** indicator pulses green.
- [ ] Send to self creates a 1-member group and logs the send-to-self
      line in the event log.
- [ ] Clear empties the log; turning Developer mode off hides the
      diagnostics entry.

## Lifecycle / backgrounding

- [ ] Background the app (Home/app switcher) and leave it for ~30s, then
      reopen: it resumes without relaunching (chats/messages still bound,
      no onboarding screen).
- [ ] Repeat the background/foreground cycle several times in a row: the app
      never crashes on backgrounding (regression for the `0xdead10cc`
      suspension kill — the runtime must release its shared-container SQLite
      storage on background and rebuild it on foreground).
- [ ] After resuming from background, sending a message and receiving one
      both still work (the runtime restarted, not just woke a dead handle).

## Offline / failure

- [ ] Turning off Wi-Fi mid-conversation: sending a message shows an
      error toast; reconnecting and tapping send again succeeds.
- [ ] Invalid recipient npub in **New chat** surfaces an error toast
      and stays on the sheet.
- [ ] A failed Create/Invite shows the operation title and readable error details
      in toasts and inline messages, without `MarmotKitError.Runtime(details: ...)`
      wrappers. The selection stays available for retry. Expanded diagnostics
      also omit the wrapper and redact private-key-shaped input.

## Accessibility & visual

- [ ] Dark Mode (Settings.app → Display) renders all screens correctly
      with no white-on-white text.
- [ ] Dynamic Type (XL): chat rows, conversation bubbles, settings
      cells all scale; no truncation that hides actionable text.
- [ ] Visual material: on iOS 26, navigation bars and the composer use Liquid
      Glass; on iOS 18, the composer uses the material fallback with no
      flat-white toolbar.
- [ ] VoiceOver: every primary action has a label (compose, send,
      group details, account switcher).

## Developer Key Packages

- With a single current package, Developer Tools → Key Packages shows its identifier, published time, size, and Publish New Key Package. No relay list or maintenance block appears.
- When a different package for this profile is found on relays, Other Key Packages on Relays appears below the current-package controls, with publication details and sanitized relay addresses. Include an older package still owned locally; local-only retained packages should remain hidden.
- Relay echoes of the current key material must not create additional rows, even when the publication event differs. A newer relay timestamp must not change which package is shown as current.
- Publish New Key Package refreshes the current row after success. An error remains actionable; a missing lifecycle or failed read must not promote an arbitrary relay package to current.
- Swipe-delete remains available for additional relay packages. Refresh and switch profiles; neither action should show another profile's packages.


## MDK 0.9.20 recovery and presentation

- On disposable upgraded profiles, verify cached DM names/avatars remain stable
  offline; profile/title changes update, while unread, pin, and archive changes
  appear even with the same presentation revision. Switch profiles during a
  pending list subscription and rapidly background/resume; no old rows return.
- Simulate a recovered group branch. Review the authenticated inviter before
  confirming rejoin; saved history remains. Decline removes only the selected
  offer. Change local group state while confirmation is open: the stale approval
  fails and requires a newly reviewed offer. Advisory sync failure must not
  disable sending or change membership. Pending re-invites retry without host
  publication; exhausted ones direct the user to invite again.
- Use disposable corrupt/exhausted onboarding checkpoints. Sign In exposes an
  explicit recovery action, explains latest-only evidence/sign-out, and requires
  entering the private key again. Verify an old revision/epoch cannot approve a
  fresh attempt. Cancel while approved publication is pending and begin again.
- Under consent, send text/media and receive a new message in a visible chat.
  Diagnostics should show host message-visible timings only after layout. Loading
  history, duplicate visibility callbacks, and work started before consent must
  not add samples. Revoke sharing or switch profiles before layout; late samples
  must be dropped. Confirm backend transport timings are not duplicated by iOS.

## Host preparation timings

- [ ] After upgrading from an empty custom registry, existing usage grants require
      renewed consent. Declining leaves both built-in usage and custom timing
      observations disabled; diagnostic-log consent stays independent.
- [ ] Exercise inbox, timeline, composer parsing, and camera/library preparation.
      Verify staging aggregates use the registered stage names with bucketed
      elapsed/outcome properties and MDK's aggregation metadata.
- [ ] Exercise successful, failed, cancelled, and partially accepted media batches.
      Empty selection creates no preparation observation.
- [ ] Revoke consent or switch profiles while preparation is running; old work
      produces no observation. Confirm timings do not replace visible-frame
      milestones or imply relay acceptance/recipient delivery.

## Permission and App Store submission checks

Follow [app-store-permissions.md](app-store-permissions.md) for localized system
prompts, signed-archive validation, native SDK privacy manifests, export
classification, and the privacy-policy/disclosure checks before distribution.

## MDK master projections and developer reset

Local adoption checkpoint: `dcb3c1c3772ab52187b92932382019231188c814` (matching
locally generated Swift and binary). A published matching pin is required before
committing/shipping the binding update.

- [ ] Browse an account with more than 200 chats. Page forward and backward;
      the visible row keeps its pixel position when earlier rows are discarded.
      Receive a message that reorders a row and remove/archive the visible anchor.
      Verify retained/recovered anchors, pull-to-refresh, and Return to newest chats.
- [ ] Switch Chats, Unread, Archived, and Left; queued departures and active
      disbands appear in Left. Search finds chats beyond the loaded window.
      Pin reordering includes the entire pin set, and forwarding and Mark all read
      include chats outside the current window. Local nicknames remain visible.
- [ ] Account/app badges count unread messages plus one per manual-only reminder.
      Pending invitations retain their invitation row indicator and add no badge
      count. Check an inactive account, temporary read unavailability, sign-out,
      and repeated background/foreground cycles.
- [ ] View a message/reply containing accepted and rejected attachment siblings.
      Keep the caption and accepted attachments; show an inert unsupported/unreadable
      placeholder at each rejected slot. Downloads and gallery navigation still work.
- [ ] Developer mode → group info → Chat Developer Tools → Delete Local Group.
      Cancel preserves the group. Confirm on a broken active group stops its work,
      removes local history/state and downloaded media caches, and closes the chat.
      Other members are unaffected. An old invitation cannot restore it; a fresh
      invitation created after reset can. Verify a failed reset keeps the group,
      restores the composer/draft, and displays an error.

### MarmotKit 0.10.0 conversation, drafts, and blocking

Use staging and fresh test storage for migration 75; do not downgrade an upgraded
Marmot root. Automated simulator checks do not replace these device checks.

- [ ] Open an accepted chat with unread messages: position at the prepared first
      unread row. Open a notification/reply target: position at that message; an
      unavailable target shows feedback without an endless history-loading loop.
- [ ] Scroll both directions through more than 200 mixed message rows while new
      messages arrive. Retained/recovered anchors preserve the visible position;
      the latest-message button returns directly to the tail. Repeat at 50 and
      200 retained rows and record replacement/layout timings on a physical device.
- [ ] Send identical short messages rapidly, including text sent earlier in the
      chat. Each send retains its bubble through confirmation; an old message
      never acknowledges a new send. Repeat with slow delivery and media.
- [ ] At the bottom of a full 200-row window, stop scrolling, receive another
      message, then send. New rows stay live without leaving and reopening.
      Reading history preserves position; the latest button and sending restore
      tail following. Repeat with the keyboard visible and during deceleration.
- [ ] Simulate slow paging while messages arrive. A rejected revision can retry
      while the edge remains visible; a timed-out admitted page must not advance
      twice. Verify search/reply jumps and first-unread opening separately.
- [ ] Search the retained conversation and continue into older history. Matches
      removed from the window disappear. Back/foreground/account changes retire
      the old receive loop; late results must not change the new screen.
- [ ] Opening and paging alone do not mark offscreen messages read. Visible-message
      acknowledgements update Unread, profile counts, and the application badge.
      Pending invitations contribute exactly once. Check muted, archived, left,
      and blocked cases with both foreground and NSE notification presentation.
- [ ] Type a second draft during a slow send. After acceptance only the sent
      revision disappears; the newer draft survives reopening and relaunching.
      Repeat with media, failed sends, backgrounding, and two editing sessions.
      A conflict preserves local text; both “Keep my draft” and “Use saved draft”
      resolve explicitly. Missing attachment bytes show a load error.
- [ ] Receive a message longer than 1,000 characters with paragraphs, indented
      code, a Markdown link and emoji. Copy it from the message menu and from
      the accessibility Copy action, then paste into a plain-text editor. The
      complete original text, link destination, indentation and line breaks
      survive. Select it with another message and Copy: both full messages stay
      in chronological order with two added line breaks between them, preserving
      any original leading or trailing whitespace. Repeat with a reply, a media
      caption and a completed agent response. Known mentions copy as the readable
      names shown in the conversation, including mentions beyond the first 1,000
      characters. Chat-list and reply previews still use their usual compact
      formatting.
- [ ] Block/unblock from a profile or direct-chat info, then inspect Privacy &
      Security → Blocked Users. Confirmed changes update both screens. An uncertain
      publication offers the same operation again and never claims success.
      Blocking hides the author's messages and prevents direct sending while
      preserving group participation and stored history. Verify cross-device
      delivery and notification behavior with a second test identity.
- [ ] Reactions show the full count and your selected state even when your identity
      is outside the preview. With more reactors or reaction kinds than the bubble
      previews, hold a chip to open Reactions directly with that emoji selected.
      Releasing the hold keeps the count and your selection intact. The overflow
      pill opens All. Compare a single emoji and `+3`: both capsules have the
      same height and minimum width, with 3 pt between neighbors. A longer
      count widens only its own capsule. Tap just below each pill and on either
      side of the gap midpoint to check that the intended reaction opens or toggles.
      With several reaction kinds on a narrow bubble, check that
      the leading tally stays visible even when your less-popular reaction is
      in overflow. Open All to find yours.
      Both views include every reactor. Tap an available emoji
      to add it and tap your sole reaction to remove it. If other reactions of
      yours could also be removed, the chip and quick menu both open details.
      In the sheet, Remove all my reactions clears every reaction you added to
      that message, including kinds outside the preview. Other people’s reactions
      remain. A fast read shows no spinner flash.
      With the sheet open, a reaction added, changed or removed on another device
      (including one outside the two-name preview) updates the list. Removing your
      own reaction updates it immediately. Blocked reactors are not listed. A
      deleted or hidden message shows “No reactions”; a failed read shows Retry.
      Switching profiles or backgrounding/resuming never shows another profile's list.
- [ ] Developer Key Packages shows current and superseded relay events.
- [ ] Without saved acceptance, first-account Welcome shows the agreement notice
      with both policy links alongside **Sign In** and **Sign Up** immediately.
      Opening either policy or dismissing/leaving Welcome without choosing Sign In
      or Sign Up does not accept it. Tapping **Sign In** or **Sign Up** saves
      acceptance and opens that flow directly. Cancelling account setup,
      relaunching, and removing all accounts keep saved acceptance (returning
      Welcome shows no notice); Erase App Data restores the notice. Add Profile
      shows Sign In and Sign Up with no notice, including on older installations
      without saved acceptance, and opening Add Profile does not save acceptance
      on the user's behalf. The Terms of Service link opens
      https://whitenoise.chat/terms and Acceptable Use Policy opens #section-7.

- [ ] In a blocked direct chat, the composer explains “You blocked this user” and
      offers View Profile. Follow it to the profile, unblock via Block or Unblock
      User, and return: the notice disappears and sending resumes once MDK confirms
      availability. An unavailable unblocked chat must not claim the peer is blocked.

## MarmotKit 0.10.1 reporting and avatar adoption

- [ ] In a direct chat, long-press the other person's message: **Report** sends
      only to the White Noise team (no group report), and **Block** offers
      **Block and Report** and **Block User**. Your own messages offer neither.
      Reports are gift-wrapped to the flavor's reports key; nothing appears in
      Chat with support. Confirm with IPF's reader that a staging report arrives
      on the staging key only, carrying just the reported npub, the reason, any
      explanation, and the `report`/`block` label. With relays down, a report
      dismisses with "Saved and waiting to send to the White Noise team." and
      publishes after the next catch-up; repeating it within 10 minutes does not
      send a second report. Block still succeeds or fails on its own.
- [ ] In a build with no valid `WHITENOISE_MODERATION_REPORT_PUBKEY`, direct
      chats offer no Report, groups hide **Send to White Noise**, and Block offers
      only **Block User**.
- [ ] With two profiles on this device (for example after Create Demo
      Environment), the active profile can Block and Block and Report the other
      from a message, its profile and the direct chat's details; neither profile
      is ever offered a block of itself.
- [ ] In a group, Report keeps the group report and adds **Send to White Noise**
      (on by default). If the group report succeeds but the White Noise copy
      fails, retrying sends only the copy. Profile and direct-chat-details Block
      also offer **Block and Report**, which sends the npub only.
- [ ] With two upgraded devices in a group, a non-admin can long-press their own
      or another member's message and choose **Report**. Check the reason picker,
      optional explanation, encrypted-group disclosure, send failure and pending
      delivery feedback. The full actions menu must remain scrollable/reachable
      on a small iPhone and with accessibility text sizes.
- [ ] A reported message shows the report symbol beside its timestamp. All group
      members can open Message Info to see its reports, reporter, report date,
      reason, optional explanation, and dismissed status. Verify live updates,
      pagination, and that changing accounts clears the previous report list.
- [ ] Moderation cards separate report date/reporter from message sender/sent
      time, reuse the message bubble and avatar, and offer side-by-side Dismiss
      and Delete buttons. Check long explanations, media, deleted/unavailable
      targets, large text, dark mode, and VoiceOver on iPhone and iPad.
- [ ] Only active admins see **Group Info → Moderation**. Reports on older or
      personally blocked senders' messages appear using the current message
      projection. New reports and other admins' decisions refresh the panel.
- [ ] **Dismiss Report** removes only that report from the open review list and
      preserves the message, its attachments, and other reports on the message.
      **Delete Message** confirms the destructive action and removes the target
      content on upgraded peers. An unreported message can also be deleted by an
      admin from its long-press menu. A demoted admin cannot submit either action.
- [ ] With relays unavailable, accepted moderation remains visibly pending and
      cannot be repeatedly submitted from the panel. Reconnection applies the
      actual MDK projection; no report or dismissal creates an ordinary chat row,
      unread increment, or chat notification. Older peers may retain content.
- [ ] Scroll chat lists and conversations, open group/contact info and reaction
      details, then reopen offline: MDK-provided avatars remain available. Change
      an avatar on another device and check refresh without a title, unread,
      scroll-position, or pending-message jump. Pending invitations must not load
      remote avatars. Switch profiles and suspend/resume during acquisition;
      another profile's pixels must never appear.
- [ ] Validate the in-place staging upgrade on a physical device with existing
      accounts and groups. MDK 0.10.1 advances account storage migrations; a
      subsequent downgrade is unsupported. No reset or re-import is part of the
      normal upgrade.

## Native pending message ownership

- [ ] Send text and replies with slow relays, including identical consecutive
      messages. Each accepted message appears once under its MDK ID, progresses
      from pending to sent, and never collapses a second local bubble.
- [ ] Send media and verify the native attachment projection takes over after
      upload. Before MDK admission there is no fabricated pending timeline row.
- [ ] Force a definite pre-admission failure: the failed local attempt remains
      available for retry/discard. An uncertain completion must not offer a retry
      that could duplicate a committed message.

## Profile sharing menu

- On your profile QR screen, open Share: both Share Profile URL and Share Profile Picture are available. URL sharing preserves the existing profile link.
- Share Profile Picture with and without an avatar, with a long name, and in light/dark appearance. The exported card includes the White Noise logo, current name/avatar, and a clear QR code. Save/send the image and scan it on another device to open the same profile.
- Check the menu and share sheet on iPhone and iPad, including large text and VoiceOver. Cancel the sheet and share again.
- With an uncached avatar offline, picture sharing shows a recoverable error; URL sharing remains available. Navigating away or changing profiles during preparation must not present a stale share sheet.

## Reading unread history across pages

- Open a conversation with more than 100 unread messages at its unread marker. Scroll down across multiple newer-page spinners, pause at each boundary, and verify the same message stays at the same screen offset when the page loads, including the final page.
- While still reading history, receive a message or let media expand. Neither should jump to the end or mark unseen messages read. At the actual conversation end, new messages should follow normally.
- Confirm that sending a message, also a GIF, sticker, location, user or poll from the **+** menu, and tapping the down arrow still reach the latest message. Check both slow paging and a quick page completion after you lift your finger.

## MarmotKit 0.10.2 attachments and diagnostics

- [ ] Upgrade an existing staging installation without erasing it. Verify long
      conversations, drafts, reactions, unread positioning, avatars and notifications.
      Database migrations 81–86 make downgrading unsupported; use a pre-upgrade
      backup/export for rollback, never an older binary against migrated storage.
- [ ] Open Shared Media in a long conversation. Each request reads at most 100
      original slots. Load more across sparse categories and rejected attachments;
      no false final empty state, duplicated item, fabricated total or reordered album.
      New additions offer Refresh; deletion/blocking/expiry removes stale pages.
      Switch account and suspend/resume while a page is loading.
- [ ] Receive attachments, then reopen offline. Verified retained bytes load without
      another HTTP download. Test zero-byte files and an interrupted/resumed transfer.
      Message info shows current-attempt progress and Cancel download, Remove download,
      and Download again. Cancel/removal survives navigation and restart; automatic
      thumbnails do not undo it. Reply previews use the original attachment's identity.
- [ ] Set different automatic-download preferences for photos, audio, video and files.
      Check Wi-Fi, cellular, constrained, offline and network transitions. MDK's
      background gate is enabled only when all categories are allowed; selective
      visible loads retain the existing downloader until MDK has a per-category API.
      Pending invitations must never start automatic attachment acquisition.
- [ ] On an upgraded installation with previously customized download limits,
      those MDK limits still apply to the same profiles after switching profiles
      and relaunching. Download Storage is no longer exposed in Data & Storage.
      Full storage pauses new work without evicting existing retained files.
- [ ] Compare author and admin deletions in the timeline, replies, chat previews,
      moderation and transcript export. Historical unknown provenance stays generic.
- [ ] Key Packages shows locally available inventory before relay refresh. Pull to
      refresh merges relay observations without calling them owned by this device.
- [ ] With diagnostics consent enabled, open a populated, empty, unavailable and slow
      conversation. Developer diagnostics include runtime counters and conversation
      visible/composer-ready outcomes. Revoking consent invalidates pending host timings.
- [ ] Review the new download screens on iPhone/iPad, large text, light/dark appearance
      and VoiceOver. Check translations and button reachability.

## Conversation-open telemetry boundaries

- Start is the navigation intent in `AppState.presentChat` or a chat-list tap,
  before asynchronous row lookup and dismissal retries. Retries of that navigation
  retain one attempt; the unavailable screen's explicit Retry starts a new one.
- The UI boundary is SwiftUI's geometry callback after content is laid out and
  initial timeline positioning settles. This is a layout approximation, not proof
  of an exact frame reaching the display. A loaded empty view counts as local content.
- Composer timing waits for an epoch-backed authoritative header. Temporary local
  placeholders, recoverable subscription errors and syncing do not terminate it.
  An empty draft does not prevent readiness. There is no telemetry-only deadline;
  the existing destination-resolution timeout reports Timeout. Leaving/replacing
  the destination or suspending the runtime cancels unfinished milestones. Resume
  does not restart an attempt without another user navigation action.
- Device-wide diagnostics consent still gates every sample. Account-context rotation
  holds at most two completed samples until consent is rechecked; an explicit consent
  change discards them. An intent begun without an enabled recorder is not exported
  retroactively when consent/export becomes available (including cold-start routing).
- Host reports are completed-only, not live gauges. Runtime counters retain their
  own in-flight/age semantics. Debug output includes runtime histogram buckets.
- Inbound visibility includes only appended rows at an already loaded live tail;
  historical pages and replaced windows are excluded. Outbound timing still starts
  at Send. If a native pending row rendered before its returned message ID can be
  correlated, the existing host code drops that sample rather than using SDK
  completion as render time. Full outbound coverage requires earlier correlation.
- [ ] On device, compare a cold/slow open, empty chat, restricted chat, deep link,
      notification (including another profile), rapid Back/open, and background/resume.
      Check both host series and runtime series at the OTLP collector, grouped by
      iOS and exact app version/build. Collector delivery and physical display timing
      are not established by the automated tests.

## MarmotKit 0.10.3 prepared chat rows

- Verify text, attachment-only, mixed, whitespace-only, and reply-only drafts in
  Chats. Clear/send a draft, receive a message while drafting, and return from
  the composer: the preview should follow MDK without changing unread counts,
  pins, or chat order. Exact composer text must survive a shortened list preview.
- Page away from a draft and back; switch profiles and background/foreground.
  Confirm previews remain scoped to the current account/window and retain the
  scroll anchor. Invitations with a message preview must keep their invite badge.
- Check row gestures in active, archived, Left, and pending-departure views.
  Leave still uses admin preflight; local deletion still asks for confirmation;
  restoring departed history must not rejoin it. Mute/unmute follows this device's
  notification mode, including timed mute expiry.
- Search public profiles (for example `jack` and `jeffg`) on a real device and
  check offline/error behavior. Optional relay AUTH is handled by the native
  0.10.3 release; genuinely auth-required relays are not guaranteed accessible.
- Signed-device checks and App Store archive acceptance remain separate from
  automated simulator tests and unsigned release/privacy validation.

## Foreground notification batching

- With Chats or another conversation open, deliver 15 new messages to one chat
  within two seconds. Expect one banner/sound and one Notification Center entry.
  The deadline starts at the first message, rather than moving with each arrival.
- Deliver a later burst: it should replace that chat's previous foreground entry.
  Another chat or signed-in account must have its own independent batch.
- Verify a single-message preview, a multi-message count, sender-only previews,
  and generic mode (no sender, content, or count). Invites/admin notices remain
  immediate. Unread badges remain MDK-owned.
- Open/read the receiving chat, mute it, or disable notifications during the
  window; no foreground alert should bypass the existing delivery-time checks.
  Sign out during the window: its pending batch should be cancelled.
- Background during the window: the already-scheduled local request should still
  deliver once. This change does not batch subsequent APNS/NSE notifications.
- Use Reply/Mark Read on a batch and confirm the latest represented message is
  targeted. An older action must not remove a newer unread batch.

## Capped composer scrolling

- Type or paste more than four lines. The composer should stop growing at its
  existing height limit, scroll internally, and keep the insertion point visible.
- Drag within the long draft to read earlier lines; it must stay where you scroll
  until typing or moving the insertion point requires a caret reveal.
- Delete back to one line and clear/send the draft. The composer should shrink,
  reset its scroll offset, and preserve the full text when sending.

## Remote image fetch lifetime

- Load ordinary HTTPS avatars and image-search previews, including a public CDN
  redirect and a host where the first public address fails but a later one succeeds.
  HTTPS-only URL checks, complete DNS-answer validation, numeric address pinning,
  original-host TLS authentication and encoded-byte limits must remain enforced.
- A load has one monotonic 60-second network budget beginning before DNS. Endpoint
  attempts retain the request's existing timeout (normally 12 seconds), clamped to
  the remaining total budget; redirects and incoming bytes do not reset it.
- With a controlled slow resolver, cancel a load or clear avatar caches while DNS
  is blocked. The caller and cache drain should finish without waiting for the
  resolver. A late answer must not start a connection or repopulate image caches.
  Six blocked workers exhaust the process-wide DNS slots; further loads fail fast.
- Deadline and cancellation bound asynchronous waits, not hard real-time execution
  or native image decoding. A cancelled synchronous system resolver can continue
  until the OS returns, retaining its slot throughout; this change neither kills
  resolver threads nor changes negative-cache or retry policy.

## MarmotKit 0.13.0 adoption

- [ ] Upgrade a device that has 0.12 data: first open completes migrations
      102–107 (note the time on a large account), chats, drafts and retained
      media remain, and the previous app build refuses the upgraded database.
- [ ] Sign up with a chosen name and about but no photo: another client sees
      that name as the account's first profile, never the generated default,
      and setup publishes no second profile. With a photo, the photo follows in
      one profile update.
- [ ] In a direct chat, **+** → Poll creates a poll the other person can vote on.
- [ ] Send a message with custom emoji: the emoji artwork renders inline and is
      absent from Group Info shared media and the full media library, even when
      the newest 100+ attachments are all emoji; real photos still appear.
- [ ] Developer Tools → Startup Diagnostics: turn on capture, relaunch, and the
      Steps list shows account-open phases with durations and migration numbers.
      Share exports the same text. Turning capture off clears it.
- [ ] Leave or get removed from a group on this device while its conversation
      is open: the composer and recovery banner update without reopening it.

## iPad layout, keyboard and pointer

Run on an iPad (13-inch) and on a 1/2 Split View width. Each step is one check.

- [ ] Full-screen landscape: the chat list is the sidebar and the selected
      conversation fills the detail column. Tapping another chat updates the
      detail column without a back step.
- [ ] Tap the conversation header in the detail column: Chat Info or Group Info
      pushes inside the detail column with the chat list still visible on the
      left; Back returns to the conversation, and selecting another chat in the
      sidebar resets the detail column to that chat.
- [ ] Rotate to portrait and back: the selected chat, its scroll position and its
      draft stay in place.
- [ ] Stage Manager: resize the window narrower until it is compact width. The app
      shows the single stack, with the open chat pushed. Widen it again: the chat
      is back in the detail column with no duplicate.
- [ ] Split View at 1/2 and 1/3: at a compact width the stack layout appears; the
      iPhone swipe-back still returns to the list.
- [ ] Slide Over: the app is compact and behaves as it does on iPhone.
- [ ] Settings (top-left avatar) at regular width replaces the chat list in the
      sidebar and shows a Chats back button. Back returns to the same chat.
      Devices shows in the detail column.
- [ ] Composer and Settings stay at a readable width (no edge-to-edge text) on a
      full-width 13-inch iPad.
- [ ] Hardware keyboard: Command-N opens New Message; Command-F opens chat search;
      Option-Down and Option-Up move to the next and previous chat; Command-W
      closes the chat. Holding Command shows these in the shortcut overlay.
- [ ] Trackpad: hovering a chat row highlights it; toolbar buttons show a pointer
      effect.
- [ ] Drag an image and a file from Files into the composer: each is attached
      as if picked from the file importer.
- [ ] Relaunch with a chat open at regular width: the same chat is restored. Switch
      accounts before relaunching: no conversation from the old account is restored.
- [ ] Sign out, wipe, switch account and app lock while a chat is open at regular
      width: no conversation content is visible in any column.
- [ ] Every confirmation dialog (delete chat, leave, mute, block) shows as a
      popover anchored to its control, not at an arbitrary point on iPad.

## Double-tap to react

- [ ] On a fresh install, open **Settings → Appearance** and verify **Double-Tap Reaction** shows `👍` with no section header above it in both light and dark mode.
- [ ] Double-tap a confirmed plain-text or standalone-emoji message bubble and confirm `👍` is added immediately; double-tap it again and confirm `👍` is removed.
- [ ] Add a second reaction to a message that already has the default reaction, then double-tap it and verify Reaction Details opens rather than silently removing all reactions.
- [ ] Double-tap interactive controls inside a bubble (links, reply previews, voice play/pause and speed, poll options, media/documents) and verify the control handles the taps without sending a reaction.
- [ ] Verify vertical timeline scrolling, horizontal reply-swipe, and long-press message actions remain responsive on messages that support double-tap.
- [ ] Focus the composer with the keyboard open near the bottom of a chat, tap/double-tap a message bubble, and verify keyboard dismissal and reaction behavior feel predictable.
- [ ] Change **Double-Tap Reaction** in **Settings → Appearance** to another emoji, return to a chat, double-tap a message, and confirm the new emoji is sent and persists across relaunch.

## Pasting file attachments into the composer

Run on a physical iPhone/iPad (and Mac for Universal Clipboard) so real `UIPasteboard`
providers and paste permission prompts are exercised.

- [ ] Copy a PDF, CSV, MP3, or MP4 in Files, tap Paste in a conversation composer,
      confirm the attachment stages with its filename and sends cleanly.
- [ ] Copy a rich-text selection in Pages, Keynote, or Word (or a cell range in
      Numbers/Excel) and paste into the composer: the plain text pastes inline
      and is NOT turned into an `attachment.pdf` or error toast.
- [ ] Copy a PDF or text file on a Mac signed into the same Apple Account and paste
      into White Noise on iOS over Universal Clipboard; confirm slow imports complete
      after brief background/foreground switches and cancel cleanly if you navigate
      out of the chat.
- [ ] Copy an unsupported file (e.g., `.dmg` or `.svg`) alongside a supported PDF
      and paste: the unsupported file reports an error toast without consuming a
      slot from the supported PDF.
- [ ] Confirm focusing the composer never triggers an iOS "Paste from …" permission
      banner ahead of an explicit Paste tap.
