import Foundation
import MarmotKit

/// The MDK calls behind a chat's recovery status, and behind the repair of a
/// chat MDK set aside because it couldn't load it.
nonisolated struct GroupRecoveryCalls: Sendable {
    var status: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi
    var setAsideChats: @MainActor (MarmotClient, _ accountRef: String) async throws -> [AppQuarantinedGroupFfi]
    var repair: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool
    var requestSiblingResync: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi
    var confirmSiblingResync: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi
    var cancelSiblingResync: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi

    init(
        status: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi,
        setAsideChats: @escaping @MainActor (MarmotClient, _ accountRef: String) async throws -> [AppQuarantinedGroupFfi],
        repair: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool,
        requestSiblingResync: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi = {
            try await $0.requestSiblingChatResync(accountRef: $1, groupIdHex: $2)
        },
        confirmSiblingResync: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi = {
            try await $0.confirmSiblingChatResync(accountRef: $1, groupIdHex: $2)
        },
        cancelSiblingResync: @escaping @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> GroupRecoveryStatusFfi = {
            try await $0.cancelSiblingChatResync(accountRef: $1, groupIdHex: $2)
        }
    ) {
        self.status = status
        self.setAsideChats = setAsideChats
        self.repair = repair
        self.requestSiblingResync = requestSiblingResync
        self.confirmSiblingResync = confirmSiblingResync
        self.cancelSiblingResync = cancelSiblingResync
    }

    static let live = GroupRecoveryCalls(
        status: { try await $0.groupRecoveryStatus(accountRef: $1, groupIdHex: $2) },
        setAsideChats: { try await $0.quarantinedGroups(accountRef: $1) },
        repair: { try await $0.retryHydrateQuarantinedGroup(accountRef: $1, groupIdHex: $2) },
        requestSiblingResync: { try await $0.requestSiblingChatResync(accountRef: $1, groupIdHex: $2) },
        confirmSiblingResync: { try await $0.confirmSiblingChatResync(accountRef: $1, groupIdHex: $2) },
        cancelSiblingResync: { try await $0.cancelSiblingChatResync(accountRef: $1, groupIdHex: $2) }
    )
}

