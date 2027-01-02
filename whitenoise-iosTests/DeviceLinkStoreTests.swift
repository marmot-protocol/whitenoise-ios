import Foundation
import MarmotKit
import Synchronization
import Testing
import UserNotifications
@testable import whitenoise_ios

@MainActor
struct DeviceLinkStoreTests {
    // Each event must replace the corresponding presented MDK state. A missing
    // switch case or a read wired to the wrong binding leaves the old value up.
    @Test(.marmotRuntimeConcurrencyLimit)
    func eventsRefreshTheirPresentedState() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            let id = f.primary.accountIdHex
            let label = f.primary.label

            f.snapshots[label] = deviceLinkSnapshot(prompts: [linkPrompt("incoming", .preparing)])
            store.observe(.deviceLinkChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.pendingPrompts.map(\.promptId) == ["incoming"] }
            #expect(store.sheet == nil)

            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true), linkedDevice(slot: hex("b2"))]
            f.closed = [
                closedLinkedDeviceChat(groupIdHex: hex("e1"), reason: .accountDevicesOff, activation: .eligible),
                closedLinkedDeviceChat(groupIdHex: hex("e2"), reason: .accountDevicesOff, activation: .membersNeedUpdate),
                closedLinkedDeviceChat(groupIdHex: hex("e3"), reason: .deviceLimitReached, activation: .alreadyEnabled),
            ]
            f.leftover = 2
            f.fresh = true
            store.observe(.linkedDevicesChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.startedFresh }
            #expect(store.thisDevice?.slotIdHex == hex("b1"))
            #expect(store.otherDevices.map(\.slotIdHex) == [hex("b2")])
            #expect(store.device(hex("b2")) == f.roster[1])
            #expect(store.closedLinkedDeviceChats == f.closed)
            #expect(store.chatsClosedToLinkedDevices == 3)
            #expect(store.leftoverChats == 2)

            f.signIns = [unrecognizedSignIn(slot: hex("c1"))]
            store.observe(.unrecognizedSignInsChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.signIns == f.signIns }
            f.warnings = [CompromiseWarningItemFfi(
                reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("d1"), keyPackageRefHex: hex("d2"), occurredAt: 1
            )]
            store.observe(.compromiseWarningChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.compromiseWarning == f.warnings }
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .compromiseWarning)

            f.overdue = true
            store.observe(.keyPackageRefreshOverdueChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.keyPackageRefreshOverdue }
            f.imports = [ChatHistoryImportFfi(groupIdHex: hex("e1"), state: .receiving(retrying: true))]
            store.observe(.chatHistoryImportsChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.historyImports[hex("e1")] == .receiving(retrying: true) }
            f.imports = []
            store.observe(.chatHistoryImportsChanged(accountIdHex: id, accountLabel: label), using: f.appState)
            try await eventually { store.historyImports.isEmpty }
        }
    }

    // Tickets must reject an older completion even when the account and runtime
    // still match. This covers both active and other-profile reads.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func newerSnapshotWinsWhenOlderReadCompletesLast(otherProfile: Bool) async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            let account = otherProfile ? f.secondary : f.primary
            let checkpoint = AsyncTestCheckpoint()
            var reads = 0
            f.snapshotRead = { ref in
                guard ref == account.label else { return deviceLinkSnapshot() }
                reads += 1
                if reads == 1 {
                    await checkpoint.pause()
                    return deviceLinkSnapshot(prompts: [linkPrompt("old", .preparing)])
                }
                return deviceLinkSnapshot(prompts: [linkPrompt("new", .preparing)])
            }
            let older = Task { await store.refresh(using: f.appState) }
            await checkpoint.waitUntilPaused()
            await store.refresh(using: f.appState)
            await checkpoint.release()
            await older.value
            if otherProfile {
                #expect(store.otherProfileRequest(using: f.appState)?.promptID == "new")
            } else {
                #expect(store.pendingPrompts.map(\.promptId) == ["new"])
                #expect(store.sheet == nil)
                #expect(store.prompt("old") == nil)
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func profileSwitchRejectsOldReadsAndClearsOldPresentation() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.linkThisDevice)
            let checkpoint = AsyncTestCheckpoint()
            f.snapshotRead = { [primary = f.primary.label] ref in
                if ref == primary { await checkpoint.pause() }
                return deviceLinkSnapshot(prompts: [linkPrompt(ref, .preparing)])
            }
            let oldRead = Task { await store.refresh(using: f.appState) }
            await checkpoint.waitUntilPaused()
            f.appState.activeAccountRef = f.secondary.label
            // Reject even before the store gets its next refresh/scope update.
            await checkpoint.release()
            await oldRead.value
            #expect(store.snapshot?.prompts.isEmpty == true)
            f.snapshotRead = nil
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("secondary", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.pendingPrompts.map(\.promptId) == ["secondary"])
            #expect(store.sheet == nil)
            #expect(store.prompt(f.primary.label) == nil)
            #expect(!store.offersNewDeviceLink)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func crossProfileEventsDismissalAndReviewKeepTheRequestOnItsOwnProfile() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("other", .preparing)])
            store.observe(.deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                          using: f.appState)
            try await eventually { store.otherProfileRequest(using: f.appState) != nil }
            let request = try #require(store.otherProfileRequest(using: f.appState))
            #expect(store.sheet == nil)
            store.dismissOtherProfileRequest(request)
            #expect(store.otherProfileRequest(using: f.appState) == nil)
            #expect(store.otherProfileRequests(using: f.appState) == [request])

            // A failed switch must restore the banner, so the user can try again.
            f.switchAccount = { _, _ in }
            await store.reviewOtherProfileRequest(request, using: f.appState)
            #expect(store.otherProfileRequest(using: f.appState) == request)
            #expect(store.sheet == nil)
            f.switchAccount = nil
            await store.reviewOtherProfileRequest(request, using: f.appState)
            #expect(f.appState.activeAccountRef == f.secondary.label)
            #expect(store.presentedPromptID == request.promptID)
            #expect(store.otherProfileRequests(using: f.appState).isEmpty)

            f.appState.accountStore.accounts = [f.secondary]
            await store.refresh(using: f.appState)
            #expect(store.otherProfilePrompts.isEmpty)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func sheetsRespectUserDismissalAndDoNotReplaceTheNewDeviceFlow() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.addDevice)
            await store.refresh(using: f.appState)
            #expect(store.sheet == .addDevice)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("first", .preparing)])
            await store.refresh(using: f.appState)
            // Incoming requests never auto-replace or auto-present sheets.
            #expect(store.sheet == .addDevice)
            store.sheetDismissed()
            await store.refresh(using: f.appState)
            #expect(store.sheet == nil)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "first"))
            store.present(.approve(promptID: "first"))
            #expect(store.presentedPromptID == "first")

            // An opened sheet stays visible through its outcome while MDK still lists it.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("first", .ended(reason: .timedOut)), linkPrompt("next", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.presentedPromptID == "first")

            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("next", .preparing)])
            await store.refresh(using: f.appState)
            // Once MDK stops listing "first", the sheet closes instead of advancing to "next",
            // and a timed-out request keeps the normal link banner while "next" is waiting.
            #expect(store.sheet == nil)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "next")
            )
            store.present(.linkThisDevice)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("latest", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.sheet == .linkThisDevice)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func repeatedRequestWarningRequiresRefusalExcludesRetriesAndIsolatesAccounts() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()

            // 1. Ordinary retries (timedOut, cancelledElsewhere, answeredElsewhere, cancelled)
            //    keep showing the normal "A device wants to link" banner, never the red warning.
            let nonRefusalEndReasons: [DeviceLinkEndReasonFfi] = [
                .timedOut, .cancelledElsewhere, .answeredElsewhere, .cancelled,
            ]
            for (index, reason) in nonRefusalEndReasons.enumerated() {
                let firstID = "retry-\(index)-a"
                let secondID = "retry-\(index)-b"
                f.snapshots[f.primary.label] = deviceLinkSnapshot(
                    prompts: [linkPrompt(firstID, .comparing(code: linkCode()))]
                )
                await store.refresh(using: f.appState)
                #expect(store.sheet == nil)
                #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: firstID))

                f.snapshots[f.primary.label] = deviceLinkSnapshot(
                    prompts: [linkPrompt(firstID, .ended(reason: reason))]
                )
                await store.refresh(using: f.appState)
                #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

                f.snapshots[f.primary.label] = deviceLinkSnapshot(
                    prompts: [linkPrompt(secondID, .preparing)]
                )
                await store.refresh(using: f.appState)
                #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: secondID))
            }

            // 2. A failed decline or refuseLink must NOT count as a refusal.
            struct RefusalError: Error {}
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("failed-refusal", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            f.decline = { _, _ in throw RefusalError() }
            await #expect(throws: RefusalError.self) {
                try await store.decline(promptID: "failed-refusal", using: f.appState)
            }
            f.answerSignIn = { _, _, _ in throw RefusalError() }
            await #expect(throws: RefusalError.self) {
                try await store.refuseLink(promptID: "failed-refusal", reason: .didNotStartThis, using: f.appState)
            }
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("after-failed-refusal", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "after-failed-refusal")
            )

            // 3. An explicit decline on primary followed by a second waiting request triggers the red warning.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("req-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            f.decline = { _, _ in
                deviceLinkSnapshot(prompts: [linkPrompt("req-1", .ended(reason: .cancelled))])
            }
            try await store.decline(promptID: "req-1", using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

            // A stale snapshot still showing req-1 does not duplicate-count it.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("req-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "req-1"))

            // A distinct waiting request escalates to the warning banner.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("req-2", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.sheet == nil)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            // 4. Switching to secondary must neither leak primary's warning nor wipe primary's window.
            f.appState.activeAccountRef = f.secondary.label
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("sec-1", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "sec-1"))

            f.appState.activeAccountRef = f.primary.label
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            // 5. Once primary's waiting request ends, the repeated-request warning clears
            //    instead of lingering and shadowing lower-priority banners (such as other profiles).
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("req-2", .ended(reason: .cancelledElsewhere))])
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .otherProfileLinkRequest(OtherProfileLinkRequest(
                        accountIdHex: f.secondary.accountIdHex,
                        accountRef: f.secondary.label,
                        promptID: "sec-1"
                    ))
            )

            // When no other profile has a waiting request either, the banner clears completely.
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("sec-1", .ended(reason: .timedOut))])
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

            // 6. A fresh request within the same window re-escalates, and erasure clears every account's history.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("req-3", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            store.resetForErasure()
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "req-3"))

            // 7. Emoji mismatch (.codesDiffer), reportEmojiMismatch (even if prompt already ended),
            //    and explicit refuseLink also count as refusals.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-1", .ended(reason: .codesDiffer))]
            )
            await store.refresh(using: f.appState)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-2", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            store.resetForErasure()
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-ended-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            var mismatchEndedIDs: [String] = []
            f.reportPromptMismatch = { _, promptID in
                mismatchEndedIDs.append(promptID)
                throw MarmotKitError.Refused(code: "unknown_prompt")
            }
            await store.reportEmojiMismatch(promptID: "mismatch-ended-1", using: f.appState)
            #expect(mismatchEndedIDs == ["mismatch-ended-1"])
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-ended-2", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            store.resetForErasure()
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("refused-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            f.answerSignIn = { _, _, _ in }
            f.decline = { _, _ in
                deviceLinkSnapshot(prompts: [linkPrompt("refused-1", .ended(reason: .rejected))])
            }
            try await store.refuseLink(promptID: "refused-1", reason: .someoneAskedMe, using: f.appState)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("refused-2", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func approvingDeviceEmojiMismatchSelectionSurvivesPromptDisappearingBeforeOKAndIsIdempotent() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()

            // 1. User opens the approval sheet and taps "They Don't Match" (which
            //    records the refusal synchronously before showing the OK alert).
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-vanished-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "mismatch-vanished-1"))
            #expect(store.sheet == .approve(promptID: "mismatch-vanished-1"))

            store.recordEmojiMismatchRefusal(promptID: "mismatch-vanished-1", using: f.appState)
            // While the approval sheet is open, no banner is shown (and a single
            // refused request alone never raises the repeated-request warning).
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

            // 2. Snapshot omits the prompt before the user taps "OK", closing the sheet
            //    and discarding the informational alert.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [])
            await store.refresh(using: f.appState)
            #expect(store.sheet == nil)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

            // 3. A subsequent distinct waiting request for the same profile raises the
            //    repeated-request warning, while another profile stays isolated.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-vanished-2", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            f.appState.activeAccountRef = f.secondary.label
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("secondary-req-1", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "secondary-req-1"))

            // 4. Normal path: tapping "They Don't Match" followed by "OK"
            //    (`reportEmojiMismatch`) reports prompt mismatch (not generic decline),
            //    surfaces `.codesDiffer`, and counts only one refusal.
            f.appState.activeAccountRef = f.primary.label
            store.resetForErasure()
            f.decline = nil
            f.snapshots[f.secondary.label] = deviceLinkSnapshot()
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-ok-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            var mismatchPromptIDs: [String] = []
            f.reportPromptMismatch = { _, promptID in
                mismatchPromptIDs.append(promptID)
                return deviceLinkSnapshot(prompts: [linkPrompt(promptID, .ended(reason: .codesDiffer))])
            }
            store.recordEmojiMismatchRefusal(promptID: "mismatch-ok-1", using: f.appState)
            await store.reportEmojiMismatch(promptID: "mismatch-ok-1", using: f.appState)
            #expect(mismatchPromptIDs == ["mismatch-ok-1"])
            #expect(store.prompt("mismatch-ok-1")?.state == .ended(reason: .codesDiffer))
            #expect(store.pendingPrompts.isEmpty)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)

            // Even if a stale snapshot briefly keeps the same prompt waiting, the single
            // refusal must not double-count into `.repeatedLinkRequests`.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-ok-1", .comparing(code: linkCode()))]
            )
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "mismatch-ok-1")
            )

            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("mismatch-ok-2", .preparing)]
            )
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func newDeviceEmojiMismatchCountsAsRefusalWhileOrdinaryCancelDoesNot() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()

            // 1. Ordinary new-device cancel ("Cancel Linking") stays a benign retry.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(newDevice: .comparing(code: linkCode()))
            await store.refresh(using: f.appState)
            f.cancelLink = { _, _ in
                deviceLinkSnapshot(newDevice: .ended(reason: .cancelled))
            }
            try await store.cancelLink(using: f.appState)

            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("after-cancel", .preparing)])
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "after-cancel")
            )

            // 2. New-device emoji mismatch ("They Don't Match") calls reportDeviceLinkMismatch
            //    (not cancelDeviceLink), surfaces `.codesDiffer`, and counts as one refusal for that profile.
            f.cancelLink = nil
            var newDeviceMismatchAccounts: [String] = []
            f.reportMismatch = { _, account in
                newDeviceMismatchAccounts.append(account)
                return deviceLinkSnapshot(newDevice: .ended(reason: .codesDiffer))
            }
            f.snapshots[f.primary.label] = deviceLinkSnapshot(newDevice: .comparing(code: linkCode()))
            await store.refresh(using: f.appState)
            try await store.reportNewDeviceEmojiMismatch(using: f.appState)
            #expect(newDeviceMismatchAccounts == [f.primary.label])
            #expect(store.newDeviceStep == .ended(.codesDiffer))

            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("after-mismatch", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            // 3. Stays isolated from secondary profile.
            f.appState.activeAccountRef = f.secondary.label
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("sec-waiting", .preparing)])
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "sec-waiting")
            )

            // 4. Even if MDK reports no_link_in_progress (timed out while reading the emoji),
            //    reporting mismatch still records the refusal, retrying the same mismatch tap
            //    reuses the same refusal ID instead of double-counting, and erasure clears it.
            store.resetForErasure()
            f.appState.activeAccountRef = f.primary.label
            f.snapshots[f.primary.label] = deviceLinkSnapshot(newDevice: .comparing(code: linkCode()))
            await store.refresh(using: f.appState)
            f.reportMismatch = { _, _ in throw MarmotKitError.Refused(code: "no_link_in_progress") }
            await #expect(throws: MarmotKitError.self) {
                try await store.reportNewDeviceEmojiMismatch(using: f.appState)
            }
            // Retrying the same stuck "They Don't Match" tap must not count as two independent refusals.
            await #expect(throws: MarmotKitError.self) {
                try await store.reportNewDeviceEmojiMismatch(using: f.appState)
            }
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("only-linking", .linking)]
            )
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "only-linking")
            )

            // A distinct waiting request still escalates because the single refusal was recorded.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("after-expired-mismatch", .preparing)])
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            store.resetForErasure()
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "after-expired-mismatch")
            )
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func inactiveProfileRefusalsContributeToRepeatedRequestWarningWhileRetriesDoNot() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)

            // 1. While primary is active, secondary receives a request that times out or is answered elsewhere.
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-retry-1", .comparing(code: linkCode()))]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState)?.promptID == "sec-retry-1" }

            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-retry-1", .ended(reason: .answeredElsewhere))]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState) == nil }

            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-retry-2", .preparing)]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState)?.promptID == "sec-retry-2" }

            // Switching to secondary shows the normal banner (not the repeated-request warning).
            f.appState.activeAccountRef = f.secondary.label
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .linkRequest(promptID: "sec-retry-2")
            )

            // 2. Now while primary is active, secondary has an explicit refusal (.codesDiffer) followed by a waiting prompt.
            f.appState.activeAccountRef = f.primary.label
            await store.refresh(using: f.appState)
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-1", .ended(reason: .codesDiffer))]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState) == nil }

            // A second request arrives on inactive secondary; switching to secondary shows the warning.
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-2", .preparing)]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState)?.promptID == "sec-2" }

            f.appState.activeAccountRef = f.secondary.label
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .repeatedLinkRequests)

            // Primary's own tracker stayed isolated from secondary's requests.
            f.appState.activeAccountRef = f.primary.label
            await store.refresh(using: f.appState)
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: false)
                    == .otherProfileLinkRequest(OtherProfileLinkRequest(
                        accountIdHex: f.secondary.accountIdHex,
                        accountRef: f.secondary.label,
                        promptID: "sec-2"
                    ))
            )

            // An inactive-profile request approved on another device does not trigger the warning.
            store.resetForErasure()
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("sec-a", .preparing)])
            await store.refresh(using: f.appState)
            f.snapshots[f.secondary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("sec-a", .addedElsewhere(deviceLabel: "iPad", addedByLabel: "Mac"))]
            )
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState) == nil }

            f.snapshots[f.secondary.label] = deviceLinkSnapshot(prompts: [linkPrompt("sec-b", .preparing)])
            store.observe(
                .deviceLinkChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                using: f.appState
            )
            try await eventually { store.otherProfileRequest(using: f.appState)?.promptID == "sec-b" }

            f.appState.activeAccountRef = f.secondary.label
            await store.refresh(using: f.appState)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == .linkRequest(promptID: "sec-b"))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func setupOfferIsAccountBoundAndStartsLinkOnlyOnce() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            f.signIns = [unrecognizedSignIn(slot: hex("b1"), beforeThisDevice: true)]
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            #expect(!store.offersNewDeviceLink)
            store.noteSetupFinished(accountIdHex: f.primary.accountIdHex)
            #expect(store.offersNewDeviceLink)
            store.present(.addDevice)
            #expect(!store.offersNewDeviceLink)
            store.sheetDismissed()
            store.dismissNewDeviceOffer()
            #expect(!store.offersNewDeviceLink)
            store.noteSetupFinished(accountIdHex: f.primary.accountIdHex)
            store.linkFromNewDeviceOffer()
            #expect(store.sheet == .linkThisDevice)
            #expect(store.consumeStartsLinkOnPresent())
            #expect(!store.consumeStartsLinkOnPresent())
            store.sheetDismissed()
            #expect(!store.offersNewDeviceLink)
            store.noteSetupFinished(accountIdHex: f.primary.accountIdHex)
            f.appState.activeAccountRef = f.secondary.label
            await store.refresh(using: f.appState)
            #expect(!store.offersNewDeviceLink)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func firstLinkNamesThisDeviceAfterRosterArrivesAndRetriesOnlyBusy() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            f.approval = { [primary = f.primary.label] account, prompt, label, chats, history in
                #expect(account == primary)
                #expect(prompt == "request")
                #expect(label == "New iPad")
                #expect(!chats && history)
                return deviceLinkSnapshot(prompts: [linkPrompt(prompt, .linking)])
            }
            try await store.link(promptID: "request", label: "New iPad", addToAllChats: false, bringHistory: true,
                                 thisDeviceLabel: "Work iPhone", using: f.appState)
            #expect(!store.warnsAboutPendingLinkBeforeMove)
            var names: [String] = []
            f.rename = { [primary = f.primary.label] account, slot, name in
                #expect(account == primary)
                #expect(slot == hex("b1"))
                names.append(name)
                if names.count == 1 { throw MarmotKitError.Refused(code: "device_group_busy") }
            }
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("request", .linking)])
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
            await store.refresh(using: f.appState)
            #expect(store.warnsAboutPendingLinkBeforeMove)
            #expect(names == ["Work iPhone"])
            await store.refresh(using: f.appState)
            #expect(names == ["Work iPhone", "Work iPhone"])
            await store.refresh(using: f.appState)
            #expect(names.count == 2)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [linkPrompt("request", .linked)])
            await store.refresh(using: f.appState)
            #expect(!store.warnsAboutPendingLinkBeforeMove)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func keyPackageRetryStaysOnCapturedAccountAndDropsItsStaleResult() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            let checkpoint = AsyncTestCheckpoint()
            var starts: [String] = []
            var rotations: [String] = []
            f.start = { marmot, account in
                #expect(marmot === client.marmot)
                starts.append(account)
                if starts.count == 1 {
                    await checkpoint.pause()
                    throw MarmotKitError.Refused(code: "key_package_not_published")
                }
                return deviceLinkSnapshot(newDevice: .waitingForAnswer)
            }
            f.rotate = { marmot, account in
                #expect(marmot === client.marmot)
                rotations.append(account)
            }
            let action = Task { try await store.startLink(using: f.appState) }
            await checkpoint.waitUntilPaused()
            f.appState.activeAccountRef = f.secondary.label
            await store.refresh(using: f.appState)
            await checkpoint.release()
            try await action.value
            #expect(starts == [f.primary.label, f.primary.label])
            #expect(rotations == [f.primary.label])
            #expect(store.newDeviceStep == .intro)
            #expect(store.snapshot?.newDevice == nil)
        }
    }
}

