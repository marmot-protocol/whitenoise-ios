import Foundation
import MarmotKit

/// The MDK calls behind a chat's recovery status, and behind the repair of a
/// chat MDK set aside because it couldn't load it.
nonisolated struct GroupRecoveryCalls: Sendable {
    var status: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi
    var setAsideChats: @MainActor (MarmotClient, _ accountRef: String) async throws -> [AppQuarantinedGroupFfi]
    var repair: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool

    static let live = GroupRecoveryCalls(
        status: { try await $0.groupRecoveryStatus(accountRef: $1, groupIdHex: $2) },
        setAsideChats: { try await $0.quarantinedGroups(accountRef: $1) },
        repair: { try await $0.retryHydrateQuarantinedGroup(accountRef: $1, groupIdHex: $2) }
    )
}

@MainActor @Observable
final class GroupRecoveryModel {
    private(set) var status: GroupRecoveryStatusFfi?
    /// Set while MDK can't load this chat. It keeps new messages without
    /// showing them until a repair, or for some reasons a restart, succeeds.
    private(set) var setAsideReason: AppGroupHydrationQuarantineReasonFfi?
    private(set) var isRepairing = false
    private(set) var repairError: String?
    private(set) var isBusy = false
    var errorMessage: String?
    /// MDK stopped retrying this chat's sync after repeated failures; sends
    /// stay queued until it resumes.
    private(set) var syncParked = false
    private(set) var isRetryingSync = false
    private(set) var syncRetryError: String?
    /// Relays that refused one of this device's confirmed group changes for
    /// good. MDK keeps warning, across restarts, until the user dismisses it.
    private(set) var refusedRelays: [GroupCommitRefusedRelayFfi] = []
    private(set) var isDismissingRefusal = false
    private(set) var refusalDismissError: String?
    /// Set when a reinitialized group's successor didn't arrive within MDK's window.
    private(set) var reinitSuccessorNotReceived = false
    private(set) var isDismissingReinitNotice = false
    private(set) var reinitDismissError: String?
    private var generation = UUID()
    private var readTicket = UUID()
    private var accountRef: String?
    private var runtimeGeneration: Int?
    private let calls: GroupRecoveryCalls

    init(calls: GroupRecoveryCalls = .live) {
        self.calls = calls
    }

    func invalidate() {
        generation = UUID()
        readTicket = UUID()
        status = nil
        setAsideReason = nil
        isRepairing = false
        repairError = nil
        accountRef = nil
        runtimeGeneration = nil
        isBusy = false
        errorMessage = nil
        syncParked = false
        isRetryingSync = false
        syncRetryError = nil
        refusedRelays = []
        isDismissingRefusal = false
        refusalDismissError = nil
        reinitSuccessorNotReceived = false
        isDismissingReinitNotice = false
        reinitDismissError = nil
    }

    func refresh(using appState: AppState, groupID: String) async {
        guard !Task.isCancelled, appState.canUseRuntimeForForegroundWork, let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else { return }
        if accountRef != account || runtimeGeneration != appState.runtimeGeneration {
            invalidate()
            accountRef = account
            runtimeGeneration = appState.runtimeGeneration
        }
        let context = generation
        let ticket = UUID()
        readTicket = ticket
        let recovery: Result<GroupRecoveryStatusFfi, Error>
        var setAside: AppGroupHydrationQuarantineReasonFfi?
        do {
            recovery = .success(try await calls.status(client, account, groupID))
        } catch {
            recovery = .failure(error)
            // MDK answers for a chat it set aside as if it didn't know it.
            setAside = (try? await calls.setAsideChats(client, account))?.first { $0.groupIdHex == groupID }?.reason
        }
        // A failed read keeps the last answer; the next group-state event re-reads it.
        let parked = try? await client.groupMlsState(accountRef: account, groupIdHex: groupID).convergenceParked
        // nil delivery: nothing owed and every refusal acknowledged. A failed read keeps the last answer.
        let delivery: GroupCommitDeliveryFfi?? = try? await client.groupCommitDelivery(
            accountRef: account, groupIdHex: groupID)
        // Re-read the group record so MDK recomputes `successorStatus` (e.g. `.notReceived` after 1 day).
        let groupRecord = (try? await client.groupDetails(accountRef: account, groupIdHex: groupID))?.group
        guard !Task.isCancelled, generation == context, readTicket == ticket, matches(appState) else { return }
        if let groupRecord {
            reinitSuccessorNotReceived = groupRecord.reinitialized && groupRecord.successorStatus == .notReceived
            if !reinitSuccessorNotReceived { reinitDismissError = nil }
        }
        if case .some(let delivery) = delivery {
            refusedRelays = delivery?.refusedRelays ?? []
        }
        if let parked {
            syncParked = parked
            if !parked { syncRetryError = nil }
        }
        setAsideReason = setAside
        if setAside == nil { repairError = nil }
        switch recovery {
        case .success(let next):
            guard next.groupIdHex == groupID else { return }
            status = next
            errorMessage = nil
        case .failure:
            // Keep an existing offer for inspection, but let MDK revalidate every decision.
            errorMessage = setAside == nil ? L10n.string("Couldn’t check group recovery. Try again.") : nil
        }
    }