/// Maps MDK's sibling chat repair states and refusal codes to plain user copy
/// in one place.
nonisolated enum SiblingChatRecoveryPresentation {
    enum Action: Equatable, Sendable {
        case requesting
        case confirming
        case cancelling
    }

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
        let leadsToGrantConfirmation: Bool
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
    /// active action and a failed action. In-flight actions take precedence
    /// over a prior terminal result, and delivery warnings stay visible
    /// regardless of errors or retries.
    static func content(
        status: SiblingChatRecoveryStatusFfi?,
        activeAction: Action? = nil,
        error: String?,
        errorAction: Action? = nil
    ) -> Content? {
        let display = status.map(Self.display(for:))
        let missingNote = display?.missingOwnMessagesNote
        switch activeAction {
        case .requesting:
            return Content(
                title: L10n.string("Checking your other devices…"),
                message: L10n.string("Asking your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works."),
                missingOwnMessagesNote: missingNote,
                isError: false,
                tone: .inProgress
            )
        case .confirming:
            return Content(
                title: L10n.string("Confirming chat repair…"),
                message: L10n.string("Authorizing another linked device to send a working copy of this chat. Keep White Noise open while it finishes."),
                missingOwnMessagesNote: missingNote,
                isError: false,
                tone: .inProgress
            )
        case .cancelling:
            return Content(
                title: L10n.string("Cancelling chat repair…"),
                message: L10n.string("Keeping this device’s local copy of this chat."),
                missingOwnMessagesNote: missingNote,
                isError: false,
                tone: .inProgress
            )
        case nil:
            break
        }
        if let error {
            let title: String = switch errorAction {
            case .confirming:
                L10n.string("Couldn’t confirm chat repair")
            case .cancelling:
                L10n.string("Couldn’t cancel chat repair")
            case .requesting, nil:
                L10n.string("Couldn’t start chat repair")
            }
            return Content(
                title: title,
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
    static var confirmActionTitle: String { L10n.string("Confirm Repair") }
    static var cancelActionTitle: String { L10n.string("Cancel Repair") }
    static var grantConfirmationTitle: String { L10n.string("Confirm Chat Repair?") }

    static func grantConfirmationMessage(deliveryUnverified: Bool) -> String {
        if deliveryUnverified {
            return L10n.string("Confirming lets another linked device replace this device’s chat state. Some messages you sent from this device couldn’t be verified on your other devices. Your saved message history stays on this device.")
        }
        return L10n.string("Confirming lets another linked device replace this device’s chat state. Your saved message history stays on this device.")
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
        let missingNote: String? = if !status.confirmedMissingOwnMessageIds.isEmpty {
            L10n.string("Some of your messages may not have reached others. They stay on this device and won’t be sent again.")
        } else if status.deliveryUnverified && status.state != .cancelled {
            L10n.string("Some messages you sent from this device couldn’t be verified on your other devices. They stay on this device and won’t be sent again.")
        } else {
            nil
        }
        if status.state == .failed, status.requiresAdminResync {
            return Display(
                title: L10n.string("Admin help needed"),
                message: L10n.string("An admin needs to re-add this device to repair this chat."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: false,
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
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .awaitingGrantConfirmation:
            return Display(
                title: L10n.string("Confirmation needed to repair"),
                message: L10n.string("Another linked device offered a working copy of this chat. Confirm before replacing this device’s chat state."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: true,
                leadsToRejoinConfirmation: false
            )
        case .granted:
            return Display(
                title: L10n.string("Repairing from another device…"),
                message: L10n.string("Another linked device is sending a working copy of this chat. Keep White Noise open while it finishes."),
                missingOwnMessagesNote: missingNote,
                tone: .inProgress,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .awaitingConfirmation:
            return Display(
                title: L10n.string("Ready to finish repair"),
                message: L10n.string("Another linked device sent a working copy of this chat. Review the rejoin invitation to finish repairing it."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: true
            )
        case .healed:
            return Display(
                title: L10n.string("Chat repaired"),
                message: L10n.string("This chat was repaired from another device. Your message history stays on this device."),
                missingOwnMessagesNote: missingNote,
                tone: .success,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .alreadyConverged:
            return Display(
                title: L10n.string("Chat is already up to date"),
                message: L10n.string("This device already matches your other linked devices."),
                missingOwnMessagesNote: missingNote,
                tone: .neutral,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .requiresAdminResync:
            return Display(
                title: L10n.string("Admin help needed"),
                message: L10n.string("An admin needs to re-add this device to repair this chat."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .noHealthySibling:
            return Display(
                title: L10n.string("No working copy found"),
                message: L10n.string("Open the chat on another linked device where it works and try again."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .fallbackNip59:
            return Display(
                title: L10n.string("Waiting for another device…"),
                message: L10n.string("Asking your other linked devices for a working copy of this chat. Keep White Noise open on one where the chat works."),
                missingOwnMessagesNote: missingNote,
                tone: .inProgress,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .cancelled:
            return Display(
                title: L10n.string("Chat repair cancelled"),
                message: L10n.string("Chat repair was cancelled. Your local copy of this chat wasn’t changed."),
                missingOwnMessagesNote: missingNote,
                tone: .neutral,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        case .failed:
            return Display(
                title: L10n.string("Repair didn’t finish"),
                message: L10n.string("Couldn’t repair this chat from another device. Open the chat on another device where it works and try again."),
                missingOwnMessagesNote: missingNote,
                tone: .warning,
                leadsToGrantConfirmation: false,
                leadsToRejoinConfirmation: false
            )
        }
    }

    static func errorMessage(for error: Error, action: Action = .requesting) -> String {
        if let refusal = DeviceGroupRefusal(error: error) {
            return refusal.message
        }
        let fallback: String = switch action {
        case .confirming:
            L10n.string("Couldn’t confirm chat repair. Try again.")
        case .cancelling:
            L10n.string("Couldn’t cancel chat repair. Try again.")
        case .requesting:
            L10n.string("Couldn’t start chat repair. Try again.")
        }
        return UserFacingError.message(for: error, fallbackMessage: fallback)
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
    /// Tracks an explicit sibling chat repair action in flight.
    private(set) var activeSiblingResyncAction: SiblingChatRecoveryPresentation.Action?
    var isRequestingSiblingResync: Bool { activeSiblingResyncAction == .requesting }
    var isSiblingResyncBusy: Bool { activeSiblingResyncAction != nil }
    private(set) var siblingResyncError: String?
    private(set) var siblingResyncErrorAction: SiblingChatRecoveryPresentation.Action?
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
        activeSiblingResyncAction = nil
        siblingResyncError = nil
        siblingResyncErrorAction = nil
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
                siblingResyncErrorAction = nil
            }
        case .failure:
            // Keep an existing offer for inspection, but let MDK revalidate every decision.
            errorMessage = setAside == nil ? L10n.string("Couldn’t check group recovery. Try again.") : nil
        }
    }

    /// Asks MDK to request a working copy of this chat from another linked device.
    /// One action at a time; account switches, runtime restarts and late replies are dropped.
    @discardableResult
    func requestSiblingResync(using appState: AppState, groupID: String) async -> Bool {
        guard !isSiblingResyncBusy, appState.canUseRuntimeForForegroundWork,
              let account = appState.activeAccountRef else { return false }
        if accountRef != account || runtimeGeneration != appState.runtimeGeneration {
            invalidate()
            accountRef = account
            runtimeGeneration = appState.runtimeGeneration
        }
        return await runSiblingResyncAction(
            .requesting,
            account: account,
            groupID: groupID,
            using: appState,
            refreshOnFailure: false
        ) { client, account, groupID in
            try await self.calls.requestSiblingResync(client, account, groupID)
        }
    }

    /// Confirms a pending pre-grant sibling chat repair offer (`awaitingGrantConfirmation`)
    /// displayed for the active profile and runtime generation.
    @discardableResult
    func confirmSiblingResync(using appState: AppState, groupID: String) async -> Bool {
        guard !isSiblingResyncBusy, matches(appState), let accountRef,
              status?.groupIdHex == groupID,
              status?.siblingRecovery?.state == .awaitingGrantConfirmation else { return false }
        return await runSiblingResyncAction(
            .confirming,
            account: accountRef,
            groupID: groupID,
            using: appState,
            refreshOnFailure: true
        ) { client, account, groupID in
            try await self.calls.confirmSiblingResync(client, account, groupID)
        }
    }

    /// Cancels an active sibling chat repair episode without discarding the local chat copy.
    @discardableResult
    func cancelSiblingResync(using appState: AppState, groupID: String) async -> Bool {
        guard !isSiblingResyncBusy, matches(appState), let accountRef,
              status?.groupIdHex == groupID,
              status?.siblingRecovery != nil else { return false }
        return await runSiblingResyncAction(
            .cancelling,
            account: accountRef,
            groupID: groupID,
            using: appState,
            refreshOnFailure: true
        ) { client, account, groupID in
            try await self.calls.cancelSiblingResync(client, account, groupID)
        }
    }

    private func runSiblingResyncAction(
        _ action: SiblingChatRecoveryPresentation.Action,
        account: String,
        groupID: String,
        using appState: AppState,
        refreshOnFailure: Bool,
        operation: @MainActor (MarmotClient, String, String) async throws -> GroupRecoveryStatusFfi
    ) async -> Bool {
        let context = generation
        let ticket = UUID()
        activeSiblingResyncAction = action
        siblingResyncError = nil
        siblingResyncErrorAction = nil
        readTicket = ticket
        defer { if generation == context { activeSiblingResyncAction = nil } }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            let next = try await operation(lease.client, account, groupID)
            guard !Task.isCancelled, generation == context, matches(appState) else { return false }
            guard next.groupIdHex == groupID else { return false }
            showedSiblingRepairThisSession = action != .cancelling
            if readTicket == ticket {
                readTicket = UUID()
                status = next
                errorMessage = nil
                return true
            }
            // A refresh overlapped while this action was suspended; re-read
            // authoritatively instead of letting the earlier response win.
            await refresh(using: appState, groupID: groupID)
            return !Task.isCancelled && generation == context && matches(appState)
        } catch {
            guard !Task.isCancelled, generation == context, matches(appState) else { return false }
            let message = SiblingChatRecoveryPresentation.errorMessage(for: error, action: action)
            if refreshOnFailure {
                await refresh(using: appState, groupID: groupID)
                guard !Task.isCancelled, generation == context, matches(appState) else { return false }
            }
            siblingResyncError = message
            siblingResyncErrorAction = action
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
        if isSiblingResyncBusy || siblingResyncError != nil { return true }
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