extension DeviceLinkStoreTests {
    @Test(.marmotRuntimeConcurrencyLimit)
    func transientReadErrorsKeepLastValuesAndSuccessfulReadsClearErrors() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            f.roster = [linkedDevice(slot: hex("b1"))]
            f.signIns = [unrecognizedSignIn(slot: hex("c1"))]
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            let failure = MarmotKitError.Runtime(details: "local device read failed")
            f.rosterRead = { throw failure }
            f.signInsRead = { throw failure }
            await store.refresh(using: f.appState)
            #expect(store.devices == f.roster)
            #expect(store.signIns == f.signIns)
            #expect(store.devicesLoadError == UserFacingError.message(for: failure))
            #expect(store.signInsLoadError == UserFacingError.message(for: failure))
            #expect(store.isAvailable)
            f.rosterRead = nil
            f.signInsRead = nil
            f.roster = []
            f.signIns = []
            await store.refresh(using: f.appState)
            #expect(store.devices.isEmpty && store.signIns.isEmpty)
            #expect(store.devicesLoadError == nil && store.signInsLoadError == nil)
            f.snapshotRead = { _ in throw MarmotKitError.Refused(code: "pairing_unsupported") }
            await store.refresh(using: f.appState)
            #expect(!store.isAvailable)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func failedApprovalRestoresTheEarlierPendingName() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            f.approval = { _, _, _, _, _ in deviceLinkSnapshot() }
            try await store.link(promptID: "first", label: "iPad", addToAllChats: true, bringHistory: false,
                                 thisDeviceLabel: "Original name", using: f.appState)
            let failure = MarmotKitError.Refused(code: "unknown_prompt")
            f.approval = { _, _, _, _, _ in throw failure }
            await #expect(throws: failure) {
                try await store.link(promptID: "second", label: "Mac", addToAllChats: true, bringHistory: false,
                                     thisDeviceLabel: "Failed name", using: f.appState)
            }
            var names: [String] = []
            f.rename = { _, _, label in names.append(label) }
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
            await store.refresh(using: f.appState)
            #expect(names == ["Original name"])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func pendingNameIsRetiredAfterTerminalFailureOrAnExistingRosterName(alreadyNamed: Bool) async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            f.approval = { _, _, _, _, _ in deviceLinkSnapshot() }
            try await store.link(promptID: "p", label: "iPad", addToAllChats: true, bringHistory: true,
                                 thisDeviceLabel: "Proposed", using: f.appState)
            var names: [String] = []
            f.rename = { _, _, label in
                names.append(label)
                throw MarmotKitError.Refused(code: "unknown_device")
            }
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true, label: alreadyNamed ? "Roster name" : "")]
            await store.refresh(using: f.appState)
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
            await store.refresh(using: f.appState)
            #expect(names == (alreadyNamed ? [] : ["Proposed"]))
        }
    }

    // Later retains the launch reminder; removal retires both queued and shown
    // notices. Neither path should drop a different profile's pending alert.
    @Test func unlinkedLaterAndRemovalPreserveOtherProfilesNotices() async throws {
        let state = AppState.test()
        let store = state.deviceLinks
        var profiles = [accountSummary("one", byte: "d1", signedOut: true),
                        accountSummary("two", byte: "d2", signedOut: true),
                        accountSummary("three", byte: "d3", signedOut: true),
                        accountSummary("four", byte: "d4", signedOut: true)]
        for index in profiles.indices { profiles[index].unlinked = true }
        store.remindUnlinkedProfiles(profiles)
        #expect(store.unlinkedNotice?.accountIdHex == profiles[0].accountIdHex)
        store.unlinkedNoticeDismissed() // Later
        store.remindUnlinkedProfiles(profiles)
        #expect(store.unlinkedNotice?.accountIdHex == profiles[1].accountIdHex)
        store.observe(.deviceUnlinked(accountIdHex: profiles[2].accountIdHex, accountLabel: profiles[2].label), using: state)
        store.observe(.deviceUnlinked(accountIdHex: profiles[3].accountIdHex, accountLabel: profiles[3].label), using: state)
        store.retireUnlinkedNotice(profiles[2].accountIdHex) // removed while queued
        store.retireUnlinkedNotice(profiles[1].accountIdHex) // removed while shown
        try await eventually { store.unlinkedNotice?.accountIdHex == profiles[3].accountIdHex }
        store.retireUnlinkedNotice(profiles[3].accountIdHex)
        #expect(store.unlinkedNotice == nil)
        store.remindUnlinkedProfiles(profiles)
        #expect(store.unlinkedNotice == nil)
        // A new launch has a fresh store, so Later is offered again.
        let nextLaunch = DeviceLinkStore()
        nextLaunch.remindUnlinkedProfiles(profiles)
        #expect(nextLaunch.unlinkedNotice?.accountIdHex == profiles[0].accountIdHex)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func unlinkingTheActiveProfileClearsItsDeviceStateButKeepsTheNotice() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.linkThisDevice)
            store.observe(.deviceUnlinked(accountIdHex: f.primary.accountIdHex, accountLabel: f.primary.label),
                          using: f.appState)
            #expect(!store.isAvailable)
            #expect(store.devices.isEmpty)
            #expect(store.sheet == nil)
            #expect(store.unlinkedNotice?.accountIdHex == f.primary.accountIdHex)
            await #expect(throws: ForegroundRuntimeMutationError.runtimeUnavailable) {
                try await store.startLink(using: f.appState)
            }
        }
    }
}

