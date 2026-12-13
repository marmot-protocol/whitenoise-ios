import Foundation
import MarmotKit

@MainActor @Observable
final class GroupRecoveryModel {
    private(set) var status: GroupRecoveryStatusFfi?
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

    func invalidate() {
        generation = UUID()
        readTicket = UUID()
        status = nil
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
        do {
            recovery = .success(try await client.groupRecoveryStatus(accountRef: account, groupIdHex: groupID))
        } catch {
            recovery = .failure(error)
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
        switch recovery {
        case .success(let next):
            guard next.groupIdHex == groupID else { return }
            status = next
            errorMessage = nil
        case .failure:
            // Keep an existing offer for inspection, but let MDK revalidate every decision.
            errorMessage = L10n.string("Couldn’t check group recovery. Try again.")
        }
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
        Self.hasContent(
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
