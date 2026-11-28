import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct DeviceLinkPresentationTests {
    // MARK: Refusals

    @Test func readsTheReasonFromMDKsRuntimeRefusal() {
        let refusal = DeviceGroupRefusal(
            error: MarmotKitError.Runtime(details: "device group refused: device_group_busy")
        )
        #expect(refusal?.reason == "device_group_busy")
        #expect(refusal?.isUnsupported == false)
        #expect(DeviceGroupRefusal(
            error: MarmotKitError.Runtime(details: "device group refused: pairing_unsupported (dev only)")
        )?.isUnsupported == true)
    }

    @Test func otherErrorsAreNotDeviceGroupRefusals() {
        #expect(DeviceGroupRefusal(error: MarmotKitError.Runtime(details: "relay timeout")) == nil)
        #expect(DeviceGroupRefusal(error: MarmotKitError.Runtime(details: "device group refused: ")) == nil)
        #expect(DeviceGroupRefusal(error: CancellationError()) == nil)
    }

    @Test func refusalsAreWordedForPeopleNotAsTheirReasonCode() {
        let reasons = ["device_group_busy", "too_many_devices", "this_device", "something_new"]
        for reason in reasons {
            let message = DeviceGroupRefusal(reason: reason).message
            #expect(!message.isEmpty)
            #expect(!message.contains(reason))
        }
        let error = MarmotKitError.Runtime(details: "device group refused: unknown_device")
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

    @Test func theNewestRequestNeedingAttentionPresentsItself() {
        let prompts = [
            linkPrompt("limited", .rateLimited(retryAt: 1)),
            linkPrompt("old", .comparing(code: linkCode())),
            linkPrompt("new", .preparing),
            linkPrompt("done", .ended(reason: .cancelled)),
        ]
        #expect(DeviceLinkPromptPolicy.promptToPresent(prompts: prompts, presentedID: nil, dismissedIDs: []) == "new")
        #expect(DeviceLinkPromptPolicy.promptToPresent(
            prompts: prompts, presentedID: nil, dismissedIDs: ["new"]
        ) == "old")
        // One MDK can't link yet still presents itself, to say why.
        #expect(DeviceLinkPromptPolicy.promptToPresent(
            prompts: prompts, presentedID: nil, dismissedIDs: ["new", "old"]
        ) == "limited")
        #expect(DeviceLinkPromptPolicy.promptToPresent(
            prompts: prompts, presentedID: nil, dismissedIDs: ["new", "old", "limited"]
        ) == nil)
    }

    @Test func aRequestThatCantBeLinkedYetOffersOnlyNotNow() {
        let waiting: [DeviceLinkPromptStateFfi] = [
            .rateLimited(retryAt: 1), .cannotLink(missing: ["x"]), .tooManyDevices, .competingRequests,
        ]
        for state in waiting {
            #expect(DeviceLinkPromptPresentation.needsAttention(state))
            #expect(DeviceLinkPromptPresentation.canDecline(state))
        }
        // Once linking runs or ends there is nothing left to decline.
        for state: DeviceLinkPromptStateFfi in [.linking, .linked, .ended(reason: .cancelled)] {
            #expect(!DeviceLinkPromptPresentation.canDecline(state))
        }
    }

    @Test func aRequestOnScreenStaysThroughItsOutcome() {
        let prompts = [linkPrompt("a", .linked), linkPrompt("b", .preparing)]
        #expect(DeviceLinkPromptPolicy.promptToPresent(prompts: prompts, presentedID: "a", dismissedIDs: []) == "a")
        // Once MDK stops listing it, the sheet moves on.
        #expect(DeviceLinkPromptPolicy.promptToPresent(
            prompts: [linkPrompt("b", .preparing)], presentedID: "a", dismissedIDs: []
        ) == "b")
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
        let approving = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: false, total: 10, remaining: 3)
        let joining = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: true, total: 10, remaining: 3)
        #expect(progress([approving]) != nil)
        #expect(progress([joining]) != nil)
        #expect(progress([approving]) != progress([joining]))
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
        #expect(select(postLinkNotice: true) == .postLinkChatsNotice)
        #expect(select() == nil)
    }

    @Test func activeChatProgressPrefersThisDevicesJoiningProgressAndIgnoresCompletedOrInvalid() {
        let approving = LinkChatProgressFfi(slotIdHex: hex("a"), onNewDevice: false, total: 8, remaining: 5)
        let joining = LinkChatProgressFfi(slotIdHex: hex("b"), onNewDevice: true, total: 4, remaining: 3)
        let completed = LinkChatProgressFfi(slotIdHex: hex("c"), onNewDevice: true, total: 4, remaining: 0)
        let invalid = LinkChatProgressFfi(slotIdHex: hex("d"), onNewDevice: true, total: 2, remaining: 5)

        // New-device joining wins over approver progress and carries 0 closed chats (approver-local count).
        #expect(
            LinkedDevicePresentation.activeChatProgress(in: [approving, joining], closedChats: 12)
                == ChatSyncProgressBanner(done: 1, total: 4, onNewDevice: true, closedChats: 0)
        )
        // Approver progress carries closed chats so the banner explains skipped chats.
        #expect(
            LinkedDevicePresentation.activeChatProgress(in: [completed, invalid, approving], closedChats: 12)
                == ChatSyncProgressBanner(done: 3, total: 8, onNewDevice: false, closedChats: 12)
        )
        #expect(LinkedDevicePresentation.activeChatProgress(in: [completed, invalid], closedChats: 12) == nil)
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

    @Test func accountDevicesNudgeCooldownExpiresAfterCooldownAndClearsOnEnable() throws {
        let suiteName = "DeviceLinkPresentationTests.nudgeCooldown.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let beforeExpiry = start.addingTimeInterval(AccountDevicesNudgeCooldown.cooldownInterval - 1)
        let atExpiry = start.addingTimeInterval(AccountDevicesNudgeCooldown.cooldownInterval)

        #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a1"), groupIdHex: hex("g1"), now: start, defaults: defaults
        ))
        AccountDevicesNudgeCooldown.dismiss(
            accountIdHex: hex("a1"), groupIdHex: hex("g1"), now: start, defaults: defaults
        )
        #expect(AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a1"), groupIdHex: hex("g1"), now: beforeExpiry, defaults: defaults
        ))
        #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a1"), groupIdHex: hex("g1"), now: atExpiry, defaults: defaults
        ))
        // Scoped per profile and group.
        #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a2"), groupIdHex: hex("g1"), now: beforeExpiry, defaults: defaults
        ))
        #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a1"), groupIdHex: hex("g2"), now: beforeExpiry, defaults: defaults
        ))

        // Dismissing another chat after expiry prunes the expired entry.
        AccountDevicesNudgeCooldown.dismiss(
            accountIdHex: hex("a1"), groupIdHex: hex("g2"), now: atExpiry, defaults: defaults
        )
        let stored = defaults.dictionary(forKey: AccountDevicesNudgeCooldown.storageKey) as? [String: Double]
        #expect(stored?.keys.contains("\(hex("a1")):\(hex("g1"))") == false)
        #expect(stored?.keys.contains("\(hex("a1")):\(hex("g2"))") == true)

        AccountDevicesNudgeCooldown.clear(accountIdHex: hex("a1"), groupIdHex: hex("g2"), defaults: defaults)
        #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
            accountIdHex: hex("a1"), groupIdHex: hex("g2"), now: atExpiry, defaults: defaults
        ))
    }

    @Test func accountDevicesConversationBannerRequiresEligibleActiveUnblockedChat() {
        func shows(
            activation: AccountDevicesActivationFfi? = .eligible,
            pendingInvite: Bool = false,
            active: Bool = true,
            disbanding: Bool = false,
            searching: Bool = false,
            recovery: Bool = false,
            coolingDown: Bool = false
        ) -> Bool {
            AccountDevicesNudgePolicy.shouldShowConversationBanner(
                activation: activation,
                hasPendingInvite: pendingInvite,
                isActiveParticipant: active,
                isDisbandingOrDisbanded: disbanding,
                isSearchActive: searching,
                hasRecoveryBanner: recovery,
                isCoolingDown: coolingDown
            )
        }
        #expect(shows())
        #expect(!shows(activation: nil))
        #expect(!shows(activation: .alreadyEnabled))
        #expect(!shows(activation: .notAdmin))
        #expect(!shows(activation: .membersNeedUpdate))
        #expect(!shows(pendingInvite: true))
        #expect(!shows(active: false))
        #expect(!shows(disbanding: true))
        #expect(!shows(searching: true))
        #expect(!shows(recovery: true))
        #expect(!shows(coolingDown: true))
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
        }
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
}
