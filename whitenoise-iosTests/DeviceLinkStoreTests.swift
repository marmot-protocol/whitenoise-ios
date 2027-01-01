import Foundation
import MarmotKit
import Testing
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
}
