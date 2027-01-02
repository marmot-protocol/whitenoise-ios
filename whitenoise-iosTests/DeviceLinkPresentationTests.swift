import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct DeviceLinkPresentationTests {
    // MARK: Refusals

    @Test func readsTheReasonFromMDKsRefusal() {
        let refusal = DeviceGroupRefusal(error: MarmotKitError.Refused(code: "device_group_busy"))
        #expect(refusal?.reason == "device_group_busy")
        #expect(refusal?.isUnsupported == false)
        #expect(DeviceGroupRefusal(error: MarmotKitError.Refused(code: "pairing_unsupported"))?.isUnsupported == true)
    }

    @Test func otherErrorsAreNotDeviceGroupRefusals() {
        #expect(DeviceGroupRefusal(error: MarmotKitError.Runtime(details: "relay timeout")) == nil)
        #expect(DeviceGroupRefusal(error: CancellationError()) == nil)
    }

    @Test func refusalsAreWordedForPeopleNotAsTheirReasonCode() {
        let reasons = [
            "device_group_busy", "too_many_devices", "this_device",
            "not_trusted_device_group", "device_group_forbidden", "sender_not_tagged",
            "no_pending_sibling_recovery_grant", "sibling_recovery_offer_expired", "sibling_recovery_baseline_ineligible",
            "something_new"
        ]
        for reason in reasons {
            let message = DeviceGroupRefusal(reason: reason).message
            #expect(!message.isEmpty)
            #expect(!message.contains(reason))
        }
        let error = MarmotKitError.Refused(code: "unknown_device")
        #expect(UserFacingError.message(for: error) == DeviceGroupRefusal(reason: "unknown_device").message)
    }

    // MARK: New device

    @Test func cancelIsOfferedOnlyWhileALinkRuns() {
        let running: [NewDeviceLinkStateFfi] = [.waitingForAnswer, .comparing(code: linkCode()),
                                                .waitingForOtherDevice, .joining]
        #expect(running.allSatisfy { NewDeviceLinkStep($0).isInProgress })
        let stopped: [NewDeviceLinkStateFfi?] = [nil, .linked, .ended(reason: .timedOut)]
        #expect(stopped.allSatisfy { !NewDeviceLinkStep($0).isInProgress })
    }

    @Test func reopeningAfterAFinishedLinkStartsOver() {
        #expect(NewDeviceLinkStep.opening(.linked) == .intro)
        #expect(NewDeviceLinkStep.opening(.ended(reason: .codesDiffer)) == .intro)
        #expect(NewDeviceLinkStep.opening(.joining) == .joining)
        #expect(NewDeviceLinkStep.opening(nil) == .intro)
    }

    // MARK: Requests on a device already signed in

    @Test func pendingRequestsIncludeBlockedStatesNewestFirst() {
        let prompts = [
            linkPrompt("limited", .rateLimited(retryAt: 1)),
            linkPrompt("old", .comparing(code: linkCode())),
            linkPrompt("new", .preparing),
            linkPrompt("done", .ended(reason: .cancelled)),
        ]
        // Waiting requests remain discoverable through pending() for the banner and Devices screen.
        #expect(DeviceLinkPromptPolicy.pending(prompts).map(\.promptId) == ["new", "old", "limited"])
    }

    @Test func aRequestThatCantBeLinkedYetOffersOnlyNotNow() {
        let waiting: [DeviceLinkPromptStateFfi] = [
            .rateLimited(retryAt: 1), .cannotLink(missing: ["x"]), .updateNewDevice, .updateThisDevice,
            .tooManyDevices, .competingRequests,
        ]
        for state in waiting {
            #expect(DeviceLinkPromptPresentation.needsAttention(state))
            #expect(DeviceLinkPromptPresentation.canDecline(state))
            #expect(!DeviceLinkPromptPresentation.summary(state).isEmpty)
        }
        // Once linking runs or ends there is nothing left to decline.
        for state: DeviceLinkPromptStateFfi in [.linking, .linked, .ended(reason: .cancelled)] {
            #expect(!DeviceLinkPromptPresentation.canDecline(state))
        }
    }

    @Test func pqDeviceLinkEndReasonsAndSignInWarningsMapToActionableCopy() {
        #expect(DeviceLinkEndPresentation.message(for: .cannotLink).localizedCaseInsensitiveContains("reset"))
        #expect(DeviceLinkEndPresentation.message(for: .updateOtherDevice).localizedCaseInsensitiveContains("update"))
        #expect(DeviceLinkEndPresentation.message(for: .answeredElsewhere).localizedCaseInsensitiveContains("another"))

        let pqSignIn = unrecognizedSignIn(slot: hex("aa"), otherPqKey: true)
        let normalSignIn = unrecognizedSignIn(slot: hex("bb"), otherPqKey: false)
        #expect(UnrecognizedSignInPresentation.otherPqKeyMessage(pqSignIn) != nil)
        #expect(UnrecognizedSignInPresentation.otherPqKeyMessage(normalSignIn) == nil)

        let busyError = MarmotKitError.Refused(code: "device_group_busy")
        if case .busy(let message) = DeviceGroupResetResult.fromError(busyError) {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected .busy for device_group_busy refusal")
        }

        let refusedError = MarmotKitError.Refused(code: "no_device_group")
        if case .refused(let refusal) = DeviceGroupResetResult.fromError(refusedError) {
            #expect(refusal.reason == "no_device_group")
            #expect(!refusal.message.isEmpty)
        } else {
            Issue.record("Expected .refused for no_device_group refusal")
        }

        let unclearError = MarmotKitError.Runtime(details: "unexpected transport drop")
        if case .unclear(let message) = DeviceGroupResetResult.fromError(unclearError) {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected .unclear for unexpected error")
        }
    }

    @Test func repeatedLinkRequestsRequireAtLeastOneRecentRefusalPlusAnotherDistinctRequest() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var tracker = DeviceLinkRepeatedRequestTracker()

        // Waiting requests alone never escalate without a refusal.
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-1"], at: base))
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-1", "req-2"], at: base))

        // Only explicit refusal end reasons count as refusals.
        #expect(DeviceLinkRepeatedRequestTracker.isRefusal(.codesDiffer))
        #expect(DeviceLinkRepeatedRequestTracker.isRefusal(.rejected))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.timedOut))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.cancelled))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.cancelledElsewhere))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.answeredElsewhere))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.verificationFailed))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.cannotLink))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.updateOtherDevice))
        #expect(!DeviceLinkRepeatedRequestTracker.isRefusal(.linkFailed))

        // Refusing req-1 alone (or re-observing req-1 in a stale snapshot) does not trigger the warning.
        tracker.recordRefused(promptID: "req-1", at: base)
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: [], at: base))
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-1"], at: base.addingTimeInterval(60)))
        tracker.recordRefused(promptID: "req-1", at: base.addingTimeInterval(60))
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-1"], at: base.addingTimeInterval(60)))

        // A second distinct waiting request within one hour triggers the repeated warning banner.
        #expect(tracker.hasRepeatedRequests(waitingPromptIDs: ["req-2"], at: base.addingTimeInterval(120)))

        let waitingBanner = DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: ["req-2"],
            presentedPromptID: nil,
            hasRepeatedLinkRequests: true,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false
        )
        #expect(waitingBanner == .repeatedLinkRequests)

        // When no actionable unpresented request remains, the escalated banner does not persist.
        let clearedBanner = DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: [],
            presentedPromptID: nil,
            hasRepeatedLinkRequests: true,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false
        )
        #expect(clearedBanner == nil)

        let presentedBanner = DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: ["req-2"],
            presentedPromptID: "req-2",
            hasRepeatedLinkRequests: true,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false
        )
        #expect(presentedBanner == nil)

        // Two distinct refusals within the hour satisfy the tracker threshold.
        tracker.recordRefused(promptID: "req-2", at: base.addingTimeInterval(120))
        #expect(tracker.hasRepeatedRequests(waitingPromptIDs: [], at: base.addingTimeInterval(120)))

        // Boundary: exactly at 3600s still counts; at 3601s old refusals expire and
        // re-observing a >1h-old refused prompt in a stale snapshot does not refresh its timestamp.
        let exactBoundary = base.addingTimeInterval(3_600)
        #expect(tracker.hasRepeatedRequests(waitingPromptIDs: ["req-3"], at: exactBoundary))
        let afterWindow = base.addingTimeInterval(3_721)
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-3"], at: afterWindow))
        tracker.recordRefused(promptIDs: ["req-1", "req-2"], at: afterWindow)
        #expect(!tracker.hasRepeatedRequests(waitingPromptIDs: ["req-3"], at: afterWindow))

        // Single-ID refusal B after refusal A expires must not erase A's original
        // timestamp, so a subsequent stale snapshot replaying A cannot resurrect it.
        var resurrectionCheck = DeviceLinkRepeatedRequestTracker()
        resurrectionCheck.recordRefused(promptIDs: ["expired-a"], at: base)
        resurrectionCheck.recordRefused(promptID: "later-b", at: base.addingTimeInterval(3_601))
        resurrectionCheck.recordRefused(promptIDs: ["expired-a"], at: base.addingTimeInterval(3_661))
        // At t = 7202, both expired-a (t=0) and later-b (t=3601) are older than 1 hour.
        #expect(!resurrectionCheck.hasRepeatedRequests(
            waitingPromptIDs: ["waiting-c"],
            at: base.addingTimeInterval(7_202)
        ))
        // Even while later-b is still within 1 hour (t=3700), replaying expired-a must not count as a second refusal.
        #expect(!resurrectionCheck.hasRepeatedRequests(
            waitingPromptIDs: [],
            at: base.addingTimeInterval(3_700)
        ))

        // Approving a request removes it and ignores stale re-observations of that prompt ID.
        var approved = DeviceLinkRepeatedRequestTracker()
        approved.recordRefused(promptID: "req-a", at: base)
        #expect(approved.hasRepeatedRequests(waitingPromptIDs: ["req-b"], at: base))
        approved.recordApproved(promptID: "req-a")
        #expect(!approved.hasRepeatedRequests(waitingPromptIDs: ["req-b"], at: base))
        approved.recordRefused(promptID: "req-a", at: base.addingTimeInterval(30))
        #expect(!approved.hasRepeatedRequests(waitingPromptIDs: ["req-b"], at: base.addingTimeInterval(30)))
        // Approved waiting prompt also cannot be counted as a second waiting request.
        approved.recordRefused(promptID: "req-c", at: base.addingTimeInterval(40))
        approved.recordApproved(promptID: "req-b")
        #expect(!approved.hasRepeatedRequests(waitingPromptIDs: ["req-b"], at: base.addingTimeInterval(45)))
    }

    @Test func pendingRequestsListNewestFirstAndSkipFinishedOnes() {
        let prompts = [
            linkPrompt("first", .comparing(code: linkCode())),
            linkPrompt("finished", .addedElsewhere(deviceLabel: "Mac", addedByLabel: "Phone")),
            linkPrompt("second", .linking),
        ]
        #expect(DeviceLinkPromptPolicy.pending(prompts).map(\.promptId) == ["second", "first"])
    }

    // MARK: Device names

    @Test func aDeviceNameMustBeNonBlankAndFitMDKsByteLimit() {
        #expect(DeviceLabelInput.validated("  Work iPhone ") == "Work iPhone")
        #expect(DeviceLabelInput.validated("   ") == nil)
        let fits = String(repeating: "a", count: DeviceLabelInput.maxBytes)
        #expect(DeviceLabelInput.validated(fits) == fits)
        // Few characters, but too many UTF-8 bytes.
        let emoji = String(repeating: "📱", count: DeviceLabelInput.maxBytes / 4 + 1)
        #expect(emoji.count < DeviceLabelInput.maxBytes)
        #expect(DeviceLabelInput.validated(emoji) == nil)
        #expect(DeviceLabelInput.isTooLong(emoji))
    }

    @Test func anUnnamedDeviceStillHasAName() {
        let this = linkedDevice(slot: hex("a"), isThisDevice: true)
        let other = linkedDevice(slot: hex("b"))
        #expect(!LinkedDevicePresentation.name(this).isEmpty)
        #expect(!LinkedDevicePresentation.name(other).isEmpty)
        #expect(LinkedDevicePresentation.name(this) != LinkedDevicePresentation.name(other))
        #expect(LinkedDevicePresentation.name(linkedDevice(slot: hex("c"), label: " iPad ")) == "iPad")
        // An unnamed sibling reads as what it runs, and its detail line doesn't repeat that.
        #expect(LinkedDevicePresentation.name(other) == LinkedDevicePresentation.clientLine(other))
        #expect(LinkedDevicePresentation.detailClientLine(other) == nil)
        #expect(LinkedDevicePresentation.detailClientLine(linkedDevice(slot: hex("c"), label: "iPad")) != nil)
        // Before it announces a platform or client, it still has a name.
        var bare = other
        bare.platform = ""
        bare.client = ""
        #expect(!LinkedDevicePresentation.name(bare).isEmpty)
    }

    /// Progress shows on the device MDK names, only while chats remain, and says
    /// which side of the link this device is on.
    @Test func chatProgressShowsOnlyWhileChatsRemain() {
        let newDevice = linkedDevice(slot: hex("b"))
        func progress(_ entries: [LinkChatProgressFfi]) -> String? {
            LinkedDevicePresentation.chatProgress(newDevice, progress: entries)
        }
        let approving = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: false, total: 10, remaining: 3, closed: 0)
        let joining = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: true, total: 10, remaining: 3, closed: 0)
        let joiningWithClosed = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: true, total: 10, remaining: 3, closed: 4)
        #expect(progress([approving]) != nil)
        #expect(progress([joining]) != nil)
        #expect(progress([approving]) != progress([joining]))
        #expect(progress([joiningWithClosed]) != progress([joining]))
        #expect(progress([joiningWithClosed])?.contains("4") == true)
        #expect(progress([]) == nil)
        #expect(progress([LinkChatProgressFfi(slotIdHex: hex("c"), onNewDevice: false, total: 10, remaining: 3)]) == nil)
        #expect(progress([LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: false, total: 10, remaining: 0)]) == nil)
        // A count MDK can't have meant shows nothing rather than a negative number.
        #expect(progress([LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: false, total: 2, remaining: 5)]) == nil)
    }

    // MARK: Device actions

    @Test func keepAndRemoveAreOfferedOnlyForAnUnkeptInactiveSibling() {
        #expect(LinkedDevicePresentation.offersInactiveChoice(linkedDevice(slot: hex("a"), status: .inactive)))
        #expect(!LinkedDevicePresentation.offersInactiveChoice(
            linkedDevice(slot: hex("a"), status: .inactive, keepWhileInactive: true)
        ))
        #expect(!LinkedDevicePresentation.offersInactiveChoice(linkedDevice(slot: hex("a"), status: .active)))
        #expect(!LinkedDevicePresentation.offersInactiveChoice(
            linkedDevice(slot: hex("a"), isThisDevice: true, status: .inactive)
        ))
    }

    @Test func removalPendingTakesPrecedenceOverInactiveChoicesAndStatus() {
        let pending = linkedDevice(slot: hex("a"), status: .inactive, removalPending: true)
        #expect(!LinkedDevicePresentation.offersInactiveChoice(pending))
        #expect(LinkedDevicePresentation.status(pending) == LinkedDevicePresentation.status(
            linkedDevice(slot: hex("b"), removalPending: true)
        ))
        #expect(LinkedDevicePresentation.status(pending) != LinkedDevicePresentation.status(
            linkedDevice(slot: hex("a"), status: .inactive)
        ))
    }

    @Test func thisDeviceAndOnesAlreadyLeavingCantBeRemoved() {
        #expect(LinkedDevicePresentation.canRemove(linkedDevice(slot: hex("a"))))
        #expect(!LinkedDevicePresentation.canRemove(linkedDevice(slot: hex("a"), isThisDevice: true)))
        #expect(!LinkedDevicePresentation.canRemove(linkedDevice(slot: hex("a"), removalPending: true)))
        #expect(!LinkedDevicePresentation.canRemove(linkedDevice(slot: hex("a"), status: .leaving)))
    }

    // MARK: Sign-ins

    @Test func onlySignInsAnsweredByAnotherDeviceCanBeDismissedAsResolved() {
        for state: UnrecognizedSignInStateFfi in [.linkedElsewhere, .rejectedElsewhere] {
            #expect(UnrecognizedSignInPresentation.answeredElsewhere(unrecognizedSignIn(slot: hex("a"), state: state)))
        }
        for state: UnrecognizedSignInStateFfi in [.prompt, .notNow] {
            #expect(!UnrecognizedSignInPresentation.answeredElsewhere(unrecognizedSignIn(slot: hex("a"), state: state)))
        }
    }

    @Test func startFreshAppliesOnlyToAnUnlinkedDeviceWithEarlierSignIns() {
        let earlier = [unrecognizedSignIn(slot: hex("a"), beforeThisDevice: true)]
        #expect(UnrecognizedSignInPresentation.offersStartFresh(
            signIns: earlier, hasDeviceGroup: false, startedFresh: false
        ))
        #expect(!UnrecognizedSignInPresentation.offersStartFresh(
            signIns: earlier, hasDeviceGroup: true, startedFresh: false
        ))
        #expect(!UnrecognizedSignInPresentation.offersStartFresh(
            signIns: earlier, hasDeviceGroup: false, startedFresh: true
        ))
        #expect(!UnrecognizedSignInPresentation.offersStartFresh(
            signIns: [unrecognizedSignIn(slot: hex("a"))], hasDeviceGroup: false, startedFresh: false
        ))
        #expect(!UnrecognizedSignInPresentation.offersStartFresh(
            signIns: [unrecognizedSignIn(slot: hex("a"), beforeThisDevice: true, state: .notNow)],
            hasDeviceGroup: false, startedFresh: false
        ))
    }

    // MARK: Chats banner

    @Test func theChatsBannerShowsTheMostUrgentDeviceItem() {
        func select(
            warnings: Int = 0, pending: [String] = [], presented: String? = nil,
            step: NewDeviceLinkStep = .intro, flowVisible: Bool = false,
            syncing: ChatSyncProgressBanner? = nil, postLinkNotice: Bool = false
        ) -> DeviceAttentionBanner? {
            DeviceAttentionBanner.select(
                compromiseWarningCount: warnings, pendingPromptIDs: pending, presentedPromptID: presented,
                newDeviceStep: step, newDeviceFlowVisible: flowVisible,
                chatSyncProgress: syncing, showsPostLinkChatsNotice: postLinkNotice
            )
        }
        let sync = ChatSyncProgressBanner(done: 1, total: 3, onNewDevice: true, closedChats: 0)
        #expect(select(warnings: 1, pending: ["p"], syncing: sync, postLinkNotice: true) == .compromiseWarning)
        #expect(select(pending: ["p"], syncing: sync, postLinkNotice: true) == .linkRequest(promptID: "p"))
        // The request already on screen needs no banner, so lower-priority sync info still shows.
        #expect(select(pending: ["p"], presented: "p") == nil)
        #expect(select(step: .joining, syncing: sync) == .linkingThisDevice)
        #expect(select(step: .joining, flowVisible: true) == nil)
        #expect(select(syncing: sync, postLinkNotice: true) == .syncingChats(sync))
        #expect(select(postLinkNotice: true) == .postLinkChatsNotice(closedChats: 0))
        #expect(select() == nil)
    }

    @Test func activeChatProgressPrefersThisDevicesJoiningProgressAndCarriesClosedCountOnBothSides() {
        let approving = LinkChatProgressFfi(slotIdHex: hex("a"), onNewDevice: false, total: 8, remaining: 5, closed: 12)
        let joining = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: true, total: 4, remaining: 3, closed: 9)
        let completed = LinkChatProgressFfi(slotIdHex: hex("c"), onNewDevice: true, total: 4, remaining: 0, closed: 6)
        let invalid = LinkChatProgressFfi(slotIdHex: hex("d"), onNewDevice: true, total: 2, remaining: 5, closed: 3)

        // New-device joining wins over approver progress and preserves MDK's closed count.
        #expect(
            LinkedDevicePresentation.activeChatProgress(in: [approving, joining])
                == ChatSyncProgressBanner(done: 1, total: 4, onNewDevice: true, closedChats: 9)
        )
        // Approver progress also carries its own closed count from MDK.
        #expect(
            LinkedDevicePresentation.activeChatProgress(in: [completed, invalid, approving])
                == ChatSyncProgressBanner(done: 3, total: 8, onNewDevice: false, closedChats: 12)
        )
        #expect(LinkedDevicePresentation.activeChatProgress(in: [completed, invalid]) == nil)
        #expect(LinkedDevicePresentation.newDeviceClosedChats(in: [approving, completed]) == 6)
        #expect(LinkedDevicePresentation.newDeviceClosedChats(in: [approving]) == 0)
        #expect(LinkedDevicePresentation.shouldShowLinkedEmptyChatsState(
            hasDeviceGroup: true, startedFresh: false, newDeviceStep: .linked
        ))
        // Approving devices (not linked as a new device) keep the ordinary empty state.
        #expect(!LinkedDevicePresentation.shouldShowLinkedEmptyChatsState(
            hasDeviceGroup: true, startedFresh: false, newDeviceStep: .intro
        ))
        #expect(!LinkedDevicePresentation.shouldShowLinkedEmptyChatsState(
            hasDeviceGroup: false, startedFresh: false, newDeviceStep: .linked
        ))
        #expect(!LinkedDevicePresentation.shouldShowLinkedEmptyChatsState(
            hasDeviceGroup: true, startedFresh: true, newDeviceStep: .linked
        ))
    }

    @Test func postLinkChatsNoticeDismissalIsScopedToProfileAndDeviceSlot() throws {
        let suiteName = "DeviceLinkPresentationTests.postLink.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!PostLinkChatsNoticeDismissal.isDismissed(accountIdHex: hex("a1"), slotIdHex: hex("b1"), defaults: defaults))
        PostLinkChatsNoticeDismissal.dismiss(accountIdHex: hex("a1"), slotIdHex: hex("b1"), defaults: defaults)
        #expect(PostLinkChatsNoticeDismissal.isDismissed(accountIdHex: hex("a1"), slotIdHex: hex("b1"), defaults: defaults))
        // A different profile or a new device slot after reset still sees the notice.
        #expect(!PostLinkChatsNoticeDismissal.isDismissed(accountIdHex: hex("a2"), slotIdHex: hex("b1"), defaults: defaults))
        #expect(!PostLinkChatsNoticeDismissal.isDismissed(accountIdHex: hex("a1"), slotIdHex: hex("b2"), defaults: defaults))
        // Empty identifiers never persist.
        PostLinkChatsNoticeDismissal.dismiss(accountIdHex: "", slotIdHex: hex("b1"), defaults: defaults)
        #expect(!PostLinkChatsNoticeDismissal.isDismissed(accountIdHex: "", slotIdHex: hex("b1"), defaults: defaults))
    }

    @Test func onlyADeviceThatJustFinishedSetupIsOfferedToLinkItself() {
        func offer(
            finished: Bool = true, dismissed: Bool = false,
            signIns: [UnrecognizedSignInFfi] = [unrecognizedSignIn(slot: hex("a"), beforeThisDevice: true)],
            hasDeviceGroup: Bool = false, newDevice: NewDeviceLinkStateFfi? = nil
        ) -> Bool {
            NewDeviceLinkOffer.shouldOffer(
                finishedSetupThisLaunch: finished, dismissed: dismissed, signIns: signIns,
                hasDeviceGroup: hasDeviceGroup, startedFresh: false, newDeviceState: newDevice
            )
        }
        #expect(offer())
        // An established device sees every other installation as earlier: never offered there.
        #expect(!offer(finished: false))
        #expect(!offer(dismissed: true))
        #expect(!offer(signIns: [unrecognizedSignIn(slot: hex("a"))]))
        #expect(!offer(hasDeviceGroup: true))
        #expect(!offer(newDevice: .waitingForAnswer))
        #expect(!offer(newDevice: .ended(reason: .timedOut)))
    }

    // MARK: Group activation

    @Test func onlyAnEligibleChatOffersTurningOnLinkedDevices() {
        let all: [AccountDevicesActivationFfi] = [
            .eligible, .notAdmin, .alreadyEnabled, .legacyGroup, .membersNeedUpdate,
            .devicesNeedReplacement, .deviceLimitExceeded,
        ]
        for activation in all {
            let explained = AccountDevicesActivationPresentation.blocker(activation) != nil
            #expect(explained == (activation != .eligible && activation != .alreadyEnabled))
            #expect(!AccountDevicesActivationPresentation.statusTitle(for: activation).isEmpty)
            #expect(!AccountDevicesActivationPresentation.statusDetail(for: activation, isDirectMessage: false).isEmpty)
            #expect(!AccountDevicesActivationPresentation.statusDetail(for: activation, isDirectMessage: true).isEmpty)
        }
        // Eligible and notAdmin both indicate automatic activation is pending.
        #expect(
            AccountDevicesActivationPresentation.statusTitle(for: .eligible)
                == AccountDevicesActivationPresentation.statusTitle(for: .notAdmin)
        )
        #expect(
            AccountDevicesActivationPresentation.statusDetail(for: .eligible, isDirectMessage: false)
                == AccountDevicesActivationPresentation.statusDetail(for: .notAdmin, isDirectMessage: false)
        )
    }

    @Test func blockingAccountsPlaceSelfFirstThenSortAlphabeticallyByDisplayName() {
        let selfId = hex("a1")
        let bobId = hex("b2")
        let aliceId = hex("c3")
        let names = [selfId: "Zoe", bobId: "Bob", aliceId: "alice"]
        let blockers = [
            AccountDevicesBlockerFfi(accountIdHex: bobId, block: .deviceLimitExceeded),
            AccountDevicesBlockerFfi(accountIdHex: selfId, block: .needsUpdate),
            AccountDevicesBlockerFfi(accountIdHex: aliceId, block: .needsReplacement),
        ]

        let ordered = AccountDevicesActivationPresentation.orderedBlockers(
            blockers,
            myAccountIdHex: selfId.uppercased(),
            resolveName: { names[$0] ?? "" }
        )

        #expect(ordered.map(\.accountIdHex) == [selfId, aliceId, bobId])
        #expect(ordered.map(\.isSelf) == [true, false, false])
    }

    @Test func closedLinkedDeviceChatsGroupIntoOrderedActionableBuckets() {
        let chats = [
            closedLinkedDeviceChat(groupIdHex: hex("1"), reason: .chatRelays, activation: .alreadyEnabled),
            closedLinkedDeviceChat(groupIdHex: hex("2"), reason: .accountDevicesOff, activation: .eligible),
            closedLinkedDeviceChat(groupIdHex: hex("3"), reason: .accountDevicesOff, activation: .notAdmin),
            closedLinkedDeviceChat(groupIdHex: hex("4"), reason: .accountDevicesOff, activation: .membersNeedUpdate),
            closedLinkedDeviceChat(groupIdHex: hex("5"), reason: .accountDevicesOff, activation: .eligible),
            closedLinkedDeviceChat(groupIdHex: hex("6"), reason: .deviceLimitReached, activation: .alreadyEnabled),
            closedLinkedDeviceChat(groupIdHex: hex("7"), reason: .accountDevicesOff, activation: .legacyGroup),
        ]
        let titles = [
            hex("1"): "Relays Chat",
            hex("2"): "Zeta Team",
            hex("3"): "Admin Needed",
            hex("4"): "   ",
            hex("5"): "Alpha Team",
            hex("6"): "Full Devices",
            hex("7"): "Old Group",
        ]

        let sections = ClosedLinkedDeviceChatPresentation.sections(
            from: chats,
            titlesByGroupId: titles,
            archivedGroupIds: [hex("5")]
        )

        #expect(ClosedLinkedDeviceChatPresentation.turningOnCount(in: chats) == 3)
        #expect(sections.map(\.bucket) == [
            .turningOnAutomatically,
            .waitingOnMembers,
            .deviceLimitReached,
            .cannotSync,
        ])
        // Turning-on bucket merges eligible and notAdmin alphabetically, preserves archive mark,
        // and offers the optional admin shortcut only for eligible chats.
        #expect(sections[0].rows.map(\.groupIdHex) == [hex("3"), hex("5"), hex("2")])
        #expect(sections[0].rows.map(\.isArchived) == [false, true, false])
        #expect(sections[0].rows.map(\.canTurnOnDirectly) == [false, true, true])
        #expect(sections.dropFirst().flatMap(\.rows).allSatisfy { !$0.canTurnOnDirectly })
        // Missing/blank title falls back safely instead of exposing raw hex.
        #expect(sections[1].rows.first?.title == L10n.string("Chat"))
        #expect(sections[3].rows.map(\.groupIdHex) == [hex("7"), hex("1")])
    }

    @MainActor
    @Test func closedLinkedDeviceChatMetadataUsesPresentedTitlesAndDirectNicknames() {
        let dmID = hex("d1")
        let dmPeer = hex("a1")
        let nicknamedDMID = hex("d2")
        let nicknamedPeer = hex("a2")
        let namedGroupID = hex("d3")
        let unnamedArchivedID = hex("d4")

        let rows: [PresentedChatRowFfi] = [
            // Durable row.title is the raw MLS group ID hex; presented peer title must win.
            PresentedChatRowFfi(
                row: chatListRow(groupIdHex: dmID, title: dmID, conversationKind: .direct),
                presentation: ConversationPresentationFfi(
                    title: .literal(text: "Alice"),
                    avatar: .placeholder(stableSeed: dmPeer, source: .peerFallback),
                    titleSource: .peerProfile, avatarSource: .peerFallback,
                    peerId: dmPeer, resolution: .lastKnown
                ),
                avatarAsset: nil
            ),
            // Local nickname overrides a direct chat's peer title.
            PresentedChatRowFfi(
                row: chatListRow(groupIdHex: nicknamedDMID, title: nicknamedDMID, conversationKind: .direct),
                presentation: ConversationPresentationFfi(
                    title: .literal(text: "Bob"),
                    avatar: .placeholder(stableSeed: nicknamedPeer, source: .peerFallback),
                    titleSource: .peerProfile, avatarSource: .peerFallback,
                    peerId: nicknamedPeer, resolution: .lastKnown
                ),
                avatarAsset: nil
            ),
            // A named group keeps its own title even when MDK reports a peerId.
            PresentedChatRowFfi(
                row: chatListRow(groupIdHex: namedGroupID, title: "Core Team", conversationKind: .group),
                presentation: ConversationPresentationFfi(
                    title: .literal(text: "Core Team"),
                    avatar: .placeholder(stableSeed: namedGroupID, source: .groupFallback),
                    titleSource: .group, avatarSource: .groupFallback,
                    peerId: nicknamedPeer, resolution: .lastKnown
                ),
                avatarAsset: nil
            ),
            // Unnamed archived group uses the localized fallback and preserves archived state.
            PresentedChatRowFfi(
                row: chatListRow(groupIdHex: unnamedArchivedID, archived: true, title: unnamedArchivedID, conversationKind: .group),
                presentation: ConversationPresentationFfi(
                    title: .unnamedGroup(memberCount: nil),
                    avatar: .placeholder(stableSeed: unnamedArchivedID, source: .groupFallback),
                    titleSource: .groupFallback, avatarSource: .groupFallback,
                    peerId: nil, resolution: .lastKnown
                ),
                avatarAsset: nil
            ),
        ]

        let nicknames = [nicknamedPeer: "Bestie"]
        let metadata = ClosedLinkedDeviceChatPresentation.chatMetadata(from: rows) { nicknames[$0] }

        #expect(metadata.titlesByGroupId[dmID] == "Alice")
        #expect(metadata.titlesByGroupId[nicknamedDMID] == "Bestie")
        #expect(metadata.titlesByGroupId[namedGroupID] == "Core Team")
        #expect(metadata.titlesByGroupId[unnamedArchivedID] == L10n.string("Unnamed group"))
        #expect(metadata.archivedGroupIds == [unnamedArchivedID])
    }
}

