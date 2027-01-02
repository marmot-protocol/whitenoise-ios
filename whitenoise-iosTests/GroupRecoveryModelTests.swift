import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// The open chat's recovery area for a chat MDK set aside because it couldn't
/// load it: MDK keeps new messages, and Retry asks it to load the chat again.
@MainActor
struct GroupRecoveryModelTests {
    private let groupID = hex("41")

    @Test(.marmotRuntimeConcurrencyLimit)
    func aSetAsideChatSaysSoAndOtherFailedReadsKeepTheGenericError() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)

            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.setAsideReason == .openMlsLoadFailed)
            #expect(model.errorMessage == nil)
            #expect(model.hasContent)

            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: hex("42"), reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.setAsideReason == nil)
            #expect(model.errorMessage != nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func retryClearsARepairedChatAndExplainsOneThatIsStillSetAside() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .groupRecordLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)

            #expect(await !model.repair(using: appState, groupID: groupID))
            #expect(model.setAsideReason == .groupRecordLoadFailed)
            #expect(model.repairError != nil)

            mdk.repairs = true
            #expect(await model.repair(using: appState, groupID: groupID))
            #expect(model.setAsideReason == nil)
            #expect(model.repairError == nil)
            #expect(!model.hasContent)
            #expect(mdk.repairRequests == [groupID, groupID])
        }
    }

    /// The caller reloads the open chat after a repair, so the profile may
    /// change neither while MDK works nor while the status is read again.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func aRepairThatEndsUnderAnotherProfileIsNotReported(whileReadingStatus: Bool) async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            mdk.repairs = true
            let switchProfile = { appState.activeAccountRef = "another-account" }
            if whileReadingStatus { mdk.duringStatusRead = switchProfile } else { mdk.duringRepair = switchProfile }

            #expect(await !model.repair(using: appState, groupID: groupID))
        }
    }

    @Test func siblingRecoveryStatesMapToPlainWordingAndNeverPresentUnfinishedAsSuccess() {
        let allStates: [SiblingChatRecoveryStateFfi] = [
            .probing, .awaitingGrantConfirmation, .granted, .awaitingConfirmation, .healed,
            .alreadyConverged, .requiresAdminResync, .noHealthySibling, .fallbackNip59,
            .cancelled, .failed
        ]
        for state in allStates {
            let display = SiblingChatRecoveryPresentation.display(for: siblingStatus(state))
            #expect(!display.title.isEmpty)
            #expect(!display.message.isEmpty)
            #expect(!display.title.localizedCaseInsensitiveContains("nip"))
            #expect(!display.message.localizedCaseInsensitiveContains("nip"))
            #expect(!display.message.localizedCaseInsensitiveContains("mls"))
            #expect(display.missingOwnMessagesNote == nil)
            if state != .healed {
                #expect(display.tone != .success)
            }
        }
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.probing)).isInProgress)
        let awaitingGrant = SiblingChatRecoveryPresentation.display(for: siblingStatus(.awaitingGrantConfirmation))
        #expect(awaitingGrant.tone == .warning)
        #expect(!awaitingGrant.isInProgress)
        #expect(awaitingGrant.leadsToGrantConfirmation)
        #expect(!awaitingGrant.leadsToRejoinConfirmation)
        #expect(awaitingGrant.showsInConversationBanner)
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.granted)).isInProgress)
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.fallbackNip59)).isInProgress)
        let awaitingRejoin = SiblingChatRecoveryPresentation.display(for: siblingStatus(.awaitingConfirmation))
        #expect(awaitingRejoin.leadsToRejoinConfirmation)
        #expect(!awaitingRejoin.leadsToGrantConfirmation)
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.healed)).tone == .success)
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.alreadyConverged)).tone == .neutral)
        let cancelled = SiblingChatRecoveryPresentation.display(for: siblingStatus(.cancelled))
        #expect(cancelled.tone == .neutral)
        #expect(!cancelled.isInProgress)
        #expect(!cancelled.leadsToGrantConfirmation)
        #expect(!cancelled.leadsToRejoinConfirmation)
        #expect(!cancelled.showsInConversationBanner)
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.requiresAdminResync)).message.localizedCaseInsensitiveContains("admin"))
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.noHealthySibling)).message.localizedCaseInsensitiveContains("another"))
        #expect(SiblingChatRecoveryPresentation.display(for: siblingStatus(.failed, requiresAdminResync: true)).message.localizedCaseInsensitiveContains("admin"))

        let withMissing = SiblingChatRecoveryPresentation.display(
            for: siblingStatus(.healed, confirmedMissingOwnMessageIds: [hex("99")])
        )
        #expect(withMissing.missingOwnMessagesNote != nil)
        #expect(withMissing.showsInConversationBanner)

        let unverifiedGrant = SiblingChatRecoveryPresentation.display(
            for: siblingStatus(.awaitingGrantConfirmation, deliveryUnverified: true)
        )
        #expect(unverifiedGrant.missingOwnMessagesNote != nil)
        #expect(unverifiedGrant.missingOwnMessagesNote != withMissing.missingOwnMessagesNote)
        #expect(unverifiedGrant.showsInConversationBanner)
        #expect(
            SiblingChatRecoveryPresentation.grantConfirmationMessage(deliveryUnverified: true)
                != SiblingChatRecoveryPresentation.grantConfirmationMessage(deliveryUnverified: false)
        )

        let unverifiedCancelled = SiblingChatRecoveryPresentation.display(
            for: siblingStatus(.cancelled, deliveryUnverified: true)
        )
        #expect(unverifiedCancelled.missingOwnMessagesNote == nil)
        #expect(!unverifiedCancelled.showsInConversationBanner)

        let retryingHealed = SiblingChatRecoveryPresentation.content(
            status: siblingStatus(.healed, confirmedMissingOwnMessageIds: [hex("99")]),
            activeAction: .requesting,
            error: nil
        )
        #expect(retryingHealed?.isInProgress == true)
        #expect(retryingHealed?.tone == .inProgress)
        #expect(retryingHealed?.title != withMissing.title)
        #expect(retryingHealed?.missingOwnMessagesNote == withMissing.missingOwnMessagesNote)

        let confirming = SiblingChatRecoveryPresentation.content(
            status: siblingStatus(.awaitingGrantConfirmation, deliveryUnverified: true),
            activeAction: .confirming,
            error: nil
        )
        #expect(confirming?.isInProgress == true)
        #expect(confirming?.missingOwnMessagesNote == unverifiedGrant.missingOwnMessagesNote)

        let failedWithMissing = SiblingChatRecoveryPresentation.content(
            status: siblingStatus(.healed, confirmedMissingOwnMessageIds: [hex("99")]),
            activeAction: nil,
            error: DeviceGroupRefusal(reason: "device_group_busy").message,
            errorAction: .requesting
        )
        #expect(failedWithMissing?.isError == true)
        #expect(failedWithMissing?.missingOwnMessagesNote == withMissing.missingOwnMessagesNote)

        let failedConfirm = SiblingChatRecoveryPresentation.content(
            status: siblingStatus(.awaitingGrantConfirmation),
            activeAction: nil,
            error: DeviceGroupRefusal(reason: "sibling_recovery_offer_expired").message,
            errorAction: .confirming
        )
        #expect(failedConfirm?.isError == true)
        #expect(failedConfirm?.title != failedWithMissing?.title)
    }

    @Test func siblingRepairVisibilityRequiresOrdinaryChatAndLinkableAccount() {
        let active = accountSummary("primary", byte: "a1")
        let readOnly = AccountSummaryFfi(
            label: "pub", accountIdHex: hex("a2"), localSigning: false, externalSigning: false,
            signedOut: false, running: true, unlinked: false
        )
        let signedOut = AccountSummaryFfi(
            label: "out", accountIdHex: hex("a3"), localSigning: true, externalSigning: false,
            signedOut: true, running: false, unlinked: false
        )
        let unlinked = AccountSummaryFfi(
            label: "unlinked", accountIdHex: hex("a4"), localSigning: true, externalSigning: false,
            signedOut: false, running: true, unlinked: true
        )

        #expect(SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID), account: active, deviceLinksAvailable: true))
        #expect(SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, unrecoverable: true), account: active, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID), account: active, deviceLinksAvailable: false))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID), account: readOnly, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID), account: signedOut, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID), account: unlinked, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, pendingConfirmation: true), account: active, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, disbanded: true), account: active, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, disbanding: true), account: active, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, reinitialized: true), account: active, deviceLinksAvailable: true))
        #expect(!SiblingChatRecoveryPresentation.canOfferRepair(
            group: group(name: "Group", id: groupID, selfMembership: .left), account: active, deviceLinksAvailable: true))
    }

    @Test func siblingRepairRefusalUsesCodeWordingNeverRawCode() {
        let codes = [
            "not_trusted_device_group", "device_group_forbidden", "sender_not_tagged", "device_group_busy",
            "no_pending_sibling_recovery_grant", "sibling_recovery_offer_expired", "sibling_recovery_baseline_ineligible"
        ]
        for code in codes {
            let message = SiblingChatRecoveryPresentation.errorMessage(for: MarmotKitError.Refused(code: code))
            #expect(message == DeviceGroupRefusal(reason: code).message)
            #expect(!message.contains(code))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func siblingRepairSendsOneRequestPerTapAndUpdatesStatus() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            let checkpoint = AsyncTestCheckpoint()
            mdk.onResync = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.probing)
                )
            }

            let first = Task { await model.requestSiblingResync(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            #expect(model.isRequestingSiblingResync)
            #expect(await !model.requestSiblingResync(using: appState, groupID: groupID))
            await checkpoint.release()

            #expect(await first.value)
            #expect(mdk.resyncRequests == [groupID])
            #expect(!model.isRequestingSiblingResync)
            #expect(model.status?.siblingRecovery?.state == .probing)
            #expect(model.showsSiblingRecoveryBanner)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func siblingRepairDropsLateReplyAfterAccountSwitchAndRefusalSetsCodeMessage() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)

            mdk.onResync = { throw MarmotKitError.Refused(code: "not_trusted_device_group") }
            #expect(await !model.requestSiblingResync(using: appState, groupID: groupID))
            #expect(model.siblingResyncError == DeviceGroupRefusal(reason: "not_trusted_device_group").message)

            let checkpoint = AsyncTestCheckpoint()
            mdk.onResync = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.healed)
                )
            }
            let inFlight = Task { await model.requestSiblingResync(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            appState.activeAccountRef = "other-account"
            await checkpoint.release()

            #expect(await !inFlight.value)
            #expect(model.status == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func aLateRefreshReplyCannotOverwriteNewerSiblingRepairStatus() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            let checkpoint = AsyncTestCheckpoint()
            mdk.onStatus = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: nil
                )
            }
            mdk.onResync = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.probing)
                )
            }

            let staleRefresh = Task { await model.refresh(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            #expect(await model.requestSiblingResync(using: appState, groupID: groupID))
            await checkpoint.release()
            await staleRefresh.value

            #expect(model.status?.siblingRecovery?.state == .probing)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func aLateSiblingRepairResponseCannotOverwriteANewerOverlappingRefresh() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            let checkpoint = AsyncTestCheckpoint()
            let offer = GroupRejoinInvitationFfi(
                welcomeIdHex: hex("77"),
                welcomerAccountIdHex: hex("88"),
                epoch: 5,
                localStateToken: "tok-1"
            )
            let awaitingStatus = GroupRecoveryStatusFfi(
                groupIdHex: groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                failedReinvites: 0, rejoinInvitations: [offer], historyMayBeIncomplete: false,
                historyNoticeIds: [], siblingRecovery: siblingStatus(.awaitingConfirmation)
            )
            mdk.onStatus = { awaitingStatus }
            mdk.onResync = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.probing)
                )
            }

            let repairTask = Task { await model.requestSiblingResync(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.status?.siblingRecovery?.state == .awaitingConfirmation)
            await checkpoint.release()
            #expect(await repairTask.value)

            #expect(model.status?.siblingRecovery?.state == .awaitingConfirmation)
            #expect(model.status?.rejoinInvitations == [offer])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func confirmSiblingRepairAdvancesFromAwaitingGrantAndBlocksConcurrentActions() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.onStatus = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.awaitingGrantConfirmation, deliveryUnverified: true)
                )
            }
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.status?.siblingRecovery?.state == .awaitingGrantConfirmation)

            let checkpoint = AsyncTestCheckpoint()
            mdk.onConfirm = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.granted, deliveryUnverified: true)
                )
            }

            let confirmTask = Task { await model.confirmSiblingResync(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            #expect(model.activeSiblingResyncAction == .confirming)
            #expect(await !model.confirmSiblingResync(using: appState, groupID: groupID))
            #expect(await !model.cancelSiblingResync(using: appState, groupID: groupID))
            #expect(await !model.requestSiblingResync(using: appState, groupID: groupID))
            await checkpoint.release()

            #expect(await confirmTask.value)
            #expect(mdk.confirmRequests == [groupID])
            #expect(mdk.cancelRequests.isEmpty)
            #expect(model.activeSiblingResyncAction == nil)
            #expect(model.status?.siblingRecovery?.state == .granted)
            #expect(model.showsSiblingRecoveryBanner)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func confirmSiblingRepairFailureRefreshesStaleOfferAndSurfacesRefusal() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            var currentState: SiblingChatRecoveryStateFfi = .awaitingGrantConfirmation
            mdk.onStatus = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(currentState)
                )
            }
            await model.refresh(using: appState, groupID: groupID)

            mdk.onConfirm = {
                currentState = .failed
                throw MarmotKitError.Refused(code: "sibling_recovery_offer_expired")
            }

            #expect(await !model.confirmSiblingResync(using: appState, groupID: groupID))
            #expect(model.status?.siblingRecovery?.state == .failed)
            #expect(model.siblingResyncError == DeviceGroupRefusal(reason: "sibling_recovery_offer_expired").message)
            #expect(model.siblingResyncErrorAction == .confirming)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func cancelSiblingRepairTransitionsToCancelledAndClearsSessionBanner() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.onResync = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.awaitingGrantConfirmation)
                )
            }
            #expect(await model.requestSiblingResync(using: appState, groupID: groupID))
            #expect(model.showsSiblingRecoveryBanner)

            mdk.onCancel = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.cancelled)
                )
            }
            #expect(await model.cancelSiblingResync(using: appState, groupID: groupID))
            #expect(mdk.cancelRequests == [groupID])
            #expect(model.status?.siblingRecovery?.state == .cancelled)
            #expect(!model.showsSiblingRecoveryBanner)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func confirmAndCancelDropLateRepliesAndRejectSwitchedAccounts() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SiblingResyncStub(groupID: groupID)
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.onStatus = {
                GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.awaitingGrantConfirmation)
                )
            }
            await model.refresh(using: appState, groupID: groupID)

            // Switching accounts before calling confirm/cancel refuses to act on the stale offer.
            appState.activeAccountRef = "other-account"
            #expect(await !model.confirmSiblingResync(using: appState, groupID: groupID))
            #expect(await !model.cancelSiblingResync(using: appState, groupID: groupID))
            #expect(mdk.confirmRequests.isEmpty)
            #expect(mdk.cancelRequests.isEmpty)

            // Switching accounts while confirm is in flight drops the late reply.
            appState.activeAccountRef = "primary"
            let checkpoint = AsyncTestCheckpoint()
            mdk.onConfirm = {
                await checkpoint.pause()
                return GroupRecoveryStatusFfi(
                    groupIdHex: self.groupID, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [], siblingRecovery: self.siblingStatus(.granted)
                )
            }
            let inFlight = Task { await model.confirmSiblingResync(using: appState, groupID: groupID) }
            await checkpoint.waitUntilPaused()
            appState.activeAccountRef = "other-account"
            await checkpoint.release()

            #expect(await !inFlight.value)
            #expect(model.status?.siblingRecovery?.state == .awaitingGrantConfirmation)
        }
    }

    private func siblingStatus(
        _ state: SiblingChatRecoveryStateFfi,
        confirmedMissingOwnMessageIds: [String] = [],
        deliveryUnverified: Bool = false,
        requiresAdminResync: Bool = false
    ) -> SiblingChatRecoveryStatusFfi {
        SiblingChatRecoveryStatusFfi(
            state: state,
            trigger: .manual,
            startedAt: 1,
            updatedAt: 2,
            confirmedMissingOwnMessageIds: confirmedMissingOwnMessageIds,
            deliveryUnverified: deliveryUnverified,
            requiresAdminResync: requiresAdminResync
        )
    }

    private func readyAppState(client: MarmotClient) -> AppState {
        let appState = AppState.test(client: client)
        let account = accountSummary("primary", byte: "a1")
        appState.accountStore.accounts = [account]
        appState.activeAccountRef = account.label
        appState.setPhase(.ready)
        return appState
    }
}