extension DeviceLinkStoreTests {
    @Test(.marmotRuntimeConcurrencyLimit)
    func runtimeReplacementRejectsOldReadsAndKeepsTheOpenDeviceFlow() async throws {
        try await withTestClient { original in
            try await withTestClient { replacement in
                let state = AppState.test(
                    client: original,
                    runtimeClientFactory: { _, _, _, _ in replacement },
                    runtimeStarter: { _ in }
                )
                let f = DeviceLinkStoreFixture(client: original, state: state)
                // Onboarding owns a runtime without launching chat maintenance.
                state.setPhase(.onboarding)
                f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
                let store = f.makeStore()
                await store.refresh(using: state)
                store.present(.linkThisDevice)
                let generation = state.runtimeGeneration
                let checkpoint = AsyncTestCheckpoint()
                f.snapshotRead = { [primary = f.primary.label] account in
                    if account == primary { await checkpoint.pause() }
                    return deviceLinkSnapshot(newDevice: .linked)
                }
                let oldRead = Task { await store.refresh(using: state) }
                await checkpoint.waitUntilPaused()
                await state.runtimeLifecycle.startRuntimeSuspension().value
                #expect(!state.canUseLiveRuntime)
                await store.refresh(using: state)
                #expect(store.sheet == .linkThisDevice)
                await state.runtimeLifecycle.startForegroundActivation().value
                #expect(state.runtimeGeneration > generation)
                let liveClient = try state.currentMarmotClient()
                #expect(liveClient === replacement)
                // The isolated MDK account store is empty; restore the presented
                // profile so only runtime generation distinguishes this scope.
                state.accountStore.accounts = [f.primary, f.secondary]
                state.activeAccountRef = f.primary.label
                await checkpoint.release()
                await oldRead.value
                #expect(store.snapshot?.newDevice == nil)
                #expect(store.sheet == .linkThisDevice)

                f.snapshotRead = nil
                let rosterCheckpoint = AsyncTestCheckpoint()
                f.rosterRead = {
                    await rosterCheckpoint.pause()
                    return []
                }
                let newRead = Task { await store.refresh(using: state) }
                await rosterCheckpoint.waitUntilPaused()
                #expect(store.sheet == .linkThisDevice)
                #expect(store.thisDevice?.slotIdHex == hex("b1"))
                await rosterCheckpoint.release()
                await newRead.value
                #expect(store.devices.isEmpty)
                #expect(store.isAvailable)
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func attentionBannerTransitionsFromSyncingChatsToDismissiblePostLinkNotice() async throws {
        let suiteName = "DeviceLinkStoreTests.postLinkBanner.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            f.roster = [linkedDevice(slot: hex("b1"), isThisDevice: true)]
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                newDevice: .linked,
                chatProgress: [LinkChatProgressFfi(slotIdHex: hex("b1"), onNewDevice: true, total: 3, remaining: 2, closed: 7)]
            )
            let store = f.makeStore(defaults: defaults)
            await store.refresh(using: f.appState)

            // Active joining progress wins over the post-link notice and carries MDK's closed count.
            #expect(
                store.attentionBanner(using: f.appState, hasVisibleChats: true)
                    == .syncingChats(ChatSyncProgressBanner(done: 1, total: 3, onNewDevice: true, closedChats: 7))
            )

            // Once joining finishes, a linked new device with chats sees the dismissible notice
            // carrying the remaining closed count from link progress; an empty list defers to
            // the linked empty state instead of duplicating it.
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                newDevice: .linked,
                chatProgress: [LinkChatProgressFfi(slotIdHex: hex("b1"), onNewDevice: true, total: 3, remaining: 0, closed: 7)]
            )
            await store.refresh(using: f.appState)
            #expect(store.newDeviceClosedChatsCount == 7)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: false) == nil)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: true) == .postLinkChatsNotice(closedChats: 7))

            store.dismissPostLinkChatsNotice()
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: true) == nil)

            // Dismissal persists across a fresh store on the same device slot.
            let relaunched = f.makeStore(defaults: defaults)
            await relaunched.refresh(using: f.appState)
            #expect(relaunched.attentionBanner(using: f.appState, hasVisibleChats: true) == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func refusingPromptRejectsSignInRefreshesCompromiseWarningAndQueuesAlert() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let slot = hex("c9")
            let prompt = linkPrompt("p1", .comparing(code: linkCode()), slot: slot)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [prompt])
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p1"))

            let signIn = unrecognizedSignIn(slot: slot)
            let warning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn, slotIdHex: slot, keyPackageRefHex: nil, occurredAt: 1_700_000_005
            )
            var callOrder: [String] = []
            var answeredSignIns: [(String, String, SignInResponseFfi)] = []
            var declinedPrompts: [(String, String)] = []
            f.answerSignIn = { account, slotID, response in
                callOrder.append("reject")
                answeredSignIns.append((account, slotID, response))
                f.warnings = [warning]
            }
            f.decline = { account, promptID in
                callOrder.append("decline")
                declinedPrompts.append((account, promptID))
                f.snapshots[account] = deviceLinkSnapshot(prompts: [])
                f.signIns = [signIn]
                return deviceLinkSnapshot(prompts: [])
            }

            try await store.refuseLink(promptID: "p1", reason: .didNotStartThis, using: f.appState)

            #expect(callOrder == ["reject", "decline"])
            try #require(answeredSignIns.count == 1)
            #expect(answeredSignIns[0].0 == f.primary.label)
            #expect(answeredSignIns[0].1 == slot)
            #expect(answeredSignIns[0].2 == .reject)
            try #require(declinedPrompts.count == 1)
            #expect(declinedPrompts[0].0 == f.primary.label)
            #expect(declinedPrompts[0].1 == "p1")
            #expect(store.sheet == nil)
            #expect(store.signIns == [signIn])
            #expect(store.compromiseWarning == [warning])
            // Held pending until sheet onDismiss fires, so dismissal cannot swallow the alert.
            #expect(!store.showsLinkStoppedAlert)
            store.presentPendingLinkStoppedAlert()
            #expect(store.showsLinkStoppedAlert)
            store.dismissLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)
            // Presenting again after dismissal is a no-op.
            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)

            // "Someone Asked Me to Do This" also rejects the sign-in; if MDK already
            // removed the prompt on rejection (unknown_prompt), refusal suppresses the
            // stopped prompt even while the follow-up snapshot refresh is still running.
            let slot2 = hex("d1")
            f.warnings = []
            f.signIns = []
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("p2", .comparing(code: linkCode()), slot: slot2)]
            )
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p2"))
            let refreshCheckpoint = AsyncTestCheckpoint()
            f.answerSignIn = { account, slotID, response in
                answeredSignIns.append((account, slotID, response))
                f.snapshots[account] = deviceLinkSnapshot(prompts: [])
            }
            f.decline = { _, _ in
                throw MarmotKitError.Refused(code: "unknown_prompt")
            }
            f.snapshotRead = { account in
                await refreshCheckpoint.pause()
                return f.snapshots[account] ?? deviceLinkSnapshot()
            }

            let unknownPromptRefuse = Task {
                try await store.refuseLink(promptID: "p2", reason: .someoneAskedMe, using: f.appState)
            }
            await refreshCheckpoint.waitUntilPaused()
            #expect(store.sheet == nil)
            #expect(store.pendingPrompts.isEmpty)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: true) == nil)
            store.present(.approve(promptID: "p2"))
            #expect(store.sheet == nil)
            await refreshCheckpoint.release()
            try await unknownPromptRefuse.value
            f.snapshotRead = nil

            try #require(answeredSignIns.count == 2)
            #expect(answeredSignIns[1].1 == slot2)
            #expect(answeredSignIns[1].2 == .reject)
            #expect(store.sheet == nil)
            #expect(store.pendingPrompts.isEmpty)
            store.presentPendingLinkStoppedAlert()
            #expect(store.showsLinkStoppedAlert)
            store.dismissLinkStoppedAlert()

            // Plain "Not Now" decline never calls answerSignIn.
            let slot3 = hex("d2")
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("p3", .comparing(code: linkCode()), slot: slot3)]
            )
            await store.refresh(using: f.appState)
            f.answerSignIn = nil
            f.decline = { account, _ in
                f.snapshots[account] = deviceLinkSnapshot(prompts: [])
                return deviceLinkSnapshot(prompts: [])
            }
            try await store.decline(promptID: "p3", using: f.appState)
            #expect(store.pendingPrompts.isEmpty)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func refusingPromptStillDeclinesOnExpectedSignInRefusalsAndRetryAfterDeclineFailure() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()

            // Live scam links or sign-ins already answered elsewhere may return one of
            // these refusals from answerSignIn; refusal must still decline the prompt.
            for refusalReason in ["sign_in_unknown", "sign_in_answered", "sign_in_answered_elsewhere"] {
                let promptID = "p-\(refusalReason)"
                let slot = hex("c1")
                f.snapshots[f.primary.label] = deviceLinkSnapshot(
                    prompts: [linkPrompt(promptID, .comparing(code: linkCode()), slot: slot)]
                )
                await store.refresh(using: f.appState)
                store.present(.approve(promptID: promptID))

                var declinedPromptIDs: [String] = []
                f.answerSignIn = { _, _, _ in
                    throw MarmotKitError.Refused(code: refusalReason)
                }
                f.decline = { account, id in
                    declinedPromptIDs.append(id)
                    f.snapshots[account] = deviceLinkSnapshot(prompts: [])
                    return deviceLinkSnapshot(prompts: [])
                }

                try await store.refuseLink(promptID: promptID, reason: .didNotStartThis, using: f.appState)

                #expect(declinedPromptIDs == [promptID])
                #expect(store.sheet == nil)
                #expect(store.pendingPrompts.isEmpty)
                store.presentPendingLinkStoppedAlert()
                #expect(store.showsLinkStoppedAlert)
                store.dismissLinkStoppedAlert()
            }

            // Retry after an initial decline failure: answerSignIn succeeded on attempt 1
            // (so attempt 2 throws sign_in_unknown), and the retry still declines the prompt.
            let retrySlot = hex("c2")
            f.snapshots[f.primary.label] = deviceLinkSnapshot(
                prompts: [linkPrompt("p-retry", .comparing(code: linkCode()), slot: retrySlot)]
            )
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p-retry"))

            var rejectAttempts = 0
            var declineAttempts = 0
            f.answerSignIn = { _, _, _ in
                rejectAttempts += 1
                if rejectAttempts > 1 {
                    throw MarmotKitError.Refused(code: "sign_in_unknown")
                }
            }
            f.decline = { account, _ in
                declineAttempts += 1
                if declineAttempts == 1 {
                    throw MarmotKitError.Runtime(details: "transient decline failure")
                }
                f.snapshots[account] = deviceLinkSnapshot(prompts: [])
                return deviceLinkSnapshot(prompts: [])
            }

            await #expect(throws: Error.self) {
                try await store.refuseLink(promptID: "p-retry", reason: .someoneAskedMe, using: f.appState)
            }
            #expect(store.sheet == .approve(promptID: "p-retry"))
            #expect(store.pendingPrompts.map(\.promptId) == ["p-retry"])
            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)

            try await store.refuseLink(promptID: "p-retry", reason: .someoneAskedMe, using: f.appState)
            #expect(rejectAttempts == 2)
            #expect(declineAttempts == 2)
            #expect(store.sheet == nil)
            #expect(store.pendingPrompts.isEmpty)
            store.presentPendingLinkStoppedAlert()
            #expect(store.showsLinkStoppedAlert)
            store.dismissLinkStoppedAlert()
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func refusingPromptShowsAlertImmediatelyIfSheetDismissedInFlightAndSkipsOnFailure() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let slot = hex("c9")
            let prompt = linkPrompt("p1", .comparing(code: linkCode()), slot: slot)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [prompt])
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p1"))

            // Rejection failure must propagate without falling back to a plain decline,
            // dismissing the sheet, or queueing the alert.
            var declinedOnRejectFailure = false
            f.answerSignIn = { _, _, _ in
                throw MarmotKitError.Refused(code: "device_group_busy")
            }
            f.decline = { _, _ in
                declinedOnRejectFailure = true
                return deviceLinkSnapshot(prompts: [])
            }
            await #expect(throws: Error.self) {
                try await store.refuseLink(promptID: "p1", reason: .didNotStartThis, using: f.appState)
            }
            #expect(!declinedOnRejectFailure)
            #expect(store.sheet == .approve(promptID: "p1"))
            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)

            // Decline failure must neither dismiss the sheet nor queue the alert.
            f.answerSignIn = { _, _, _ in }
            f.decline = { _, _ in
                throw MarmotKitError.Runtime(details: "transient failure")
            }
            await #expect(throws: Error.self) {
                try await store.refuseLink(promptID: "p1", reason: .didNotStartThis, using: f.appState)
            }
            #expect(store.sheet == .approve(promptID: "p1"))
            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)

            // If the user swiped the sheet down while refusal is in flight, the same
            // prompt cannot reopen or trigger a duplicate action until refusal settles,
            // and the alert must surface right away once it finishes.
            let checkpoint = AsyncTestCheckpoint()
            var inFlightDeclineCount = 0
            f.decline = { account, _ in
                inFlightDeclineCount += 1
                await checkpoint.pause()
                f.snapshots[account] = deviceLinkSnapshot(prompts: [])
                return deviceLinkSnapshot(prompts: [])
            }
            let refuseTask = Task {
                try await store.refuseLink(promptID: "p1", reason: .didNotStartThis, using: f.appState)
            }
            await checkpoint.waitUntilPaused()
            // While refusal is in flight, pendingPrompts and the banner hide the prompt
            // so the user never sees a dead Review button, and direct present/duplicate
            // actions on the same prompt are ignored.
            #expect(store.pendingPrompts.isEmpty)
            #expect(store.attentionBanner(using: f.appState, hasVisibleChats: true) == nil)
            store.sheetDismissed(promptID: "p1")
            store.present(.approve(promptID: "p1"))
            #expect(store.sheet == nil)
            // Duplicate refusal or decline while in flight is ignored.
            try await store.refuseLink(promptID: "p1", reason: .someoneAskedMe, using: f.appState)
            try await store.decline(promptID: "p1", using: f.appState)
            #expect(inFlightDeclineCount == 1)
            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)
            await checkpoint.release()
            try await refuseTask.value
            #expect(store.pendingPrompts.isEmpty)
            #expect(store.showsLinkStoppedAlert)

            // Clearing on account switch clears any active or pending alert.
            store.clear()
            #expect(!store.showsLinkStoppedAlert)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func refusingPromptRetainsFeedbackAcrossSuspensionAndDropsOnAccountSwitch() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let prompt = linkPrompt("p1", .preparing)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [prompt])
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p1"))

            // App enters background (suspending the live runtime) while decline is in flight.
            let suspendCheckpoint = AsyncTestCheckpoint()
            f.decline = { _, _ in
                await suspendCheckpoint.pause()
                return deviceLinkSnapshot(prompts: [], newDevice: .linked)
            }
            let suspendedRefuse = Task {
                try await store.refuseLink(promptID: "p1", reason: .didNotStartThis, using: f.appState)
            }
            await suspendCheckpoint.waitUntilPaused()
            let suspensionTask = f.appState.runtimeLifecycle.startRuntimeSuspension()
            #expect(!f.appState.canUseLiveRuntime)
            await suspendCheckpoint.release()
            try await suspendedRefuse.value
            await suspensionTask.value

            // Stale snapshot from the suspended runtime is not applied, but refusal
            // feedback and sheet dismissal are still delivered for the same account.
            #expect(store.snapshot?.newDevice == nil)
            #expect(store.sheet == nil)
            // Same-account runtime rebuild keeps the queued refusal feedback.
            store.clear(keepingPresentation: true)
            store.presentPendingLinkStoppedAlert()
            #expect(store.showsLinkStoppedAlert)
            store.dismissLinkStoppedAlert()
        }

        // Switching accounts while decline is in flight discards refusal feedback.
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let prompt = linkPrompt("p1", .preparing)
            f.snapshots[f.primary.label] = deviceLinkSnapshot(prompts: [prompt])
            let store = f.makeStore()
            await store.refresh(using: f.appState)
            store.present(.approve(promptID: "p1"))

            let switchCheckpoint = AsyncTestCheckpoint()
            f.decline = { _, _ in
                await switchCheckpoint.pause()
                return deviceLinkSnapshot(prompts: [])
            }
            let switchedRefuse = Task {
                try await store.refuseLink(promptID: "p1", reason: .someoneAskedMe, using: f.appState)
            }
            await switchCheckpoint.waitUntilPaused()
            f.appState.activeAccountRef = f.secondary.label
            await switchCheckpoint.release()
            try await switchedRefuse.value

            store.presentPendingLinkStoppedAlert()
            #expect(!store.showsLinkStoppedAlert)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func unknownSignInAndCompromiseNotificationsDeduplicateRespectPreferencesAndIsolateAccounts() async throws {
        try await withTestClient { original in
            try await withTestClient { replacement in
                var scheduled: [UNNotificationRequest] = []
                let removedPending = Mutex<[[String]]>([])
                let removedDelivered = Mutex<[[String]]>([])
                var authStatus: UNAuthorizationStatus = .denied
                var localEnabledByAccount: [String: Bool] = ["primary": false, "secondary": true]

                let notifications = AppNotifications(
                    authorizationStatusProvider: { authStatus },
                    localNotificationsEnabledProvider: { accountRef in
                        localEnabledByAccount[accountRef] ?? true
                    },
                    pendingNotificationRequestsRemover: { ids in
                        removedPending.withLock { $0.append(ids) }
                    },
                    deliveredNotificationIdentifiersRemover: { ids in
                        removedDelivered.withLock { $0.append(ids) }
                    },
                    notificationRequestScheduler: { request in
                        scheduled.append(request)
                    }
                )
                let state = AppState.test(
                    client: original,
                    notifications: notifications,
                    runtimeClientFactory: { _, _, _, _ in replacement },
                    runtimeStarter: { _ in }
                )
                notifications.configure(appState: state)
                let f = DeviceLinkStoreFixture(client: original, state: state)
                state.setPhase(.onboarding)
                let store = f.makeStore()

                let signIn1 = unrecognizedSignIn(slot: hex("c1"), beforeThisDevice: false, signedIn: true, state: .prompt)
                let passiveEarlier = unrecognizedSignIn(slot: hex("c2"), beforeThisDevice: true, signedIn: true, state: .prompt)
                let warning1 = CompromiseWarningItemFfi(
                    reason: .rejectedSignIn, slotIdHex: hex("d1"), keyPackageRefHex: nil, occurredAt: 100
                )
                f.signInsByAccount[f.primary.label] = [signIn1, passiveEarlier]
                f.warningsByAccount[f.primary.label] = [warning1]

                // Denied OS permission holds notifications back without marking them announced.
                await store.refresh(using: f.appState)
                #expect(scheduled.isEmpty)
                // In-app banners and modal still surface even while notifications are off.
                #expect(store.signInAlertTier == .compromise)
                #expect(store.pendingCompromiseModal?.accountIdHex == f.primary.accountIdHex)

                // Granting OS permission still respects per-account localNotificationsEnabled == false.
                authStatus = .authorized
                await store.refresh(using: f.appState)
                #expect(scheduled.isEmpty)

                // Enabling primary's local notifications delivers the held-back alerts once.
                localEnabledByAccount["primary"] = true
                await store.refresh(using: f.appState)
                #expect(scheduled.count == 2)
                let signInReq = try #require(scheduled.first {
                    $0.identifier == LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                        accountIdHex: f.primary.accountIdHex, kind: .signIn
                    )
                })
                let compromiseReq = try #require(scheduled.first {
                    $0.identifier == LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                        accountIdHex: f.primary.accountIdHex, kind: .compromise
                    )
                })
                #expect(!signInReq.content.title.contains(f.primary.label))
                #expect(!signInReq.content.body.contains(f.primary.label))
                #expect(compromiseReq.content.relevanceScore == 1.0)
                #expect(compromiseReq.content.sound != nil)

                // Refreshing again or rebuilding the runtime for the same account does not duplicate.
                await store.refresh(using: f.appState)
                await f.appState.runtimeLifecycle.startRuntimeSuspension().value
                await f.appState.runtimeLifecycle.startForegroundActivation().value
                f.appState.accountStore.accounts = [f.primary, f.secondary]
                f.appState.activeAccountRef = f.primary.label
                await store.refresh(using: f.appState)
                #expect(scheduled.count == 2)

                // An unknown sign-in on an inactive signed-in profile posts its own isolated alert.
                let secondarySignIn = unrecognizedSignIn(slot: hex("e1"), beforeThisDevice: false, signedIn: true, state: .prompt)
                f.signInsByAccount[f.secondary.label] = [secondarySignIn]
                store.observe(
                    .unrecognizedSignInsChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                    using: f.appState
                )
                try await eventually {
                    scheduled.contains {
                        $0.identifier == LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                            accountIdHex: f.secondary.accountIdHex, kind: .signIn
                        )
                    }
                }
                #expect(scheduled.count == 3)

                // Answering/clearing primary's sign-in and compromise warning withdraws primary's notifications.
                f.signInsByAccount[f.primary.label] = [passiveEarlier]
                f.warningsByAccount[f.primary.label] = []
                await store.refresh(using: f.appState)
                await notifications.drainNotificationCenterMutations()
                let primarySignInId = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                    accountIdHex: f.primary.accountIdHex, kind: .signIn
                )
                let primaryCompromiseId = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                    accountIdHex: f.primary.accountIdHex, kind: .compromise
                )
                #expect(removedDelivered.withLock { $0.flatMap { $0 } }.contains(primarySignInId))
                #expect(removedDelivered.withLock { $0.flatMap { $0 } }.contains(primaryCompromiseId))

                // Unlinking secondary clears its alert ledger and withdraws its notifications.
                removedPending.withLock { $0.removeAll() }
                removedDelivered.withLock { $0.removeAll() }
                store.observe(
                    .deviceUnlinked(accountIdHex: f.secondary.accountIdHex, accountLabel: f.secondary.label),
                    using: f.appState
                )
                await notifications.drainNotificationCenterMutations()
                let secondarySignInId = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                    accountIdHex: f.secondary.accountIdHex, kind: .signIn
                )
                #expect(removedPending.withLock { $0.flatMap { $0 } }.contains(secondarySignInId))
                #expect(removedDelivered.withLock { $0.flatMap { $0 } }.contains(secondarySignInId))
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func compromiseModalShowsOncePerItemKeepsRedBannerOnNotNowAndIsolatesAccounts() async throws {
        try await withTestClient { original in
            try await withTestClient { replacement in
                let state = AppState.test(
                    client: original,
                    runtimeClientFactory: { _, _, _, _ in replacement },
                    runtimeStarter: { _ in }
                )
                let f = DeviceLinkStoreFixture(client: original, state: state)
                state.setPhase(.onboarding)
                let store = f.makeStore()
                let warningA = CompromiseWarningItemFfi(
                    reason: .rejectedSignIn, slotIdHex: hex("d1"), keyPackageRefHex: nil, occurredAt: 100
                )
                let warningB = CompromiseWarningItemFfi(
                    reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("d2"), keyPackageRefHex: hex("f2"), occurredAt: 200
                )
                f.warningsByAccount[f.primary.label] = [warningA]
                f.warningsByAccount[f.secondary.label] = [warningB]

                await store.refresh(using: f.appState)
                let modalA = try #require(store.pendingCompromiseModal)
                #expect(modalA.accountIdHex == f.primary.accountIdHex)

                // "Not Now" marks primary's warning seen while leaving the red Chats banner active.
                store.markCompromiseModalSeen(accountIdHex: modalA.accountIdHex, itemKeys: modalA.itemKeys)
                #expect(store.pendingCompromiseModal == nil)
                #expect(store.attentionBanner(using: f.appState, hasVisibleChats: true) == .compromiseWarning)

                // Same-account runtime restart does not re-open the modal for warningA.
                await f.appState.runtimeLifecycle.startRuntimeSuspension().value
                await f.appState.runtimeLifecycle.startForegroundActivation().value
                f.appState.accountStore.accounts = [f.primary, f.secondary]
                f.appState.activeAccountRef = f.primary.label
                await store.refresh(using: f.appState)
                #expect(store.pendingCompromiseModal == nil)

                // Switching to secondary still surfaces secondary's unseen compromise modal.
                f.appState.activeAccountRef = f.secondary.label
                await store.refresh(using: f.appState)
                let modalB = try #require(store.pendingCompromiseModal)
                #expect(modalB.accountIdHex == f.secondary.accountIdHex)

                // A brand-new compromise item on primary re-opens the modal once.
                f.appState.activeAccountRef = f.primary.label
                let warningA2 = CompromiseWarningItemFfi(
                    reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("d3"), keyPackageRefHex: hex("f3"), occurredAt: 300
                )
                f.warningsByAccount[f.primary.label] = [warningA, warningA2]
                await store.refresh(using: f.appState)
                #expect(store.pendingCompromiseModal?.items.count == 2)
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func deviceSecurityNotificationPresentationOptionsAndRoutingHonorUnlinkAndAccountState() async throws {
        try await withTestClient { client in
            var localEnabled = true
            let notifications = AppNotifications(
                localNotificationsEnabledProvider: { _ in localEnabled }
            )
            let state = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: state)
            let primary = accountSummary("primary", byte: "a1")
            let secondary = accountSummary("secondary", byte: "a2")
            var signedOut = accountSummary("signed-out", byte: "a3", signedOut: true)
            signedOut.unlinked = false
            state.accountStore.accounts = [primary, secondary, signedOut]
            state.activeAccountRef = primary.label
            state.setPhase(.ready)

            let activePresentation = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            #expect(await notifications.presentationOptions(for: activePresentation.userInfo) == [.banner, .list, .sound])

            let quietPresentation = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .signIn,
                previewMode: .senderAndMessage,
                quiet: true
            )
            #expect(await notifications.presentationOptions(for: quietPresentation.userInfo) == [.list])

            localEnabled = false
            #expect(await notifications.presentationOptions(for: activePresentation.userInfo) == [])

            localEnabled = true
            state.markAccountUnlinkedAndSweepNotifications(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label
            )
            #expect(await notifications.presentationOptions(for: activePresentation.userInfo) == [])

            // Clear unlink state and verify tapping secondary's notification switches account and queues Devices.
            state.clearUnlinkedNotificationSuppression(forAccountIdHex: secondary.accountIdHex)
            let secondaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .signIn
            )
            state.presentDevices(route: secondaryRoute)
            #expect(state.activeAccountRef == secondary.label)
            #expect(state.navigation.pendingDevicesRoute?.accountIdHex == secondary.accountIdHex)

            // Signed-out accounts are never routed to Devices.
            state.clearPendingDevicesRoute()
            state.presentDevices(route: LocalDevicesNotificationRoute(
                accountIdHex: signedOut.accountIdHex,
                accountRef: signedOut.label,
                kind: .signIn
            ))
            #expect(state.navigation.pendingDevicesRoute == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func compromiseDismissalBindsToOriginalAccountRuntimeAndItemsAcrossAccountSwitch() async throws {
        try await withTestClient { client in
            let f = DeviceLinkStoreFixture(client: client)
            let store = f.makeStore()
            let warningA = CompromiseWarningItemFfi(
                reason: .rejectedSignIn, slotIdHex: hex("e1"), keyPackageRefHex: nil, occurredAt: 100
            )
            let warningA2 = CompromiseWarningItemFfi(
                reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("e3"), keyPackageRefHex: hex("a3"), occurredAt: 300
            )
            let warningB = CompromiseWarningItemFfi(
                reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("e2"), keyPackageRefHex: hex("b2"), occurredAt: 200
            )
            f.warningsByAccount[f.primary.label] = [warningA]
            f.warningsByAccount[f.secondary.label] = [warningB]

            await store.refresh(using: f.appState)
            let modalA = try #require(store.pendingCompromiseModal(for: f.appState))
            #expect(modalA.accountIdHex == f.primary.accountIdHex)

            // Pause MDK dismissal for primary while switching active account to secondary.
            let checkpoint = AsyncTestCheckpoint()
            var dismissedAccounts: [String] = []
            f.dismissCompromise = { account in
                dismissedAccounts.append(account)
                await checkpoint.pause()
            }

            let dismissTask = Task { @MainActor in
                try await store.dismissCompromiseWarning(
                    expectedAccountIdHex: modalA.accountIdHex,
                    expectedRuntimeGeneration: modalA.runtimeGeneration,
                    itemKeys: modalA.itemKeys,
                    using: f.appState
                )
            }
            await checkpoint.waitUntilPaused()

            // Switch to secondary: before store.refresh rebinds scope, active-scoped lookup must hide primary's modal.
            f.appState.activeAccountRef = f.secondary.label
            #expect(store.pendingCompromiseModal(for: f.appState) == nil)
            await store.refresh(using: f.appState)
            #expect(store.pendingCompromiseModal(for: f.appState)?.accountIdHex == f.secondary.accountIdHex)

            // A stale Hide task bound to primary bails out before calling MDK when secondary is active.
            try await store.dismissCompromiseWarning(
                expectedAccountIdHex: modalA.accountIdHex,
                expectedRuntimeGeneration: modalA.runtimeGeneration,
                itemKeys: modalA.itemKeys,
                using: f.appState
            )
            #expect(dismissedAccounts == [f.primary.label])

            // A mismatched runtime generation for secondary also bails out without calling MDK.
            try await store.dismissCompromiseWarning(
                expectedAccountIdHex: f.secondary.accountIdHex,
                expectedRuntimeGeneration: f.appState.runtimeGeneration + 99,
                itemKeys: [CompromiseWarningPresentation.itemKey(warningB)],
                using: f.appState
            )
            #expect(dismissedAccounts == [f.primary.label])

            // Release primary's in-flight dismissal and verify secondary's unseen warning is untouched.
            f.warningsByAccount[f.primary.label] = [warningA, warningA2]
            await checkpoint.release()
            try await dismissTask.value

            #expect(store.pendingCompromiseModal?.accountIdHex == f.secondary.accountIdHex)
            let secondaryRecord = DeviceSecurityAlertLedger.record(
                for: f.secondary.accountIdHex,
                defaults: f.isolatedDefaults
            )
            #expect(secondaryRecord.presentedWarningKeys.isEmpty)

            // Primary's originally displayed warningA was marked seen, while newly arrived warningA2 was not.
            let primaryRecord = DeviceSecurityAlertLedger.record(
                for: f.primary.accountIdHex,
                defaults: f.isolatedDefaults
            )
            #expect(primaryRecord.presentedWarningKeys.contains(CompromiseWarningPresentation.itemKey(warningA)))
            #expect(!primaryRecord.presentedWarningKeys.contains(CompromiseWarningPresentation.itemKey(warningA2)))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func supersededOrClearedSecurityNotificationCannotRecreateWithdrawnAlertOrLedger() async throws {
        try await withTestClient { client in
            let firstAuthCheckpoint = AsyncTestCheckpoint()
            let authAttempt = Mutex<Int>(0)
            let scheduledIDs = Mutex<[String]>([])
            let removedPending = Mutex<[[String]]>([])
            let removedDelivered = Mutex<[[String]]>([])
            let notifications = AppNotifications(
                authorizationStatusProvider: {
                    let count = authAttempt.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if count == 1 {
                        await firstAuthCheckpoint.pause()
                    }
                    return .authorized
                },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { ids in
                    removedPending.withLock { $0.append(ids) }
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(ids) }
                },
                notificationRequestScheduler: { request in
                    scheduledIDs.withLock { $0.append(request.identifier) }
                }
            )
            let state = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: state)
            let f = DeviceLinkStoreFixture(client: client, state: state)
            f.appState.accountStore.accounts = [f.primary]
            let store = f.makeStore()

            // 1. Overlapping empty sign-in refresh supersedes a paused older sign-in post.
            let secondReadCompleted = TestLatch()
            var readCount = 0
            f.signInsRead = {
                readCount += 1
                if readCount == 1 {
                    return [unrecognizedSignIn(slot: hex("c1"))]
                }
                secondReadCompleted.signal()
                return []
            }
            let firstSync = Task { @MainActor in
                await store.refresh(using: f.appState)
            }
            await firstAuthCheckpoint.waitUntilPaused()

            let secondSync = Task { @MainActor in
                await store.refresh(using: f.appState)
            }
            do {
                try await secondReadCompleted.wait()
                // Wait until secondSync applies the empty snapshot and synchronously bumps
                // the per-account notification revision before resuming firstSync.
                try await eventually { store.signIns.isEmpty }
                await Task.yield()
                await firstAuthCheckpoint.release()
                await firstSync.value
                await secondSync.value
            } catch {
                await firstAuthCheckpoint.release()
                await firstSync.value
                await secondSync.value
                throw error
            }

            #expect(scheduledIDs.withLock { $0 }.isEmpty)
            let afterEmpty = DeviceSecurityAlertLedger.record(
                for: f.primary.accountIdHex,
                defaults: f.isolatedDefaults
            )
            #expect(afterEmpty.shownReviewCount == 0)
            #expect(afterEmpty.announcedSignInSlots.isEmpty)

            // 2. Account exit / clearAccountAlertState during an in-flight compromise add
            //    withdraws the just-scheduled alert and never writes back to the ledger.
            let addCheckpoint = AsyncTestCheckpoint()
            let scheduledCompromiseIDs = Mutex<[String]>([])
            let pendingCompromiseStore = Mutex<Set<String>>([])
            let deliveredCompromiseStore = Mutex<Set<String>>([])
            let exitNotifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { ids in
                    pendingCompromiseStore.withLock { store in
                        for id in ids { store.remove(id) }
                    }
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    deliveredCompromiseStore.withLock { store in
                        for id in ids { store.remove(id) }
                    }
                },
                notificationRequestScheduler: { request in
                    await addCheckpoint.pause()
                    scheduledCompromiseIDs.withLock { $0.append(request.identifier) }
                    pendingCompromiseStore.withLock { $0.insert(request.identifier) }
                    deliveredCompromiseStore.withLock { $0.insert(request.identifier) }
                }
            )
            let exitState = AppState.test(client: client, notifications: exitNotifications)
            exitNotifications.configure(appState: exitState)
            let exitFixture = DeviceLinkStoreFixture(client: client, state: exitState)
            let exitStore = exitFixture.makeStore()
            exitFixture.warningsByAccount[exitFixture.primary.label] = [
                CompromiseWarningItemFfi(
                    reason: .rejectedSignIn, slotIdHex: hex("f9"), keyPackageRefHex: nil, occurredAt: 500
                )
            ]

            let compromiseSync = Task { @MainActor in
                await exitStore.refresh(using: exitFixture.appState)
            }
            await addCheckpoint.waitUntilPaused()

            // Clear alert state and drain its pre-add withdrawal while addNotificationRequest
            // is still paused, before the request has entered Notification Center.
            exitStore.clearAccountAlertState(
                accountIdHex: exitFixture.primary.accountIdHex,
                notifications: exitNotifications
            )
            await exitNotifications.drainNotificationCenterMutations()
            #expect(pendingCompromiseStore.withLock { $0.isEmpty })
            #expect(deliveredCompromiseStore.withLock { $0.isEmpty })

            // Release the late-completing add: post-add cleanup in AppNotifications must
            // withdraw the newly accepted request from both pending and delivered stores.
            await addCheckpoint.release()
            await compromiseSync.value
            await exitNotifications.drainNotificationCenterMutations()

            let expectedCompromiseID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: exitFixture.primary.accountIdHex,
                kind: .compromise
            )
            #expect(scheduledCompromiseIDs.withLock { $0 } == [expectedCompromiseID])
            #expect(pendingCompromiseStore.withLock { $0.isEmpty })
            #expect(deliveredCompromiseStore.withLock { $0.isEmpty })
            let afterClear = DeviceSecurityAlertLedger.record(
                for: exitFixture.primary.accountIdHex,
                defaults: exitFixture.isolatedDefaults
            )
            #expect(afterClear.announcedWarningKeys.isEmpty)

            // 3. Disabling local notifications while addNotificationRequest is in flight
            //    withdraws the accepted request and returns false.
            let prefCheckpoint = AsyncTestCheckpoint()
            let localEnabled = Mutex(true)
            let prefRemovedPending = Mutex<[[String]]>([])
            let prefRemovedDelivered = Mutex<[[String]]>([])
            let prefNotifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in localEnabled.withLock { $0 } },
                pendingNotificationRequestsRemover: { ids in
                    prefRemovedPending.withLock { $0.append(ids) }
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    prefRemovedDelivered.withLock { $0.append(ids) }
                },
                notificationRequestScheduler: { _ in
                    await prefCheckpoint.pause()
                }
            )
            let prefTask = Task { @MainActor in
                await prefNotifications.presentDeviceSecurityNotification(
                    accountIdHex: f.primary.accountIdHex,
                    accountRef: f.primary.label,
                    kind: .signIn
                )
            }
            await prefCheckpoint.waitUntilPaused()
            localEnabled.withLock { $0 = false }
            await prefCheckpoint.release()
            let presentedAfterDisable = await prefTask.value
            let expectedSignInID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: f.primary.accountIdHex,
                kind: .signIn
            )
            #expect(!presentedAfterDisable)
            #expect(prefRemovedPending.withLock { $0.flatMap { $0 } }.contains(expectedSignInID))
            #expect(prefRemovedDelivered.withLock { $0.flatMap { $0 } }.contains(expectedSignInID))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func coldLaunchNotificationRoutesPreserveTapOrderAndChatSupersedesDevicesRoute() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let chatRoute = LocalNotificationRoute(
                accountRef: primary.label,
                groupIdHex: hex("77"),
                notificationKey: "chat-77",
                messageIdHex: nil
            )
            let devicesRoute = LocalDevicesNotificationRoute(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .signIn
            )

            // 1. Devices tapped first, then Chat tapped second -> Chat wins on flush.
            let notifications1 = AppNotifications()
            let state1 = AppState.test(client: client, notifications: notifications1)
            state1.accountStore.accounts = [primary]
            state1.activeAccountRef = primary.label
            state1.setPhase(.onboarding)
            notifications1.configure(appState: state1)

            notifications1.handle(devicesRoute: devicesRoute)
            await notifications1.dispatchActionResponse(.openChat(chatRoute))
            #expect(state1.pendingChatId == nil)
            #expect(state1.navigation.pendingDevicesRoute == nil)

            state1.setPhase(.ready)
            notifications1.configure(appState: state1)
            #expect(state1.pendingChatId == chatRoute.groupIdHex)
            #expect(state1.navigation.pendingDevicesRoute == nil)

            // 2. Chat tapped first, then Devices tapped second -> Devices wins on flush.
            let notifications2 = AppNotifications()
            let state2 = AppState.test(client: client, notifications: notifications2)
            state2.accountStore.accounts = [primary]
            state2.activeAccountRef = primary.label
            state2.setPhase(.onboarding)
            notifications2.configure(appState: state2)

            await notifications2.dispatchActionResponse(.openChat(chatRoute))
            notifications2.handle(devicesRoute: devicesRoute)

            state2.setPhase(.ready)
            notifications2.configure(appState: state2)
            #expect(state2.navigation.pendingDevicesRoute?.accountIdHex == primary.accountIdHex)
            #expect(state2.pendingChatId == nil)

            // 3. Warm presentChat clears an existing pendingDevicesRoute.
            state2.presentChat(groupIdHex: chatRoute.groupIdHex, accountRef: primary.label)
            #expect(state2.pendingChatId == chatRoute.groupIdHex)
            #expect(state2.navigation.pendingDevicesRoute == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func signOutClearDoesNotResurrectDismissedCompromiseModalAndExitSuppressesModal() async throws {
        try await withTestClient { client in
            let notifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { _ in }
            )
            let state = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: state)
            let f = DeviceLinkStoreFixture(client: client, state: state)
            let store = f.makeStore()
            let warning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn,
                slotIdHex: hex("e2"),
                keyPackageRefHex: nil,
                occurredAt: 700
            )
            f.warningsByAccount[f.primary.label] = [warning]
            await store.refresh(using: f.appState)

            // 1. User dismisses the compromise warning modal ("Not Now").
            let initialModal = try #require(store.pendingCompromiseModal(for: f.appState))
            store.markCompromiseModalSeen(
                accountIdHex: initialModal.accountIdHex,
                itemKeys: initialModal.itemKeys
            )
            #expect(store.pendingCompromiseModal(for: f.appState) == nil)

            // 2. Mid-sign-out teardown clears alert state while primary is still active:
            //    active-account store state clears too, so the dismissed modal never resurrects.
            store.clearAccountAlertState(
                accountIdHex: f.primary.accountIdHex,
                notifications: notifications
            )
            #expect(!store.isAvailable)
            #expect(store.compromiseWarning.isEmpty)
            #expect(store.pendingCompromiseModal(for: f.appState) == nil)

            // 3. Even an unseen compromise warning stays suppressed while account exit is in progress.
            let exitStarted = TestLatch()
            let exitRelease = TestLatch()
            let exitState = AppState.test(client: client, notifications: notifications)
            exitState.setPhase(.ready)
            let exitFixture = DeviceLinkStoreFixture(client: client, state: exitState)
            let exitStore = exitFixture.makeStore()
            exitFixture.warningsByAccount[exitFixture.primary.label] = [warning]
            await exitStore.refresh(using: exitState)
            #expect(exitStore.pendingCompromiseModal(for: exitState) != nil)

            // Pause real signOut via the existing DEBUG exit hook so isAccountExitInProgress == true
            // while activeAccount is still primary.
            exitState.afterAccountExitClientCapturedForTesting = {
                exitStarted.signal()
                await exitRelease.hold()
            }
            let signOutTask = Task { @MainActor in
                await exitState.signOut()
            }
            try await exitStarted.wait()
            #expect(exitState.isAccountExitInProgress)
            #expect(exitState.isAccountExiting(
                accountIdHex: exitFixture.primary.accountIdHex,
                accountRef: exitFixture.primary.label
            ))
            #expect(!exitState.isAccountExiting(
                accountIdHex: exitFixture.secondary.accountIdHex,
                accountRef: exitFixture.secondary.label
            ))
            #expect(!exitState.blocksAccountWork)
            #expect(exitStore.pendingCompromiseModal(for: exitState) == nil)
            exitRelease.signal()
            _ = await signOutTask.value
            #expect(!exitState.isAccountExiting(
                accountIdHex: exitFixture.primary.accountIdHex,
                accountRef: exitFixture.primary.label
            ))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func clearingActiveAccountAlertStatePreservesAnotherProfilesPendingNotification() async throws {
        try await withTestClient { client in
            let authEntered = TestLatch()
            let authRelease = TestLatch()
            let scheduledIDs = Mutex<[String]>([])
            let notifications = AppNotifications(
                authorizationStatusProvider: {
                    authEntered.signal()
                    await authRelease.hold()
                    return .authorized
                },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { request in
                    scheduledIDs.withLock { $0.append(request.identifier) }
                }
            )
            let state = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: state)
            let f = DeviceLinkStoreFixture(client: client, state: state)
            let store = f.makeStore()

            // Initial refresh establishes primary scope without pending alerts.
            await store.refresh(using: state)

            // Secondary receives a new sign-in while primary is active; pause inside authorization check.
            let secondarySignIn = unrecognizedSignIn(
                slot: hex("b1"),
                beforeThisDevice: false,
                signedIn: true,
                state: .prompt
            )
            f.signInsByAccount[f.secondary.label] = [secondarySignIn]

            let secondaryNotifyTask = Task { @MainActor in
                await store.refresh(using: state)
            }
            try await authEntered.wait()

            // Active primary is cleared/unlinked: primary presentation clears, but secondary's pending notification continues.
            store.clearAccountAlertState(accountIdHex: f.primary.accountIdHex, notifications: notifications)
            #expect(!store.isAvailable)

            authRelease.signal()
            await secondaryNotifyTask.value
            #expect(scheduledIDs.withLock { $0.count } == 1)

            // Global clear() (used on runtime replacement / erasure) still invalidates another profile's pending notification.
            let globalEntered = TestLatch()
            let globalRelease = TestLatch()
            let globalScheduled = Mutex<[String]>([])
            let globalNotifications = AppNotifications(
                authorizationStatusProvider: {
                    globalEntered.signal()
                    await globalRelease.hold()
                    return .authorized
                },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { request in
                    globalScheduled.withLock { $0.append(request.identifier) }
                }
            )
            let globalState = AppState.test(client: client, notifications: globalNotifications)
            globalNotifications.configure(appState: globalState)
            let globalFixture = DeviceLinkStoreFixture(client: client, state: globalState)
            let globalStore = globalFixture.makeStore()
            await globalStore.refresh(using: globalState)

            globalFixture.signInsByAccount[globalFixture.secondary.label] = [secondarySignIn]
            let globalNotifyTask = Task { @MainActor in
                await globalStore.refresh(using: globalState)
            }
            try await globalEntered.wait()

            globalStore.clear()
            globalRelease.signal()
            await globalNotifyTask.value
            #expect(globalScheduled.withLock { $0.isEmpty })
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func removingInactiveProfileDoesNotSuppressActiveProfilesSecurityNotification() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Inactive profile removal notification check timed out", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let inactiveAccount = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account

            let authEntered = TestLatch()
            let authRelease = TestLatch()
            defer { authRelease.signal() }
            let exitEntered = TestLatch()
            let exitRelease = TestLatch()
            defer { exitRelease.signal() }
            let scheduledIDs = Mutex<[String]>([])
            let withdrawnIDs = Mutex<[String]>([])
            let pausedRemovalLookup = Mutex(false)

            let notifications = AppNotifications(
                authorizationStatusProvider: {
                    authEntered.signal()
                    await authRelease.hold()
                    return .authorized
                },
                pendingNotificationDescriptorsProvider: {
                    let shouldPause = pausedRemovalLookup.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldPause {
                        exitEntered.signal()
                        await exitRelease.hold()
                    }
                    return []
                },
                deliveredNotificationDescriptorsProvider: { [] },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { ids in
                    withdrawnIDs.withLock { $0.append(contentsOf: ids) }
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    withdrawnIDs.withLock { $0.append(contentsOf: ids) }
                },
                notificationRequestScheduler: { request in
                    scheduledIDs.withLock { $0.append(request.identifier) }
                }
            )
            let draftDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: draftDirectory) }
            let draftStore = SignUpDraftStore(directory: draftDirectory)
            let suiteName = "DeviceLinkInactiveRemovalTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let state = AppState.test(
                client: client,
                notifications: notifications,
                signUpDraftStore: draftStore,
                accountDefaults: defaults,
                preferenceDefaults: defaults
            )
            notifications.configure(appState: state)
            let f = DeviceLinkStoreFixture(client: client, state: state)
            let activeAccount = f.primary
            state.setPhase(.ready)
            state.setAppSceneActive(true)
            state.accountStore.accounts = [activeAccount, inactiveAccount]
            state.activeAccountRef = activeAccount.label
            #expect(inactiveAccount.localSigning)
            #expect(state.activeAccountRef != inactiveAccount.label)

            var draft = SignUpDraft()
            draft.stage = .setup
            draft.accountID = inactiveAccount.accountIdHex
            draft.accountRef = inactiveAccount.label
            await state.signUpModel.configurePersistence(store: draftStore, restored: draft)

            f.signInsByAccount[activeAccount.label] = [
                unrecognizedSignIn(slot: hex("d1"), beforeThisDevice: false, signedIn: true, state: .prompt)
            ]
            f.warningsByAccount[activeAccount.label] = [
                CompromiseWarningItemFfi(
                    reason: .rejectedSignIn,
                    slotIdHex: hex("d2"),
                    keyPackageRefHex: nil,
                    occurredAt: 700
                )
            ]
            let store = f.makeStore()

            // Start active profile A's security notification and pause it mid-authorization.
            let activeNotifyTask = Task { @MainActor in
                await store.refresh(using: state)
            }
            try await authEntered.wait()

            // Start removing inactive profile B while A stays active, pausing mid-exit while `isSigningOut == true`.
            #expect(state.isUnfinishedSignUpAccount(inactiveAccount.accountIdHex))
            let removeFailure = Mutex<(any Error)?>(nil)
            let removeInactiveTask = Task { @MainActor in
                do {
                    try await state.removeUnfinishedSignUpAccount(inactiveAccount)
                } catch {
                    removeFailure.withLock { $0 = error }
                    exitEntered.signal()
                    throw error
                }
            }
            try await exitEntered.wait()
            if let error = removeFailure.withLock({ $0 }) {
                throw error
            }
            #expect(state.isAccountExitInProgress)
            #expect(state.isAccountExiting(
                accountIdHex: inactiveAccount.accountIdHex,
                accountRef: inactiveAccount.label
            ))
            #expect(!state.isAccountExiting(
                accountIdHex: activeAccount.accountIdHex,
                accountRef: activeAccount.label
            ))
            #expect(state.activeAccountRef == activeAccount.label)

            // Resume active profile A's security notifications during B's exit: both sign-in and
            // compromise notifications (and the unseen compromise modal) stay eligible for A.
            authRelease.signal()
            await activeNotifyTask.value

            let expectedSignInID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: activeAccount.accountIdHex,
                kind: .signIn
            )
            let expectedCompromiseID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: activeAccount.accountIdHex,
                kind: .compromise
            )
            #expect(Set(scheduledIDs.withLock { $0 }) == Set([expectedSignInID, expectedCompromiseID]))
            #expect(!withdrawnIDs.withLock { $0 }.contains(expectedSignInID))
            #expect(!withdrawnIDs.withLock { $0 }.contains(expectedCompromiseID))
            #expect(store.pendingCompromiseModal(for: state) != nil)
            #expect(
                DeviceSecurityAlertLedger.record(for: activeAccount.accountIdHex, defaults: f.isolatedDefaults)
                    .announcedSignInSlots == [hex("d1")]
            )

            exitRelease.signal()
            try await removeInactiveTask.value
            #expect(!state.isAccountExiting(
                accountIdHex: inactiveAccount.accountIdHex,
                accountRef: inactiveAccount.label
            ))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func otherProfileAlertReadsSurviveActiveProfileClearButDropOnGlobalClear() async throws {
        try await withTestClient { client in
            let scheduledIDs = Mutex<[String]>([])
            let notifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { request in
                    scheduledIDs.withLock { $0.append(request.identifier) }
                }
            )
            let state = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: state)
            let f = DeviceLinkStoreFixture(client: client, state: state)
            let store = f.makeStore()
            await store.refresh(using: state)

            let signInReadEntered = TestLatch()
            let signInReadRelease = TestLatch()
            defer { signInReadRelease.signal() }
            let compromiseReadEntered = TestLatch()
            let compromiseReadRelease = TestLatch()
            defer { compromiseReadRelease.signal() }

            let secondarySignIn = unrecognizedSignIn(
                slot: hex("c3"),
                beforeThisDevice: false,
                signedIn: true,
                state: .prompt
            )
            let secondaryWarning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn,
                slotIdHex: hex("c4"),
                keyPackageRefHex: nil,
                occurredAt: 800
            )
            let secondaryLabel = f.secondary.label
            f.signInsReadByAccount = { account in
                guard account == secondaryLabel else { return [] }
                signInReadEntered.signal()
                await signInReadRelease.hold()
                return [secondarySignIn]
            }
            f.compromiseReadByAccount = { account in
                guard account == secondaryLabel else { return [] }
                compromiseReadEntered.signal()
                await compromiseReadRelease.hold()
                return [secondaryWarning]
            }

            // Trigger both other-profile reads for secondary while primary is active.
            store.observe(
                .unrecognizedSignInsChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: secondaryLabel),
                using: state
            )
            store.observe(
                .compromiseWarningChanged(accountIdHex: f.secondary.accountIdHex, accountLabel: secondaryLabel),
                using: state
            )
            try await signInReadEntered.wait()
            try await compromiseReadEntered.wait()

            // Active profile primary clears/exits while secondary's reads are still in flight.
            store.clearAccountAlertState(accountIdHex: f.primary.accountIdHex, notifications: notifications)
            #expect(!store.isAvailable)

            signInReadRelease.signal()
            compromiseReadRelease.signal()

            let expectedSignInID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: f.secondary.accountIdHex,
                kind: .signIn
            )
            let expectedCompromiseID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: f.secondary.accountIdHex,
                kind: .compromise
            )
            try await eventually {
                Set(scheduledIDs.withLock { $0 }) == Set([expectedSignInID, expectedCompromiseID])
            }

            // Global clear() (runtime replacement / erasure) still drops in-flight other-profile reads.
            let globalScheduled = Mutex<[String]>([])
            let globalNotifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { request in
                    globalScheduled.withLock { $0.append(request.identifier) }
                }
            )
            let globalState = AppState.test(client: client, notifications: globalNotifications)
            globalNotifications.configure(appState: globalState)
            let globalFixture = DeviceLinkStoreFixture(client: client, state: globalState)
            let globalStore = globalFixture.makeStore()
            await globalStore.refresh(using: globalState)

            let globalReadEntered = TestLatch()
            let globalReadRelease = TestLatch()
            defer { globalReadRelease.signal() }
            let globalSecondaryLabel = globalFixture.secondary.label
            globalFixture.signInsReadByAccount = { account in
                guard account == globalSecondaryLabel else { return [] }
                globalReadEntered.signal()
                await globalReadRelease.hold()
                return [secondarySignIn]
            }
            let refreshTask = Task { @MainActor in
                await globalStore.refresh(using: globalState)
            }
            try await globalReadEntered.wait()
            globalStore.clear()
            globalReadRelease.signal()
            await refreshTask.value
            #expect(globalScheduled.withLock { $0 }.isEmpty)
            #expect(
                DeviceSecurityAlertLedger.record(
                    for: globalFixture.secondary.accountIdHex,
                    defaults: globalFixture.isolatedDefaults
                ).announcedSignInSlots.isEmpty
            )
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func globalClearDropsInFlightOtherProfileCompromiseRead() async throws {
        try await withTestClient { client in
            let globalScheduled = Mutex<[String]>([])
            let globalNotifications = AppNotifications(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { _ in },
                notificationRequestScheduler: { request in
                    globalScheduled.withLock { $0.append(request.identifier) }
                }
            )
            let globalState = AppState.test(client: client, notifications: globalNotifications)
            globalNotifications.configure(appState: globalState)
            let globalFixture = DeviceLinkStoreFixture(client: client, state: globalState)
            let globalStore = globalFixture.makeStore()
            await globalStore.refresh(using: globalState)

            let compromiseReadEntered = TestLatch()
            let compromiseReadRelease = TestLatch()
            defer { compromiseReadRelease.signal() }
            let secondaryLabel = globalFixture.secondary.label
            let secondaryWarning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn,
                slotIdHex: hex("c9"),
                keyPackageRefHex: nil,
                occurredAt: 2_500
            )
            globalFixture.signInsReadByAccount = { _ in [] }
            globalFixture.compromiseReadByAccount = { account in
                guard account == secondaryLabel else { return [] }
                compromiseReadEntered.signal()
                await compromiseReadRelease.hold()
                return [secondaryWarning]
            }

            let refreshTask = Task { @MainActor in
                await globalStore.refresh(using: globalState)
            }
            try await compromiseReadEntered.wait()
            globalStore.clear()
            compromiseReadRelease.signal()
            await refreshTask.value

            #expect(globalScheduled.withLock { $0 }.isEmpty)
            #expect(
                DeviceSecurityAlertLedger.record(
                    for: globalFixture.secondary.accountIdHex,
                    defaults: globalFixture.isolatedDefaults
                ).announcedWarningKeys.isEmpty
            )
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func foregroundDeviceSecurityNotificationSuppressesDepartingProfileDuringSignOutWhileKeepingOtherProfile() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Sign-out foreground presentation test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            #expect(primary.accountIdHex != secondary.accountIdHex)
            #expect(primary.label != secondary.label)

            let primarySettingsPaused = TestLatch()
            let releasePrimarySettings = TestLatch()
            defer { releasePrimarySettings.signal() }
            let secondarySettingsPaused = TestLatch()
            let releaseSecondarySettings = TestLatch()
            defer { releaseSecondarySettings.signal() }
            let pausePrimary = Mutex(true)
            let pauseSecondary = Mutex(true)

            let notifications = AppNotifications(
                localNotificationsEnabledProvider: { accountRef in
                    if accountRef == primary.label, pausePrimary.withLock({ let p = $0; $0 = false; return p }) {
                        primarySettingsPaused.signal()
                        await releasePrimarySettings.hold()
                    } else if accountRef == secondary.label, pauseSecondary.withLock({ let p = $0; $0 = false; return p }) {
                        secondarySettingsPaused.signal()
                        await releaseSecondarySettings.hold()
                    }
                    return true
                }
            )
            struct RefreshFailure: Error {}
            let shouldFailRefresh = Mutex(false)
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { client in
                        if shouldFailRefresh.withLock({ $0 }) {
                            throw RefreshFailure()
                        }
                        return try await client.listAccounts()
                    },
                    onboardingSnapshot: { _, _ in nil }
                )
            )
            notifications.configure(appState: appState)
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let primaryActive = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            let primaryQuiet = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .signIn,
                previewMode: .senderAndMessage,
                quiet: true
            )
            let secondaryActive = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            let secondaryQuiet = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .signIn,
                previewMode: .senderAndMessage,
                quiet: true
            )

            // 1. Start foreground presentation lookups for both profiles and pause on settings reads.
            let primaryOptionsTask = Task { @MainActor in
                await notifications.presentationOptions(for: primaryActive.userInfo)
            }
            let secondaryOptionsTask = Task { @MainActor in
                await notifications.presentationOptions(for: secondaryActive.userInfo)
            }
            try await primarySettingsPaused.wait()
            try await secondarySettingsPaused.wait()

            // 2. Initiate ordinary sign-out for the primary profile and hold it mid-exit.
            let signOutCheckpoint = AsyncTestCheckpoint()
            appState.afterAccountExitClientCapturedForTesting = {
                await signOutCheckpoint.pause()
            }
            let signOutTask = Task { @MainActor in
                await appState.signOut()
            }
            await signOutCheckpoint.waitUntilPaused()

            // 3. Release both settings lookups while primary is signing out:
            //    departing primary is suppressed; unaffected secondary still presents normally.
            releasePrimarySettings.signal()
            releaseSecondarySettings.signal()
            #expect(await primaryOptionsTask.value == [])
            #expect(await notifications.presentationOptions(for: primaryQuiet.userInfo) == [])
            #expect(await secondaryOptionsTask.value == [.banner, .list, .sound])
            #expect(await notifications.presentationOptions(for: secondaryQuiet.userInfo) == [.list])

            // 4. Finish sign-out with `refreshAccounts()` failing: committed sign-out is
            //    still reflected locally so primary stays suppressed after exit teardown ends,
            //    while unaffected secondary continues presenting normally.
            shouldFailRefresh.withLock { $0 = true }
            await signOutCheckpoint.release()
            let signedOut = await signOutTask.value
            appState.afterAccountExitClientCapturedForTesting = nil
            #expect(signedOut)
            #expect(!appState.isAccountExiting(accountIdHex: primary.accountIdHex, accountRef: primary.label))
            #expect(appState.pendingWipeReport != nil)
            #expect(appState.accounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == true)
            #expect(await notifications.presentationOptions(for: primaryActive.userInfo) == [])
            #expect(await notifications.presentationOptions(for: primaryQuiet.userInfo) == [])
            #expect(await notifications.presentationOptions(for: secondaryActive.userInfo) == [.banner, .list, .sound])
            #expect(await notifications.presentationOptions(for: secondaryQuiet.userInfo) == [.list])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func deviceSecurityNotificationRoutingRejectsDepartingProfileForPendingAndNewRoutesWhileKeepingOtherProfile() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Sign-out devices route test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            #expect(primary.accountIdHex != secondary.accountIdHex)

            struct RefreshFailure: Error {}
            let shouldFailRefresh = Mutex(false)
            let notifications = AppNotifications.test()
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { client in
                        if shouldFailRefresh.withLock({ $0 }) {
                            throw RefreshFailure()
                        }
                        return try await client.listAccounts()
                    },
                    onboardingSnapshot: { _, _ in nil }
                )
            )
            notifications.configure(appState: appState)
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let primaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise
            )
            let secondaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .signIn
            )

            // 1. Admit a pending Devices route for primary before sign-out starts.
            appState.presentDevices(route: primaryRoute)
            let pendingPrimary = try #require(appState.navigation.pendingDevicesRoute)
            #expect(pendingPrimary.accountIdHex == primary.accountIdHex)
            #expect(appState.canConsumePendingDevicesRoute(pendingPrimary))

            // 2. Start ordinary sign-out for primary and pause while primary's row is still signed in.
            let signOutCheckpoint = AsyncTestCheckpoint()
            appState.afterAccountExitClientCapturedForTesting = {
                await signOutCheckpoint.pause()
            }
            let signOutTask = Task { @MainActor in
                await appState.signOut()
            }
            await signOutCheckpoint.waitUntilPaused()

            // Deferred consumption must reject the already-pending route for the exiting profile.
            #expect(!appState.canConsumePendingDevicesRoute(pendingPrimary))
            appState.clearPendingDevicesRoute()
            #expect(appState.navigation.pendingDevicesRoute == nil)

            // A new notification tap for the departing profile must not be admitted during exit.
            appState.presentDevices(route: primaryRoute)
            #expect(appState.navigation.pendingDevicesRoute == nil)

            // A notification tap for the unaffected profile remains eligible for admission & consumption.
            appState.presentDevices(route: secondaryRoute)
            let pendingSecondary = try #require(appState.navigation.pendingDevicesRoute)
            #expect(pendingSecondary.accountIdHex == secondary.accountIdHex)
            #expect(appState.activeAccountRef == secondary.label)
            #expect(appState.canConsumePendingDevicesRoute(pendingSecondary))
            appState.clearPendingDevicesRoute()

            // 3. Complete sign-out with `refreshAccounts()` failing: primary stays rejected
            //    after exit finishes, while secondary remains eligible.
            shouldFailRefresh.withLock { $0 = true }
            await signOutCheckpoint.release()
            let signedOut = await signOutTask.value
            appState.afterAccountExitClientCapturedForTesting = nil
            #expect(signedOut)
            #expect(!appState.isAccountExiting(accountIdHex: primary.accountIdHex, accountRef: primary.label))

            appState.presentDevices(route: primaryRoute)
            #expect(appState.navigation.pendingDevicesRoute == nil)

            appState.presentDevices(route: secondaryRoute)
            let postSignOutSecondary = try #require(appState.navigation.pendingDevicesRoute)
            #expect(postSignOutSecondary.accountIdHex == secondary.accountIdHex)
            #expect(appState.canConsumePendingDevicesRoute(postSignOutSecondary))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func overlappingAccountRefreshCannotRestoreSignedOutProfileWhileSubsequentSignInRestoresEligibility() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Overlapping refresh sign-out test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            #expect(primary.accountIdHex != secondary.accountIdHex)

            let staleRefreshPaused = TestLatch()
            let releaseStaleRefresh = TestLatch()
            defer { releaseStaleRefresh.signal() }
            let pauseNextPrimarySnapshot = Mutex(true)

            let notifications = AppNotifications.test(
                localNotificationsEnabledProvider: { _ in true }
            )
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { try await $0.listAccounts() },
                    onboardingSnapshot: { _, accountIdHex in
                        if accountIdHex == primary.accountIdHex,
                           pauseNextPrimarySnapshot.withLock({ armed -> Bool in
                               guard armed else { return false }
                               armed = false
                               return true
                           }) {
                            staleRefreshPaused.signal()
                            await releaseStaleRefresh.hold()
                        }
                        return nil
                    }
                )
            )
            notifications.configure(appState: appState)
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let primaryActive = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            let secondaryActive = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            let primaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise
            )
            let secondaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label,
                kind: .signIn
            )

            // 1. Start an independent refresh before sign-out; pause it after it reads
            //    the pre-sign-out signed-in row for `primary` and awaits onboarding snapshots.
            let staleRefreshTask = Task { @MainActor in
                try? await appState.refreshAccounts(refreshUnreadSummaries: false)
            }
            try await staleRefreshPaused.wait()

            // 2. Commit ordinary sign-out for `primary` while the earlier refresh is paused.
            let signedOut = await appState.signOut()
            #expect(signedOut)
            #expect(!appState.isAccountExiting(accountIdHex: primary.accountIdHex, accountRef: primary.label))
            #expect(appState.accounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == true)

            // 3. Let the stale pre-sign-out refresh finish: it must NOT overwrite `primary`
            //    back to signed-in or restore notification / Devices routing eligibility.
            releaseStaleRefresh.signal()
            await staleRefreshTask.value

            #expect(appState.accounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == true)
            #expect(await notifications.presentationOptions(for: primaryActive.userInfo) == [])
            appState.presentDevices(route: primaryRoute)
            #expect(appState.navigation.pendingDevicesRoute == nil)

            // Unaffected secondary profile remains eligible for notifications and Devices routing.
            #expect(await notifications.presentationOptions(for: secondaryActive.userInfo) == [.banner, .list, .sound])
            appState.presentDevices(route: secondaryRoute)
            let secondaryPending = try #require(appState.navigation.pendingDevicesRoute)
            #expect(secondaryPending.accountIdHex == secondary.accountIdHex)
            #expect(appState.canConsumePendingDevicesRoute(secondaryPending))
            appState.clearPendingDevicesRoute()

            // 4. Legitimate subsequent sign-in restores `primary`'s eligibility cleanly.
            await appState.activateAccount(primary.label)
            #expect(appState.activeAccountRef == primary.label)
            #expect(appState.accounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == false)
            #expect(await notifications.presentationOptions(for: primaryActive.userInfo) == [.banner, .list, .sound])
            appState.presentDevices(route: primaryRoute)
            let restoredPrimary = try #require(appState.navigation.pendingDevicesRoute)
            #expect(restoredPrimary.accountIdHex == primary.accountIdHex)
            #expect(appState.canConsumePendingDevicesRoute(restoredPrimary))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func sequentialTwoProfileSignInPreservesFirstProfileEligibilityWhenSecondRefreshFails() async throws {
        enum RefreshFailure: Error { case transient }

        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Two-profile sign-in ordering test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            _ = try await client.signOut(accountRef: primary.label, deleteKeyPackages: false)
            _ = try await client.signOut(accountRef: secondary.label, deleteKeyPackages: false)
            let signedOutAccounts = try await client.listAccounts()
            #expect(signedOutAccounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == true)
            #expect(signedOutAccounts.first(where: { $0.accountIdHex == secondary.accountIdHex })?.signedOut == true)

            let firstRefreshPaused = TestLatch()
            let releaseFirstRefresh = TestLatch()
            defer { releaseFirstRefresh.signal() }
            let listCalls = Mutex(0)

            let notifications = AppNotifications.test(
                localNotificationsEnabledProvider: { _ in true }
            )
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { refreshClient in
                        let call = listCalls.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        if call == 2 {
                            throw RefreshFailure.transient
                        }
                        return try await refreshClient.listAccounts()
                    },
                    onboardingSnapshot: { _, accountIdHex in
                        if accountIdHex == primary.accountIdHex,
                           listCalls.withLock({ $0 == 1 }) {
                            firstRefreshPaused.signal()
                            await releaseFirstRefresh.hold()
                        }
                        return nil
                    }
                )
            )
            notifications.configure(appState: appState)
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = signedOutAccounts
            appState.activeAccountRef = nil

            // 1. Start signing in `primary`; pause its refresh in onboarding reads.
            let firstSignIn = Task { @MainActor in
                await appState.activateAccount(primary.label)
            }
            try await firstRefreshPaused.wait()

            // 2. While `primary`'s refresh is paused, sign in `secondary` whose
            //    refresh throws after bumping `accountMembershipRevision`.
            await appState.activateAccount(secondary.label)

            // 3. Release `primary`'s superseded refresh: `primary` must still be
            //    marked signed-in, selected, and eligible for device security alerts.
            releaseFirstRefresh.signal()
            await firstSignIn.value

            #expect(appState.accounts.first(where: { $0.accountIdHex == primary.accountIdHex })?.signedOut == false)
            #expect(appState.accounts.first(where: { $0.accountIdHex == secondary.accountIdHex })?.signedOut == false)
            #expect(appState.activeAccountRef == primary.label)

            let primaryAlert = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise,
                previewMode: .senderAndMessage
            )
            #expect(await notifications.presentationOptions(for: primaryAlert.userInfo) == [.banner, .list, .sound])
            let primaryRoute = LocalDevicesNotificationRoute(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label,
                kind: .compromise
            )
            appState.presentDevices(route: primaryRoute)
            let pending = try #require(appState.navigation.pendingDevicesRoute)
            #expect(pending.accountIdHex == primary.accountIdHex)
            #expect(appState.canConsumePendingDevicesRoute(pending))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func overlappingLeaveUnlinkedAccountWithFailedSecondRefreshKeepsNeitherProfileSelectable() async throws {
        enum RefreshFailure: Error { case transient }

        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Overlapping leaveUnlinkedAccount test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            #expect(primary.accountIdHex != secondary.accountIdHex)

            let firstRefreshPaused = TestLatch()
            let releaseFirstRefresh = TestLatch()
            defer { releaseFirstRefresh.signal() }
            let pauseNextPrimarySnapshot = Mutex(false)
            let failNextListAccounts = Mutex(false)
            let observeRefreshCount = Mutex(0)

            let appState = AppState.test(
                client: client,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { refreshClient in
                        if failNextListAccounts.withLock({ armed -> Bool in
                            guard armed else { return false }
                            armed = false
                            return true
                        }) {
                            throw RefreshFailure.transient
                        }
                        return try await refreshClient.listAccounts()
                    },
                    onboardingSnapshot: { _, accountIdHex in
                        if accountIdHex == primary.accountIdHex,
                           pauseNextPrimarySnapshot.withLock({ armed -> Bool in
                               guard armed else { return false }
                               armed = false
                               return true
                           }) {
                            firstRefreshPaused.signal()
                            await releaseFirstRefresh.hold()
                        }
                        if accountIdHex == secondary.accountIdHex {
                            observeRefreshCount.withLock { $0 += 1 }
                        }
                        return nil
                    }
                )
            )
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            // Two live `deviceUnlinked` events queue both unlink notices in sequence.
            appState.deviceLinks.observe(
                .deviceUnlinked(accountIdHex: primary.accountIdHex, accountLabel: primary.label),
                using: appState
            )
            appState.deviceLinks.observe(
                .deviceUnlinked(accountIdHex: secondary.accountIdHex, accountLabel: secondary.label),
                using: appState
            )
            #expect(appState.deviceLinks.unlinkedNotice?.accountIdHex == primary.accountIdHex)
            // Let the two background refreshes fired by `observe(.deviceUnlinked)` finish
            // before arming the pause for `firstLeave`'s refresh.
            try await eventually { observeRefreshCount.withLock { $0 } >= 2 }
            await Task.yield()

            // 1. Tap Later on the first unlink notice: dismisses primary's notice so secondary's
            //    queued notice appears, while primary's `leaveUnlinkedAccount` pauses in refresh.
            appState.deviceLinks.unlinkedNoticeDismissed()
            try await eventually {
                appState.deviceLinks.unlinkedNotice?.accountIdHex == secondary.accountIdHex
            }
            pauseNextPrimarySnapshot.withLock { $0 = true }
            let firstLeave = Task { @MainActor in
                await appState.leaveUnlinkedAccount(accountIdHex: primary.accountIdHex)
            }
            try await firstRefreshPaused.wait()

            // 2. Tap Later on the second queued unlink notice while the first refresh is suspended;
            //    the second refresh bumps `accountMembershipRevision` and fails.
            appState.deviceLinks.unlinkedNoticeDismissed()
            #expect(appState.deviceLinks.unlinkedNotice == nil)
            failNextListAccounts.withLock { $0 = true }
            await appState.leaveUnlinkedAccount(accountIdHex: secondary.accountIdHex)

            // 3. Release the first refresh: it returns early through the revision guard, yet
            //    neither unlinked profile remains selectable in `accounts` or eligible for alerts.
            releaseFirstRefresh.signal()
            await firstLeave.value

            let primaryRow = try #require(appState.accounts.first { $0.accountIdHex == primary.accountIdHex })
            let secondaryRow = try #require(appState.accounts.first { $0.accountIdHex == secondary.accountIdHex })
            #expect(primaryRow.signedOut)
            #expect(primaryRow.unlinked)
            #expect(!primaryRow.running)
            #expect(secondaryRow.signedOut)
            #expect(secondaryRow.unlinked)
            #expect(!secondaryRow.running)
            #expect(appState.activeAccountRef == nil)
            #expect(appState.phase == .onboarding)
            #expect(!appState.isAccountEligibleForDeviceSecurity(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label
            ))
            #expect(!appState.isAccountEligibleForDeviceSecurity(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label
            ))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func failedSignOutResyncsSecurityNotificationsRejectedDuringAccountExit() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Failed sign-out notification resync test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()

            // A profile present in host state whose MDK sign-out throws while the
            // runtime stays live, exercising the real failed-sign-out recovery path.
            let profile = AccountSummaryFfi(
                label: "failed-signout-profile",
                accountIdHex: hex("e0"),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )

            let scheduled = Mutex<[String]>([])
            let notifications = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                notificationRequestScheduler: { request in
                    scheduled.withLock { $0.append(request.identifier) }
                }
            )
            let signInsBox = Mutex<[UnrecognizedSignInFfi]>([])
            let warningBox = Mutex<[CompromiseWarningItemFfi]>([])
            var linkCalls = DeviceLinkCalls()
            linkCalls.linkedDevices = { _, _ in [] }
            linkCalls.chatsClosed = { _, _ in [] }
            linkCalls.leftoverChats = { _, _ in 0 }
            linkCalls.startedFresh = { _, _ in false }
            linkCalls.signIns = { _, _ in signInsBox.withLock { $0 } }
            linkCalls.compromiseWarning = { _, _ in warningBox.withLock { $0 } }
            linkCalls.keyPackageOverdue = { _, _ in false }
            linkCalls.historyImports = { _, _ in [] }

            let appState = AppState.test(
                client: client,
                notifications: notifications,
                deviceLinkCalls: linkCalls
            )
            notifications.configure(appState: appState)
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [profile]
            appState.activeAccountRef = profile.label

            let signIn = UnrecognizedSignInFfi(
                slotIdHex: hex("e1"),
                client: "Unknown Client",
                appearedAt: 3_000,
                lastSeenAt: 3_000,
                beforeThisDevice: false,
                signedIn: true,
                state: .prompt,
                linkedBySlotIdHex: nil,
                previouslyLinkedHere: false,
                otherPqKey: false
            )
            let warning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn,
                slotIdHex: hex("e3"),
                keyPackageRefHex: nil,
                occurredAt: 3_100
            )
            await appState.deviceLinks.refresh(using: appState)
            #expect(scheduled.withLock { $0 }.isEmpty)

            // Pause real sign-out mid-exit while `isAccountExiting` is active.
            let exitCheckpoint = AsyncTestCheckpoint()
            appState.afterAccountExitClientCapturedForTesting = {
                await exitCheckpoint.pause()
            }
            let signOutTask = Task { @MainActor in
                await appState.signOut()
            }
            await exitCheckpoint.waitUntilPaused()

            // Emit sign-in and compromise updates while `profile` is exiting:
            // in-memory state updates, notifications are suppressed, and ledger stays empty.
            signInsBox.withLock { $0 = [signIn] }
            warningBox.withLock { $0 = [warning] }
            await appState.deviceLinks.refresh(using: appState)
            #expect(appState.deviceLinks.signIns.count == 1)
            #expect(appState.deviceLinks.compromiseWarning.count == 1)
            #expect(scheduled.withLock { $0 }.isEmpty)

            // Release sign-out: MDK throws, `restoreNativePushAfterFailedSignOut` clears the
            // exit flag and resyncs security notifications without waiting for another event.
            await exitCheckpoint.release()
            let signedOut = await signOutTask.value
            appState.afterAccountExitClientCapturedForTesting = nil
            #expect(!signedOut)
            #expect(!appState.isAccountExiting(accountIdHex: profile.accountIdHex, accountRef: profile.label))

            let expectedIDs: Set<String> = [
                LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                    accountIdHex: profile.accountIdHex,
                    kind: .signIn
                ),
                LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                    accountIdHex: profile.accountIdHex,
                    kind: .compromise
                ),
            ]
            try await eventually {
                Set(scheduled.withLock { $0 }) == expectedIDs
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func destructiveWipeSupersededByFailingUnlinkRefreshRemovesWipedAccount() async throws {
        enum RefreshFailure: Error { case transient }
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Wipe superseded by unlink refresh hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()

            let relays = ["wss://relay.invalid.test"]
            let primary = try await client.marmot.createIdentityWithProfile(
                defaultRelays: relays,
                bootstrapRelays: relays
            ).account
            let secondarySnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: relays)
            )
            let secondary = try #require(
                try await client.listAccounts().first { $0.accountIdHex == secondarySnapshot.accountIdHex }
            )
            #expect(primary.accountIdHex != secondary.accountIdHex)

            let firstRefreshEntered = TestLatch()
            let releaseFirstRefresh = TestLatch()
            defer { releaseFirstRefresh.signal() }
            let refreshAttempt = Mutex(0)
            let badges = Mutex<[Int]>([])
            let notifications = AppNotifications.test(
                applicationBadgeCountSetter: { count in badges.withLock { $0.append(count) } }
            )
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: AccountRefreshReads(
                    listAccounts: { liveClient in
                        let attempt = refreshAttempt.withLock { n -> Int in
                            n += 1
                            return n
                        }
                        if attempt == 1 {
                            firstRefreshEntered.signal()
                            await releaseFirstRefresh.hold()
                            return try await liveClient.listAccounts()
                        }
                        throw RefreshFailure.transient
                    },
                    onboardingSnapshot: { liveClient, accountID in
                        try await liveClient.onboardingSnapshot(accountID: accountID)
                    }
                )
            )
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label
            appState.applyAccountAttention(
                AccountAttentionSnapshotFfi(
                    subscriptionGeneration: "seed",
                    sequence: 1,
                    accounts: [
                        AccountAttentionEntryFfi(
                            accountIdHex: primary.accountIdHex,
                            state: .ready(total: AccountAttentionTotalFfi(
                                unreadCount: 3, unreadMentionCount: 0,
                                unreadConversations: 1, attentionOnlyConversations: 0
                            ))
                        ),
                        AccountAttentionEntryFfi(
                            accountIdHex: secondary.accountIdHex,
                            state: .ready(total: AccountAttentionTotalFfi(
                                unreadCount: 4, unreadMentionCount: 0,
                                unreadConversations: 1, attentionOnlyConversations: 0
                            ))
                        ),
                    ]
                )
            )
            await notifications.drainApplicationBadgeUpdates()
            #expect(badges.withLock { $0.last } == 7)

            // 1. Start destructive wipe of primary; pause inside its post-wipe `refreshAccounts()`.
            let wipeTask = Task { @MainActor in
                await appState.signOutAndWipeActiveAccount()
            }
            try await firstRefreshEntered.wait()

            // Even while post-wipe refresh is paused, the wiped row is removed locally and dropped from the badge.
            #expect(!appState.accounts.contains { $0.accountIdHex == primary.accountIdHex })
            await notifications.drainApplicationBadgeUpdates()
            #expect(badges.withLock { $0.last } == 4)

            // 2. While the wipe's refresh is paused, an overlapping `leaveUnlinkedAccount`
            //    advances the membership revision and its own refresh throws.
            await appState.leaveUnlinkedAccount(accountIdHex: secondary.accountIdHex)
            await notifications.drainApplicationBadgeUpdates()
            #expect(badges.withLock { $0.last } == 0)

            // 3. Release the wipe's superseded refresh: it exits via the revision guard, yet
            //    primary remains absent, secondary remains signedOut+unlinked, and badge stays 0.
            releaseFirstRefresh.signal()
            let wiped = await wipeTask.value
            #expect(wiped)
            await notifications.drainApplicationBadgeUpdates()
            #expect(badges.withLock { $0.last } == 0)
            #expect(!appState.accounts.contains { $0.accountIdHex == primary.accountIdHex })
            let secondaryRow = try #require(appState.accounts.first { $0.accountIdHex == secondary.accountIdHex })
            #expect(secondaryRow.signedOut)
            #expect(secondaryRow.unlinked)
            #expect(!appState.isAccountEligibleForDeviceSecurity(
                accountIdHex: primary.accountIdHex,
                accountRef: primary.label
            ))
            #expect(!appState.isAccountEligibleForDeviceSecurity(
                accountIdHex: secondary.accountIdHex,
                accountRef: secondary.label
            ))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func resyncAfterFailedExitReadsLiveCompromiseWarningAndStopsIfScopeChanges() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Resync live compromise test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()

            let profileA = AccountSummaryFfi(
                label: "profile-a",
                accountIdHex: hex("a1"),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )
            let profileB = AccountSummaryFfi(
                label: "profile-b",
                accountIdHex: hex("b2"),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )
            let signIn = UnrecognizedSignInFfi(
                slotIdHex: hex("f1"),
                client: "Unknown Client",
                appearedAt: 4_000,
                lastSeenAt: 4_000,
                beforeThisDevice: false,
                signedIn: true,
                state: .prompt,
                linkedBySlotIdHex: nil,
                previouslyLinkedHere: false,
                otherPqKey: false
            )
            let warning = CompromiseWarningItemFfi(
                reason: .rejectedSignIn,
                slotIdHex: hex("f2"),
                keyPackageRefHex: nil,
                occurredAt: 4_100
            )
            let compromiseID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: profileA.accountIdHex,
                kind: .compromise
            )
            let signInID = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: profileA.accountIdHex,
                kind: .signIn
            )

            // Case 1: Compromise warning arrives while `syncSignInNotifications` awaits -> must post, not withdraw.
            let signInEntered = TestLatch()
            let releaseSignIn = TestLatch()
            defer { releaseSignIn.signal() }
            let holdNextSignIn = Mutex(false)
            let scheduled1 = Mutex<[String]>([])
            let removed1 = Mutex<[String]>([])
            let notifications1 = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                deliveredNotificationIdentifiersRemover: { ids in removed1.withLock { $0.append(contentsOf: ids) } },
                notificationRequestScheduler: { request in
                    if request.identifier == signInID,
                       holdNextSignIn.withLock({ armed -> Bool in
                           guard armed else { return false }
                           armed = false
                           return true
                       }) {
                        signInEntered.signal()
                        await releaseSignIn.hold()
                    }
                    scheduled1.withLock { $0.append(request.identifier) }
                }
            )
            let warningBox1 = Mutex<[CompromiseWarningItemFfi]>([])
            var calls1 = DeviceLinkCalls()
            calls1.linkedDevices = { _, _ in [] }
            calls1.chatsClosed = { _, _ in [] }
            calls1.leftoverChats = { _, _ in 0 }
            calls1.startedFresh = { _, _ in false }
            calls1.signIns = { _, _ in [signIn] }
            calls1.compromiseWarning = { _, _ in warningBox1.withLock { $0 } }
            calls1.keyPackageOverdue = { _, _ in false }
            calls1.historyImports = { _, _ in [] }

            let defaults1 = IsolatedAccountDefaults.make()
            let state1 = AppState.test(
                client: client,
                notifications: notifications1,
                preferenceDefaults: defaults1,
                deviceLinkCalls: calls1
            )
            notifications1.configure(appState: state1)
            state1.setAppSceneActive(true)
            state1.setPhase(.ready)
            state1.accountStore.accounts = [profileA]
            state1.activeAccountRef = profileA.label

            await state1.deviceLinks.refresh(using: state1)
            // Clear initial signIn schedule so resync has work to await.
            defaults1.removeObject(forKey: DeviceSecurityAlertLedger.storageKey)
            scheduled1.withLock { $0.removeAll() }
            removed1.withLock { $0.removeAll() }

            holdNextSignIn.withLock { $0 = true }
            let resyncTask1 = state1.deviceLinks.resyncSecurityNotificationsAfterFailedExit(accountRef: profileA.label, using: state1)
            try await signInEntered.wait()

            // A newer compromise warning arrives while `syncSignInNotifications` is in flight.
            warningBox1.withLock { $0 = [warning] }
            let refreshTask = Task { @MainActor in
                await state1.deviceLinks.refresh(using: state1)
            }
            try await eventually { scheduled1.withLock { $0.contains(compromiseID) } }

            releaseSignIn.signal()
            await refreshTask.value
            await resyncTask1?.value
            try await eventually { scheduled1.withLock { $0.contains(signInID) } }
            await notifications1.drainNotificationCenterMutations()
            #expect(!removed1.withLock { $0.contains(compromiseID) })
            let ledgerAfterConcurrentWarning = DeviceSecurityAlertLedger.record(
                for: profileA.accountIdHex,
                defaults: defaults1
            )
            #expect(ledgerAfterConcurrentWarning.announcedWarningKeys.contains(CompromiseWarningPresentation.itemKey(warning)))

            // Case 2: Active profile switches while `syncSignInNotifications` awaits -> must NOT post or withdraw compromise for A,
            // and must preserve A's ledger record intact.
            let signInEntered2 = TestLatch()
            let releaseSignIn2 = TestLatch()
            defer { releaseSignIn2.signal() }
            let holdNextSignIn2 = Mutex(false)
            let scheduled2 = Mutex<[String]>([])
            let removed2 = Mutex<[String]>([])
            let notifications2 = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                pendingNotificationRequestsRemover: { ids in removed2.withLock { $0.append(contentsOf: ids) } },
                deliveredNotificationIdentifiersRemover: { ids in removed2.withLock { $0.append(contentsOf: ids) } },
                notificationRequestScheduler: { request in
                    if request.identifier == signInID,
                       holdNextSignIn2.withLock({ armed -> Bool in
                           guard armed else { return false }
                           armed = false
                           return true
                       }) {
                        signInEntered2.signal()
                        await releaseSignIn2.hold()
                    }
                    scheduled2.withLock { $0.append(request.identifier) }
                }
            )
            var calls2 = calls1
            calls2.compromiseWarning = { _, _ in [warning] }
            let defaults2 = IsolatedAccountDefaults.make()
            let state2 = AppState.test(
                client: client,
                notifications: notifications2,
                preferenceDefaults: defaults2,
                deviceLinkCalls: calls2
            )
            notifications2.configure(appState: state2)
            state2.setAppSceneActive(true)
            state2.setPhase(.ready)
            state2.accountStore.accounts = [profileA, profileB]
            state2.activeAccountRef = profileA.label

            await state2.deviceLinks.refresh(using: state2)
            var seededRecord = DeviceSecurityAlertLedger.record(for: profileA.accountIdHex, defaults: defaults2)
            seededRecord.announcedSignInSlots = []
            seededRecord.shownReviewCount = 0
            DeviceSecurityAlertLedger.save(seededRecord, for: profileA.accountIdHex, defaults: defaults2)
            let expectedWarningKey = CompromiseWarningPresentation.itemKey(warning)
            #expect(seededRecord.announcedWarningKeys.contains(expectedWarningKey))
            scheduled2.withLock { $0.removeAll() }
            removed2.withLock { $0.removeAll() }

            holdNextSignIn2.withLock { $0 = true }
            let resyncTask2 = state2.deviceLinks.resyncSecurityNotificationsAfterFailedExit(
                accountRef: profileA.label,
                using: state2
            )
            try await signInEntered2.wait()

            // Switch to profile B and model the real scope reset (clearing cached `compromiseWarning`
            // while leaving profile A's ledger intact) while profile A's sign-in resync is still awaiting.
            // Without the post-await scope guard in `resyncSecurityNotificationsAfterFailedExit`, the empty
            // cached warning would withdraw A's compromise alert and erase its ledger key.
            state2.activeAccountRef = profileB.label
            state2.deviceLinks.clear(invalidatingAllNotifications: false)
            releaseSignIn2.signal()
            await resyncTask2?.value
            await notifications2.drainNotificationCenterMutations()
            #expect(!scheduled2.withLock { $0.contains(compromiseID) })
            #expect(!removed2.withLock { $0.contains(compromiseID) })
            let ledgerAfterSwitch = DeviceSecurityAlertLedger.record(for: profileA.accountIdHex, defaults: defaults2)
            #expect(ledgerAfterSwitch.announcedWarningKeys.contains(expectedWarningKey))

            // Case 3: A newer refresh clears `signIns` before the resync `MainActor` task begins executing ->
            // resync reads live `self.signIns` instead of stale pre-task capture and does NOT post the resolved sign-in.
            let refreshEntered3 = TestLatch()
            let releaseRefresh3 = TestLatch()
            defer { releaseRefresh3.signal() }
            let holdNextRefresh3 = Mutex(false)
            let scheduled3 = Mutex<[String]>([])
            let notifications3 = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                notificationRequestScheduler: { request in
                    scheduled3.withLock { $0.append(request.identifier) }
                }
            )
            let returnSignIns3 = Mutex(true)
            var calls3 = calls1
            calls3.signIns = { _, _ in
                if holdNextRefresh3.withLock({ armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }) {
                    refreshEntered3.signal()
                    await releaseRefresh3.hold()
                }
                return returnSignIns3.withLock { $0 } ? [signIn] : []
            }
            calls3.compromiseWarning = { _, _ in [] }
            let defaults3 = IsolatedAccountDefaults.make()
            let state3 = AppState.test(
                client: client,
                notifications: notifications3,
                preferenceDefaults: defaults3,
                deviceLinkCalls: calls3
            )
            notifications3.configure(appState: state3)
            state3.setAppSceneActive(true)
            state3.setPhase(.ready)
            state3.accountStore.accounts = [profileA, profileB]
            state3.activeAccountRef = profileA.label
            await state3.deviceLinks.refresh(using: state3)
            defaults3.removeObject(forKey: DeviceSecurityAlertLedger.storageKey)
            scheduled3.withLock { $0.removeAll() }

            // Start a refresh that will clear `signIns` to `[]`, pause it in flight,
            // then unblock it right before enqueuing `resyncSecurityNotificationsAfterFailedExit`
            // while `state3.deviceLinks.signIns` still holds `[signIn]` synchronously.
            returnSignIns3.withLock { $0 = false }
            holdNextRefresh3.withLock { $0 = true }
            let refreshTask3 = Task { @MainActor in
                await state3.deviceLinks.refresh(using: state3)
            }
            try await refreshEntered3.wait()
            #expect(state3.deviceLinks.signIns == [signIn])
            releaseRefresh3.signal()
            let resyncTask3 = state3.deviceLinks.resyncSecurityNotificationsAfterFailedExit(
                accountRef: profileA.label,
                using: state3
            )
            await refreshTask3.value
            await resyncTask3?.value
            await notifications3.drainNotificationCenterMutations()
            #expect(!scheduled3.withLock { $0.contains(signInID) })

            // Case 4: Active profile switched to B while profile A's failed sign-out was in flight ->
            // `resyncSecurityNotificationsAfterFailedExit` recovers A's suppressed alerts via the other-profile path.
            let scheduled4 = Mutex<[String]>([])
            let notifications4 = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                localNotificationsEnabledProvider: { _ in true },
                notificationRequestScheduler: { request in
                    scheduled4.withLock { $0.append(request.identifier) }
                }
            )
            var calls4 = calls1
            calls4.signIns = { _, ref in ref == profileA.label ? [signIn] : [] }
            calls4.compromiseWarning = { _, ref in ref == profileA.label ? [warning] : [] }
            let defaults4 = IsolatedAccountDefaults.make()
            let state4 = AppState.test(
                client: client,
                notifications: notifications4,
                preferenceDefaults: defaults4,
                deviceLinkCalls: calls4
            )
            notifications4.configure(appState: state4)
            state4.setAppSceneActive(true)
            state4.setPhase(.ready)
            state4.accountStore.accounts = [profileA, profileB]
            state4.activeAccountRef = profileB.label
            await state4.deviceLinks.refresh(using: state4)
            defaults4.removeObject(forKey: DeviceSecurityAlertLedger.storageKey)
            scheduled4.withLock { $0.removeAll() }

            let resyncTask4 = state4.deviceLinks.resyncSecurityNotificationsAfterFailedExit(
                accountRef: profileA.label,
                using: state4
            )
            await resyncTask4?.value
            await notifications4.drainNotificationCenterMutations()
            #expect(scheduled4.withLock { $0.contains(signInID) })
            #expect(scheduled4.withLock { $0.contains(compromiseID) })
        }
    }
}
