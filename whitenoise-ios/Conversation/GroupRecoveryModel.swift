import Foundation
import MarmotKit

/// The MDK calls behind a chat's recovery status, and behind the repair of a
/// chat MDK set aside because it couldn't load it.
nonisolated struct GroupRecoveryCalls: Sendable {
    var status: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi
    var setAsideChats: @MainActor (MarmotClient, _ accountRef: String) async throws -> [AppQuarantinedGroupFfi]
    var repair: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool
    var requestSiblingResync: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi

    init(
        status: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi,
        setAsideChats: @escaping @MainActor (MarmotClient, _ accountRef: String) async throws -> [AppQuarantinedGroupFfi],
        repair: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool,
        requestSiblingResync: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi = {
            try await $0.requestSiblingChatResync(accountRef: $1, groupIdHex: $2)
        }
    ) {
        self.status = status
        self.setAsideChats = setAsideChats
        self.repair = repair
        self.requestSiblingResync = requestSiblingResync
    }

    static let live = GroupRecoveryCalls(
        status: { try await $0.groupRecoveryStatus(accountRef: $1, groupIdHex: $2) },
        setAsideChats: { try await $0.quarantinedGroups(accountRef: $1) },
        repair: { try await $0.retryHydrateQuarantinedGroup(accountRef: $1, groupIdHex: $2) },
        requestSiblingResync: { try await $0.requestSiblingChatResync(accountRef: $1, groupIdHex: $2) }
    )
}