@MainActor
private final class SiblingResyncStub {
    let groupID: String
    var onStatus: (@MainActor () async throws -> GroupRecoveryStatusFfi)?
    var onResync: @MainActor () async throws -> GroupRecoveryStatusFfi = {
        throw MarmotKitError.Runtime(details: "unset")
    }
    var onConfirm: @MainActor () async throws -> GroupRecoveryStatusFfi = {
        throw MarmotKitError.Runtime(details: "unset")
    }
    var onCancel: @MainActor () async throws -> GroupRecoveryStatusFfi = {
        throw MarmotKitError.Runtime(details: "unset")
    }
    private(set) var resyncRequests: [String] = []
    private(set) var confirmRequests: [String] = []
    private(set) var cancelRequests: [String] = []

    init(groupID: String) {
        self.groupID = groupID
    }

    var calls: GroupRecoveryCalls {
        GroupRecoveryCalls(
            status: { _, _, groupIdHex in
                if let onStatus = self.onStatus {
                    return try await onStatus()
                }
                return GroupRecoveryStatusFfi(
                    groupIdHex: groupIdHex, automaticRecoveryFailed: false, pendingReinvites: 0,
                    failedReinvites: 0, rejoinInvitations: [], historyMayBeIncomplete: false,
                    historyNoticeIds: [])
            },
            setAsideChats: { _, _ in [] },
            repair: { _, _, _ in false },
            requestSiblingResync: { _, _, groupIdHex in
                self.resyncRequests.append(groupIdHex)
                return try await self.onResync()
            },
            confirmSiblingResync: { _, _, groupIdHex in
                self.confirmRequests.append(groupIdHex)
                return try await self.onConfirm()
            },
            cancelSiblingResync: { _, _, groupIdHex in
                self.cancelRequests.append(groupIdHex)
                return try await self.onCancel()
            }
        )
    }
}

@MainActor
private final class SetAsideChatStub {
    /// What MDK lists as set aside. The status read fails until a repair works.
    var setAside: [AppQuarantinedGroupFfi] = []
    var repairs = false
    var duringRepair: @MainActor () -> Void = {}
    var duringStatusRead: @MainActor () -> Void = {}
    private(set) var repairRequests: [String] = []
    private var isRepaired = false

    var calls: GroupRecoveryCalls {
        GroupRecoveryCalls(
            status: { _, _, groupIdHex in
                self.duringStatusRead()
                guard self.isRepaired else { throw MarmotKitError.UnknownGroup(groupIdHex: groupIdHex) }
                return GroupRecoveryStatusFfi(
                    groupIdHex: groupIdHex, automaticRecoveryFailed: false, pendingReinvites: 0, failedReinvites: 0,
                    rejoinInvitations: [], historyMayBeIncomplete: false, historyNoticeIds: [])
            },
            setAsideChats: { _, _ in self.setAside },
            repair: { _, _, groupIdHex in
                self.repairRequests.append(groupIdHex)
                self.duringRepair()
                if self.repairs {
                    self.isRepaired = true
                    self.setAside = []
                }
                return self.repairs
            }
        )
    }
}