extension DeviceLinkPresentationTests {
    @Test func anotherProfilesWaitingRequestIsOfferedInAccountOrderUntilPutAway() {
        let accounts = [(accountIdHex: hex("a1"), accountRef: "first"), (accountIdHex: hex("a2"), accountRef: "second")]
        let prompts = [
            hex("a1"): [linkPrompt("finished", .linked)],
            hex("a2"): [linkPrompt("waiting", .comparing(code: linkCode()))],
        ]
        let offered = OtherProfileLinkRequest.first(accounts: accounts, prompts: prompts, dismissedPromptIDs: [])
        #expect(offered?.accountRef == "second")
        #expect(offered?.promptID == "waiting")
        #expect(OtherProfileLinkRequest.first(accounts: accounts, prompts: prompts, dismissedPromptIDs: ["waiting"]) == nil)
        #expect(OtherProfileLinkRequest.first(accounts: accounts, prompts: [:], dismissedPromptIDs: []) == nil)
    }
}

// MARK: Moving this device

extension DeviceLinkPresentationTests {
    @Test func onlyRecognizedOldDevicesAreOfferedWithTheirNames() throws {
        let move = DeviceGroupMoveViewFfi(
            moveId: "move",
            state: .made,
            oldSiblings: [
                DeviceGroupMoveSiblingFfi(slotIdHex: hex("b1"), label: "Work Mac", questionSuppressed: true),
                DeviceGroupMoveSiblingFfi(slotIdHex: hex("b2"), label: "Old Phone", questionSuppressed: false),
                DeviceGroupMoveSiblingFfi(slotIdHex: hex("b3"), label: "  ", questionSuppressed: true),
            ],
            overriddenRejectionSlots: []
        )
        let offered = DeviceGroupMovePresentation.siblings(move)
        try #require(offered.map(\.slotIdHex) == [hex("b1"), hex("b3")])
        #expect(DeviceGroupMovePresentation.siblingMessage(offered[0]).contains("Work Mac"))
        #expect(DeviceGroupMovePresentation.siblingMessage(offered[1])
            .contains(LinkedDevicePresentation.name(label: "")))
    }

    @Test func movingWarnsOnlyWhileALinkThisDeviceApprovedIsStillJoining() {
        let joining = [linkPrompt("p1", .linking)]
        #expect(DeviceGroupMovePresentation.warnsAboutPendingLink(hasDeviceGroup: true, prompts: joining))
        #expect(!DeviceGroupMovePresentation.warnsAboutPendingLink(hasDeviceGroup: false, prompts: joining))
        let settled = [linkPrompt("p2", .comparing(code: linkCode())), linkPrompt("p3", .linked)]
        #expect(!DeviceGroupMovePresentation.warnsAboutPendingLink(hasDeviceGroup: true, prompts: settled))
    }

    // MARK: Unlinked profiles

    @Test func anUnlinkedProfileIsRaisedAgainOncePerLaunchAndOneAtATime() {
        var unlinked = accountSummary("old", byte: "c1", signedOut: true)
        unlinked.unlinked = true
        var other = accountSummary("other", byte: "c2", signedOut: true)
        other.unlinked = true
        let signedOut = accountSummary("plain", byte: "c3", signedOut: true)
        let accounts = [signedOut, unlinked, other]

        #expect(UnlinkedProfileReminder.next(accounts: accounts, reminded: [], showing: nil) == hex("c1"))
        #expect(UnlinkedProfileReminder.next(accounts: accounts, reminded: [hex("c1")], showing: nil) == hex("c2"))
        #expect(UnlinkedProfileReminder.next(accounts: accounts, reminded: [], showing: hex("c2")) == nil)
        #expect(UnlinkedProfileReminder.next(accounts: accounts, reminded: [hex("c1"), hex("c2")], showing: nil) == nil)
        #expect(UnlinkedProfileReminder.next(accounts: [signedOut], reminded: [], showing: nil) == nil)
    }

    /// Two profiles unlinked before the user answers: neither notice is lost.
    @MainActor @Test func unlinkedNoticesWaitTheirTurn() async throws {
        let appState = AppState.test()
        let store = appState.deviceLinks
        for id in [hex("d1"), hex("d2"), hex("d1")] {
            store.observe(.deviceUnlinked(accountIdHex: id, accountLabel: "profile"), using: appState)
        }
        #expect(store.unlinkedNotice?.accountIdHex == hex("d1"))
        store.unlinkedNoticeDismissed()
        try await eventually { store.unlinkedNotice?.accountIdHex == hex("d2") }
        store.unlinkedNoticeDismissed()
        #expect(store.unlinkedNotice == nil)
    }

    @MainActor @Test(.marmotRuntimeConcurrencyLimit)
    func resetForErasureClearsAllCrossProfileUnlinkedAndOfferState() async throws {
        let primary = accountSummary("primary", byte: "e1")
        let secondary = accountSummary("secondary", byte: "e2")
        let waitingPrompt = linkPrompt("other-profile-prompt", .comparing(code: linkCode()))
        let otherRequest = OtherProfileLinkRequest(
            accountIdHex: secondary.accountIdHex,
            accountRef: secondary.label,
            promptID: waitingPrompt.promptId
        )

        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let store = DeviceLinkStore { _, accountRef in
                DeviceLinkSnapshotFfi(
                    newDevice: nil,
                    prompts: accountRef == secondary.label ? [waitingPrompt] : [],
                    moves: [],
                    deviceGroupStalled: false,
                    chatProgress: []
                )
            }
            await store.refresh(using: appState)
            #expect(store.otherProfilePrompts[secondary.accountIdHex]?.map(\.promptId) == [waitingPrompt.promptId])

            store.dismissOtherProfileRequest(otherRequest)
            store.noteSetupFinished(accountIdHex: primary.accountIdHex)
            store.dismissNewDeviceOffer()
            let unlinkedEventState = AppState.test()
            store.observe(.deviceUnlinked(accountIdHex: hex("f1"), accountLabel: "gone-1"), using: unlinkedEventState)
            store.observe(.deviceUnlinked(accountIdHex: hex("f2"), accountLabel: "gone-2"), using: unlinkedEventState)

            #expect(!store.otherProfilePrompts.isEmpty)
            #expect(store.otherProfileRequest(using: appState) == nil)
            #expect(store.unlinkedNotice?.accountIdHex == hex("f1"))

            // Ordinary clear() keeps cross-profile, unlinked, and offer state; resetForErasure() wipes all of it.
            store.clear()
            #expect(!store.otherProfilePrompts.isEmpty)
            #expect(store.unlinkedNotice != nil)

            store.resetForErasure()
            #expect(store.otherProfilePrompts.isEmpty)
            #expect(store.unlinkedNotice == nil)
            // Dismissing after erasure does not dequeue any prior unlinked notice.
            store.unlinkedNoticeDismissed()
            await Task.yield()
            #expect(store.unlinkedNotice == nil)

            // Re-refreshing exposes the other-profile request again because dismissed IDs were cleared.
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label
            await store.refresh(using: appState)
            #expect(store.otherProfileRequest(using: appState) == otherRequest)

            // An unlinked profile reminder can fire again because reminded IDs were cleared.
            var unlinked = accountSummary("gone-1", byte: "f1", signedOut: true)
            unlinked.unlinked = true
            store.remindUnlinkedProfiles([unlinked])
            #expect(store.unlinkedNotice?.accountIdHex == hex("f1"))
        }
    }

    // MARK: Sign-in alerts & compromise guidance (#1392)

    @Test func untrustedClientClaimIsSanitizedCappedBidiIsolatedAndPlacedAfterTime() {
        let now = Date(timeIntervalSince1970: 1_700_000_600)
        // Strips bidi overrides, zero-width marks, newlines, private-use scalars, and collapses whitespace.
        let hostile = "  \u{202E}White\n\tNoise\u{200B}\u{E000}   App  "
        let claim = UnrecognizedSignInPresentation.clientClaim(hostile)
        #expect(claim == "\u{2068}White Noise App\u{2069}")

        // Overlong claims cap at 32 characters with an ellipsis and stay wrapped in FSI/PDI.
        let longClient = String(repeating: "A", count: 40)
        let capped = UnrecognizedSignInPresentation.clientClaim(longClient)
        #expect(capped == "\u{2068}\(String(repeating: "A", count: 32))…\u{2069}")

        // Invisible-only or blank claims yield nil.
        #expect(UnrecognizedSignInPresentation.clientClaim("   \u{202E}\u{200B}\n ") == nil)

        var signIn = unrecognizedSignIn(slot: hex("a1"))
        signIn.client = "whitenoise"
        signIn.appearedAt = 1_700_000_000
        let detail = UnrecognizedSignInPresentation.detail(signIn, now: now)
        let claimFragment = L10n.formatted("Says it’s: %@", "\u{2068}whitenoise\u{2069}")
        #expect(detail.contains(claimFragment))
        let claimRange = detail.range(of: claimFragment)
        // Time leads before the self-reported client claim.
        #expect(claimRange != nil && claimRange!.lowerBound > detail.startIndex)
    }

    @Test func reviewableSignInsAndTierClassificationExcludePassiveStates() {
        let activeNew = unrecognizedSignIn(slot: hex("01"), beforeThisDevice: false, signedIn: true, state: .prompt)
        let earlier = unrecognizedSignIn(slot: hex("02"), beforeThisDevice: true, signedIn: true, state: .prompt)
        let signedOut = unrecognizedSignIn(slot: hex("03"), beforeThisDevice: false, signedIn: false, state: .prompt)
        let deferred = unrecognizedSignIn(slot: hex("04"), beforeThisDevice: false, signedIn: true, state: .notNow)
        let linked = unrecognizedSignIn(slot: hex("05"), beforeThisDevice: false, signedIn: true, state: .linkedElsewhere)
        let rejected = unrecognizedSignIn(slot: hex("06"), beforeThisDevice: false, signedIn: true, state: .rejectedElsewhere)

        let all = [activeNew, earlier, signedOut, deferred, linked, rejected]
        #expect(UnrecognizedSignInPresentation.reviewable(all).map(\.slotIdHex) == [hex("01")])
        #expect(SignInAlertTier.classify(signIns: [earlier, signedOut, deferred], compromiseWarning: []) == .passive)
        #expect(SignInAlertTier.classify(signIns: all, compromiseWarning: []) == .review(count: 1))

        let warning = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("09"), keyPackageRefHex: nil, occurredAt: 100
        )
        #expect(SignInAlertTier.classify(signIns: all, compromiseWarning: [warning]) == .compromise)
    }

    @Test func unrecognizedSignInBannerHasNeutralPriorityBelowLinkRequestsAndAboveSync() {
        let sync = ChatSyncProgressBanner(done: 1, total: 2, onNewDevice: true, closedChats: 0)
        let other = OtherProfileLinkRequest(accountIdHex: hex("b2"), accountRef: "secondary", promptID: "p-other")

        // Unknown sign-in banner beats sync progress and post-link notice.
        #expect(DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: [],
            presentedPromptID: nil,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false,
            reviewableSignInCount: 2,
            chatSyncProgress: sync,
            showsPostLinkChatsNotice: true
        ) == .unrecognizedSignIns(count: 2))

        // Higher-urgency banners still take precedence over unknown sign-ins.
        #expect(DeviceAttentionBanner.select(
            compromiseWarningCount: 1,
            pendingPromptIDs: [],
            presentedPromptID: nil,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false,
            reviewableSignInCount: 2
        ) == .compromiseWarning)

        #expect(DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: ["p1"],
            presentedPromptID: nil,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false,
            reviewableSignInCount: 2
        ) == .linkRequest(promptID: "p1"))

        #expect(DeviceAttentionBanner.select(
            compromiseWarningCount: 0,
            pendingPromptIDs: [],
            presentedPromptID: nil,
            newDeviceStep: .intro,
            newDeviceFlowVisible: false,
            otherProfileRequest: other,
            reviewableSignInCount: 2
        ) == .otherProfileLinkRequest(other))
    }

    @Test func compromiseWarningItemKeysDistinguishReasonSlotKeyPackageAndTimestamp() {
        let base = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("11"), keyPackageRefHex: nil, occurredAt: 100
        )
        let same = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("11"), keyPackageRefHex: nil, occurredAt: 100
        )
        let differentReason = CompromiseWarningItemFfi(
            reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("11"), keyPackageRefHex: hex("aa"), occurredAt: 100
        )
        let differentSlot = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("22"), keyPackageRefHex: nil, occurredAt: 100
        )
        let differentTimestamp = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("11"), keyPackageRefHex: nil, occurredAt: 200
        )
        #expect(CompromiseWarningPresentation.itemKey(base) == CompromiseWarningPresentation.itemKey(same))
        #expect(CompromiseWarningPresentation.itemKey(base) != CompromiseWarningPresentation.itemKey(differentReason))
        #expect(CompromiseWarningPresentation.itemKey(base) != CompromiseWarningPresentation.itemKey(differentSlot))
        #expect(CompromiseWarningPresentation.itemKey(base) != CompromiseWarningPresentation.itemKey(differentTimestamp))
    }

    @Test func signInNotificationPlannerBatchesDeduplicatesUpdatesQuietlyAndWithdraws() {
        let s1 = unrecognizedSignIn(slot: hex("01"))
        let s2 = unrecognizedSignIn(slot: hex("02"))
        let w1 = CompromiseWarningItemFfi(
            reason: .rejectedSignIn, slotIdHex: hex("99"), keyPackageRefHex: nil, occurredAt: 50
        )
        let w2 = CompromiseWarningItemFfi(
            reason: .foreignOwnSlotKeyPackage, slotIdHex: hex("98"), keyPackageRefHex: hex("ab"), occurredAt: 60
        )

        // Two new unknown sign-ins arriving together share one alerting notification.
        let initial = SignInAlertNotificationPlanner.plan(
            signIns: [s1, s2],
            compromiseWarning: [w1],
            announcedSignIns: [],
            announcedWarnings: [],
            shownReviewCount: 0
        )
        #expect(initial.reviewCount == 2)
        #expect(initial.reviewAlerts == true)
        #expect(initial.withdrawReview == false)
        #expect(initial.postCompromise == true)
        #expect(initial.withdrawCompromise == false)

        // Re-reading the same state produces no duplicate alert.
        let repeatRead = SignInAlertNotificationPlanner.plan(
            signIns: [s1, s2],
            compromiseWarning: [w1],
            announcedSignIns: initial.activeReviewSlots,
            announcedWarnings: initial.activeWarningKeys,
            shownReviewCount: 2
        )
        #expect(repeatRead.reviewCount == nil)
        #expect(repeatRead.reviewAlerts == false)
        #expect(repeatRead.postCompromise == false)

        // Answering one of the two sign-ins updates the count quietly without alerting.
        let decreased = SignInAlertNotificationPlanner.plan(
            signIns: [s2],
            compromiseWarning: [w1, w2],
            announcedSignIns: initial.activeReviewSlots,
            announcedWarnings: initial.activeWarningKeys,
            shownReviewCount: 2
        )
        #expect(decreased.reviewCount == 1)
        #expect(decreased.reviewAlerts == false)
        #expect(decreased.postCompromise == true)

        // Clearing sign-ins and warnings withdraws both notifications.
        let cleared = SignInAlertNotificationPlanner.plan(
            signIns: [],
            compromiseWarning: [],
            announcedSignIns: initial.activeReviewSlots,
            announcedWarnings: decreased.activeWarningKeys,
            shownReviewCount: 1
        )
        #expect(cleared.withdrawReview == true)
        #expect(cleared.withdrawCompromise == true)
    }

    @Test func deviceSecurityNotificationPresentationStaysNeutralAcrossPreviewModes() {
        let accountId = hex("a5")
        let accountRef = "secret-account-label"

        for mode in [NotificationPreviewMode.generic, .senderOnly, .senderAndMessage] {
            let signIn = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: accountId,
                accountRef: accountRef,
                kind: .signIn,
                count: 2,
                previewMode: mode
            )
            #expect(!signIn.title.contains(accountRef))
            #expect(!signIn.body.contains(accountRef))
            #expect(!signIn.title.contains(accountId))
            #expect(!signIn.body.contains(accountId))
            #expect(signIn.categoryIdentifier == NotificationActionCategory.deviceSecuritySignIn)
            #expect(LocalNotificationProjection.devicesRoute(from: signIn.userInfo) == LocalDevicesNotificationRoute(
                accountIdHex: accountId,
                accountRef: accountRef,
                kind: .signIn
            ))

            let compromise = LocalNotificationProjection.makeDeviceSecurityPresentation(
                accountIdHex: accountId,
                accountRef: accountRef,
                kind: .compromise,
                count: 1,
                previewMode: mode
            )
            #expect(!compromise.title.contains(accountRef))
            #expect(!compromise.body.contains(accountRef))
            #expect(!compromise.title.contains(accountId))
            #expect(!compromise.body.contains(accountId))
            #expect(compromise.categoryIdentifier == NotificationActionCategory.deviceSecurityCompromise)
            #expect(compromise.highPriority == true)
            #expect(LocalNotificationProjection.devicesRoute(from: compromise.userInfo) == LocalDevicesNotificationRoute(
                accountIdHex: accountId,
                accountRef: accountRef,
                kind: .compromise
            ))
        }

        let quietSignIn = LocalNotificationProjection.makeDeviceSecurityPresentation(
            accountIdHex: accountId,
            accountRef: accountRef,
            kind: .signIn,
            count: 1,
            previewMode: .senderAndMessage,
            quiet: true
        )
        #expect(LocalNotificationProjection.isQuietDeviceSecurityNotification(from: quietSignIn.userInfo))
    }
}