/// Maps MDK's sibling chat repair states and refusal codes to plain user copy
/// in one place (marmot-protocol/mdk#5252 may add states or consent steps later).
nonisolated enum SiblingChatRecoveryPresentation {
    enum Tone: Equatable, Sendable {
        case inProgress
        case success
        case neutral
        case warning
    }

    struct Display: Equatable, Sendable {
        let title: String
        let message: String
        let missingOwnMessagesNote: String?
        let tone: Tone
        let leadsToRejoinConfirmation: Bool

        var isInProgress: Bool { tone == .inProgress }

        /// Keep finished success/neutral states out of the permanent conversation
        /// top banner unless there is a missing-messages note to surface.
        var showsInConversationBanner: Bool {
            isInProgress || tone == .warning || missingOwnMessagesNote != nil
        }
    }

    struct Content: Equatable, Sendable {
        let title: String
        let message: String
        let missingOwnMessagesNote: String?
        let isError: Bool
        let tone: Tone

        var isInProgress: Bool { !isError && tone == .inProgress }
    }

    /// Resolves what the recovery banner/section shows from live status, an
    /// active request and a failed start. In-flight requests take precedence
    /// over a prior terminal result, and missing-message warnings stay visible
    /// regardless of errors or retries.
    static func content(
        status: SiblingChatRecoveryStatusFfi?,
        isRequesting: Bool,
        error: String?
    ) -> Content? {
        let display = status.map(Self.display(for:))
        let missingNote = display?.missingOwnMessagesNote
        if isRequesting {
            return Content(
                title: L10n.string("Checking your other devices…"),
                message: L10n.string("Asking your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works."),
                missingOwnMessagesNote: missingNote,
                isError: false,
                tone: .inProgress
            )
        }
        if let error {
            return Content(
                title: L10n.string("Couldn’t start chat repair"),
                message: error,
                missingOwnMessagesNote: missingNote,
                isError: true,
                tone: .warning
            )
        }
        guard let display else { return nil }
        return Content(
            title: display.title,
            message: display.message,
            missingOwnMessagesNote: missingNote,
            isError: false,
            tone: display.tone
        )
    }

    static var actionTitle: String { L10n.string("Repair from Another Device") }
    static var confirmationTitle: String { L10n.string("Repair from Another Device?") }
    static var confirmationMessage: String {
        L10n.string("This asks your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works. Your message history stays on this device.")
    }

    /// Offered only for ordinary chats (never device groups) and only when the
    /// active profile can link another device.
    static func canOfferRepair(
        group: AppGroupRecordFfi,
        account: AccountSummaryFfi?,
        deviceLinksAvailable: Bool
    ) -> Bool {
        guard let account,
              !account.signedOut,
              !account.unlinked,
              account.localSigning || account.externalSigning,
              deviceLinksAvailable else { return false }
        guard !group.pendingConfirmation,
              !group.disbanded,
              !group.disbanding,
              !group.reinitialized else { return false }
        return group.selfMembership == .member || group.unrecoverable
    }

    static func display(for status: SiblingChatRecoveryStatusFfi) -> Display {
        let missingNote: String? = status.confirmedMissingOwnMessageIds.isEmpty
            ? nil
            : L10n.string("Some of your messages may not have reached others. They stay on this device and won’t be sent again.")
        if status.state == .failed, status.requiresAdminResync {
            return Display(
                title: L10n.string("Admin help needed"),
                message: L10n.string("An admin needs to re-add this device to repair this chat."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: false
            )
        }
        switch status.state {
        case .probing:
            return Display(
                title: L10n.string("Checking your other devices…"),
                message: L10n.string("Asking your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works."),
                missingOwnMessagesNote: missingNote,
                tone: .inProgress,
                leadsToRejoinConfirmation: false
            )
        case .awaitingGrantConfirmation:
            return Display(
                title: L10n.string("Confirmation needed to repair"),
                message: L10n.string("Another linked device offered a working copy of this chat. Confirm before replacing this device’s chat state."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: false
            )
        case .granted:
            return Display(
                title: L10n.string("Repairing from another device…"),
                message: L10n.string("Another linked device is sending a working copy of this chat. Keep White Noise open while it finishes."),
                missingOwnMessagesNote: missingNote,
                tone: .inProgress,
                leadsToRejoinConfirmation: false
            )
        case .awaitingConfirmation:
            return Display(
                title: L10n.string("Ready to finish repair"),
                message: L10n.string("Another linked device sent a working copy of this chat. Review the rejoin invitation to finish repairing it."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: true
            )
        case .healed:
            return Display(
                title: L10n.string("Chat repaired"),
                message: L10n.string("This chat was repaired from another device. Your message history stays on this device."),
                missingOwnMessagesNote: missingNote,
                tone: .success,
                leadsToRejoinConfirmation: false
            )
        case .alreadyConverged:
            return Display(
                title: L10n.string("Chat is already up to date"),
                message: L10n.string("This device already matches your other linked devices."),
                missingOwnMessagesNote: missingNote,
                tone: .neutral,
                leadsToRejoinConfirmation: false
            )
        case .requiresAdminResync:
            return Display(
                title: L10n.string("Admin help needed"),
                message: L10n.string("An admin needs to re-add this device to repair this chat."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: false
            )
        case .noHealthySibling:
            return Display(
                title: L10n.string("No working copy found"),
                message: L10n.string("Open the chat on another linked device where it works and try again."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: false
            )
        case .fallbackNip59:
            return Display(
                title: L10n.string("Waiting for another device…"),
                message: L10n.string("Asking your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works."),
                missingOwnMessagesNote: missingNote,
                tone: .inProgress,
                leadsToRejoinConfirmation: false
            )
        case .cancelled:
            return Display(
                title: L10n.string("Chat repair cancelled"),
                message: L10n.string("Chat repair was cancelled. Your local copy of this chat wasn’t changed."),
                missingOwnMessagesNote: missingNote,
                tone: .neutral,
                leadsToRejoinConfirmation: false
            )
        case .failed:
            return Display(
                title: L10n.string("Repair didn’t finish"),
                message: L10n.string("Couldn’t repair this chat from another device. Open the chat on another device where it works and try again."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToRejoinConfirmation: false
            )
        }
    }

    static func errorMessage(for error: Error) -> String {
        if let refusal = DeviceGroupRefusal(error: error) {
            return refusal.message
        }
        return UserFacingError.message(
            for: error,
            fallbackMessage: L10n.string("Couldn’t start chat repair. Try again.")
        )
    }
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
    /// Tracks an explicit "Repair from Another Device" request in flight.
    private(set) var isRequestingSiblingResync = false
    private(set) var siblingResyncError: String?
    private(set) var showedSiblingRepairThisSession = false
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
        isRequestingSiblingResync = false
        siblingResyncError = nil
        showedSiblingRepairThisSession = false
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
            if next.siblingRecovery != nil {
                siblingResyncError = nil
            }
        case .failure:
            // Keep an existing offer for inspection, but let MDK revalidate every decision.
            errorMessage = setAside == nil ? L10n.string("Couldn’t check group recovery. Try again.") : nil
        }
    }

    /// Asks MDK to request a working copy of this chat from another linked device.
    /// One request per tap; account switches, runtime restarts and late replies are dropped.
    @discardableResult
    func requestSiblingResync(using appState: AppState, groupID: String) async -> Bool {
        guard !isRequestingSiblingResync, appState.canUseRuntimeForForegroundWork,
              let account = appState.activeAccountRef else { return false }
        if accountRef != account || runtimeGeneration != appState.runtimeGeneration {
            invalidate()
            accountRef = account
            runtimeGeneration = appState.runtimeGeneration
        }
        let context = generation
        let ticket = UUID()
        isRequestingSiblingResync = true
        siblingResyncError = nil
        readTicket = ticket
        defer { if generation == context { isRequestingSiblingResync = false } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            let next = try await calls.requestSiblingResync(lease.client, account, groupID)
            guard !Task.isCancelled, generation == context, matches(appState) else { return false }
            guard next.groupIdHex == groupID else { return false }
            showedSiblingRepairThisSession = true
            if readTicket == ticket {
                readTicket = UUID()
                status = next
                errorMessage = nil
                return true
            }
            // A refresh overlapped while this request was suspended; re-read
            // authoritatively instead of letting the earlier response win.
            await refresh(using: appState, groupID: groupID)
            return !Task.isCancelled && generation == context && matches(appState)
        } catch {
            guard !Task.isCancelled, generation == context, matches(appState) else { return false }
            siblingResyncError = SiblingChatRecoveryPresentation.errorMessage(for: error)
            return false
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

    /// Whether the conversation's top recovery banner should render sibling repair state.
    var showsSiblingRecoveryBanner: Bool {
        if isRequestingSiblingResync || siblingResyncError != nil { return true }
        guard let sibling = status?.siblingRecovery else { return false }
        return showedSiblingRepairThisSession
            || SiblingChatRecoveryPresentation.display(for: sibling).showsInConversationBanner
    }

    /// Whether the recovery area currently has anything to show.
    var hasContent: Bool {
        setAsideReason != nil || showsSiblingRecoveryBanner || Self.hasContent(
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
        let hasSiblingBanner = status.siblingRecovery.map {
            SiblingChatRecoveryPresentation.display(for: $0).showsInConversationBanner
        } ?? false
        return !status.rejoinInvitations.isEmpty || status.automaticRecoveryFailed || status.historyMayBeIncomplete
            || status.pendingReinvites > 0 || status.failedReinvites > 0 || hasSiblingBanner
    }

    static func containsDisplayedOffer(_ offer: GroupRejoinInvitationFfi, in status: GroupRecoveryStatusFfi) -> Bool {
        status.rejoinInvitations.contains {
            $0.welcomeIdHex == offer.welcomeIdHex && $0.localStateToken == offer.localStateToken
                && $0.welcomerAccountIdHex == offer.welcomerAccountIdHex && $0.epoch == offer.epoch
        }
    }
}