    /// Asks MDK to load a chat it set aside again. It validates the chat as
    /// always and deletes nothing. Returns whether the chat is live again.
    func repair(using appState: AppState, groupID: String) async -> Bool {
        guard !isRepairing, setAsideReason != nil, matches(appState), let accountRef else { return false }
        let context = generation
        isRepairing = true
        repairError = nil
        readTicket = UUID()
        defer { if generation == context { isRepairing = false } }
        var repaired = false
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            repaired = try await calls.repair(lease.client, accountRef, groupID)
        } catch {
            // The status read below says whether the chat is still set aside.
        }
        guard generation == context, matches(appState) else { return false }
        if !repaired {
            repairError = L10n.string("The repair didn’t work. New messages are still being kept.")
        }
        await refresh(using: appState, groupID: groupID)
        return repaired && generation == context && matches(appState)
    }

    /// Grants MDK one more sync attempt for a parked chat, then re-reads.
    func retrySync(using appState: AppState, groupID: String) async {
        guard !isRetryingSync, matches(appState), let accountRef else { return }
        let context = generation
        isRetryingSync = true
        syncRetryError = nil
        readTicket = UUID()
        defer { if generation == context { isRetryingSync = false } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            _ = try await lease.client.retryGroupConvergence(accountRef: accountRef, groupIdHex: groupID)
        } catch {
            guard generation == context, matches(appState) else { return }
            syncRetryError = UserFacingError.message(
                for: error, fallbackMessage: L10n.string("Couldn’t retry syncing. Try again.")
            )
        }
        guard generation == context, matches(appState) else { return }
        await refresh(using: appState, groupID: groupID)
    }

    /// Dismisses the group's relay refusals for good; MDK then allows group changes again.
    func dismissRefusal(using appState: AppState, groupID: String) async {
        guard !isDismissingRefusal, matches(appState), let accountRef else { return }
        let context = generation
        isDismissingRefusal = true
        refusalDismissError = nil
        readTicket = UUID()
        defer { if generation == context { isDismissingRefusal = false } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            _ = try await lease.client.acknowledgeGroupChangeAdvisory(
                .commitUndelivered, accountRef: accountRef, groupIdHex: groupID)
        } catch {
            guard generation == context, matches(appState) else { return }
            refusalDismissError = UserFacingError.message(
                for: error, fallbackMessage: L10n.string("Couldn’t dismiss this warning. Try again.")
            )
            return
        }
        guard generation == context, matches(appState) else { return }
        await refresh(using: appState, groupID: groupID)
    }

    /// Dismisses MDK's "successor group not received" notice; the chat stays read-only history.
    func dismissReinitSuccessorNotice(using appState: AppState, groupID: String) async {
        guard !isDismissingReinitNotice, matches(appState), let accountRef else { return }
        let context = generation
        isDismissingReinitNotice = true
        reinitDismissError = nil
        readTicket = UUID()
        defer { if generation == context { isDismissingReinitNotice = false } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            try await lease.client.dismissReinitSuccessorNotice(accountRef: accountRef, groupIdHex: groupID)
        } catch {
            guard generation == context, matches(appState) else { return }
            reinitDismissError = UserFacingError.message(
                for: error, fallbackMessage: L10n.string("Couldn’t dismiss this notice. Try again.")
            )
            return
        }
        guard generation == context, matches(appState) else { return }
        await refresh(using: appState, groupID: groupID)
    }

    func decide(_ offer: GroupRejoinInvitationFfi, confirm: Bool, using appState: AppState) async -> Bool {
        guard !isBusy, matches(appState), let accountRef,
              let status, Self.containsDisplayedOffer(offer, in: status) else { return false }
        let context = generation
        isBusy = true
        readTicket = UUID()
        errorMessage = nil
        defer { if generation == context { isBusy = false } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            if confirm {
                let next = try await lease.client.confirmGroupRejoin(accountRef: accountRef, offer: offer)
                guard generation == context, matches(appState) else { return false }
                readTicket = UUID()
                self.status = next
            } else {
                try await lease.client.declineGroupRejoin(accountRef: accountRef, welcomeIdHex: offer.welcomeIdHex)
                guard generation == context, matches(appState) else { return false }
                readTicket = UUID()
                self.status?.rejoinInvitations.removeAll { $0.welcomeIdHex == offer.welcomeIdHex }
            }
            return true
        } catch {
            guard generation == context, matches(appState) else { return false }
            await refresh(using: appState, groupID: status.groupIdHex)
            guard generation == context, matches(appState) else { return false }
            errorMessage = L10n.string("Couldn’t apply this invitation. Review the latest offer and try again.")
            return false
        }
    }

    private func matches(_ appState: AppState) -> Bool {
        appState.canUseRuntimeForForegroundWork && appState.activeAccountRef == accountRef
            && appState.runtimeGeneration == runtimeGeneration
    }

    /// Whether the recovery area currently has anything to show.
    var hasContent: Bool {
        setAsideReason != nil || Self.hasContent(
            status: status,
            errorMessage: errorMessage,
            syncParked: syncParked,
            hasCommitRefusal: !refusedRelays.isEmpty,
            reinitSuccessorNotReceived: reinitSuccessorNotReceived
        )
    }

    /// Whether the recovery area has anything to show, so it takes no space otherwise.
    static func hasContent(
        status: GroupRecoveryStatusFfi?,
        errorMessage: String?,
        syncParked: Bool,
        hasCommitRefusal: Bool,
        reinitSuccessorNotReceived: Bool = false
    ) -> Bool {
        guard errorMessage == nil, !syncParked, !hasCommitRefusal, !reinitSuccessorNotReceived else { return true }
        guard let status else { return false }
        return !status.rejoinInvitations.isEmpty || status.automaticRecoveryFailed || status.historyMayBeIncomplete
            || status.pendingReinvites > 0 || status.failedReinvites > 0
    }

    static func containsDisplayedOffer(_ offer: GroupRejoinInvitationFfi, in status: GroupRecoveryStatusFfi) -> Bool {
        status.rejoinInvitations.contains {
            $0.welcomeIdHex == offer.welcomeIdHex && $0.localStateToken == offer.localStateToken
                && $0.welcomerAccountIdHex == offer.welcomerAccountIdHex && $0.epoch == offer.epoch
        }
    }
}
