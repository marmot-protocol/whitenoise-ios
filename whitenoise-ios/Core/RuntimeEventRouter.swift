import Combine
import Foundation
import MarmotKit
import Observation

/// What `RuntimeEventRouter` needs from the app.
@MainActor
protocol RuntimeEventHost: AnyObject {
    /// The runtime whose events count now, or nil while there is none.
    var runtimeEventsGeneration: Int? { get }
    var client: MarmotClient? { get }
    var accounts: [AccountSummaryFfi] { get }
    var activeAccount: AccountSummaryFfi? { get }
    var visibleChat: VisibleChatRoute? { get }
    var toastState: ToastState { get }

    func currentMarmotClient() throws -> MarmotClient
    func contactsMayHaveChanged()
    func rescheduleRetentionSweep()
    /// For what follows an account: history notices, key alerts, relay health,
    /// linked devices and unlinking.
    func updateAccountStores(for event: MarmotEventFfi)
}

/// Takes MDK's runtime events to what they concern: the open chat, screens that
/// follow one, an account's stores, and notices for the user.
@MainActor
@Observable
final class RuntimeEventRouter {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    struct GroupRecoveryUpdate: Equatable {
        let accountID: String
        let groupID: String
        let id = UUID()
    }

    private(set) var groupRecoveryUpdate: GroupRecoveryUpdate?
    private(set) var groupMembershipUpdate: GroupRecoveryUpdate?
    private(set) var groupProjectionUpdate: GroupRecoveryUpdate?
    /// Visible attachment collections subscribe independently to off-window changes.
    let attachmentProjectionUpdates = PassthroughSubject<RuntimeProjectionUpdateFfi, Never>()
    let pollVotesInvalidation = PollVotesInvalidation()
    // Review is a separate destination; timeline visibility ends when it is pushed.
    @ObservationIgnored var moderationProjectionRoute: GroupRecoveryUpdate?
    // Chat/Group Info is also pushed over the conversation, ending timeline visibility.
    @ObservationIgnored var groupDetailsRecoveryRoute: GroupRecoveryUpdate?
    @ObservationIgnored private(set) var refusedIntentAnnouncements = RefusedIntentAnnouncements()
    @ObservationIgnored private var checkedRetainedUndeliveredChanges = false

    func resetForErasure() {
        checkedRetainedUndeliveredChanges = false
    }

    /// Runs until the runtime it started with is no longer the current one.
    func observe(host: RuntimeEventHost) async {
        guard let generation = host.runtimeEventsGeneration, let client = host.client else { return }
        let events = SubscriptionDriver.events(client.subscribeEvents())
        // A chat can fail to load while accounts open, before this subscription
        // exists, and events don't replay; MDK's quarantine list still has it.
        // Read it in this task (the stream buffers meanwhile), so the reads stop
        // with the runtime instead of overlapping its storage closure.
        for account in host.accounts where !account.signedOut {
            guard !Task.isCancelled, host.runtimeEventsGeneration == generation else { return }
            guard let groups = try? await client.quarantinedGroups(accountRef: account.accountIdHex) else { continue }
            for event in GroupChangeNotice.setAsideEvents(account: account, quarantined: groups) {
                handle(event, generation: generation, host: host)
            }
        }
        // One read per chat: run it beside live events so a launch burst can't
        // overflow the stream's buffer while it reads.
        let retainedScan = Task { await self.announceRetainedUndeliveredChange(client: client, generation: generation, host: host) }
        defer { retainedScan.cancel() }
        for await event in events {
            guard !Task.isCancelled, host.runtimeEventsGeneration == generation else { return }
            handle(event, generation: generation, host: host)
        }
    }

    /// Points the user to a chat that needs a repair. MDK also sets aside chats
    /// the user deleted, which leave nothing to open.
    func announceChatToRepair(accountID: String, groupID: String, generation: Int, host: RuntimeEventHost) async {
        guard let client = try? host.currentMarmotClient(),
              let row = try? await client.chatListRow(accountRef: accountID, groupIdHex: groupID),
              host.runtimeEventsGeneration == generation else { return }
        host.toastState.enqueue(GroupChangeNotice.repairToast(chatName: ContentSanitizer.groupName(row.groupName)),
                                accountID: accountID)
    }

    /// A change MDK gave up while no subscription was listening (before
    /// launch) only notifies once, so read MDK's retained records, once per
    /// launch, and raise the newest; once its toast is seen it is acknowledged,
    /// so the next launch raises the next one.
    private func announceRetainedUndeliveredChange(
        client: MarmotClient, generation: Int, host: RuntimeEventHost
    ) async {
        guard !checkedRetainedUndeliveredChanges else { return }
        var newest: (event: MarmotEventFfi, at: UInt64)?
        var readEverything = true
        for account in host.accounts where !account.signedOut {
            guard let rows = try? await client.chatList(accountRef: account.accountIdHex, includeArchived: true) else {
                readEverything = false
                continue
            }
            for row in rows {
                guard !Task.isCancelled, host.runtimeEventsGeneration == generation else { return }
                guard let records = try? await client.marmot.groupChangesNotDelivered(
                    accountRef: account.accountIdHex, groupIdHex: row.groupIdHex
                ) else {
                    readEverything = false
                    continue
                }
                guard let event = GroupChangeNotice.retainedNotDeliveredEvent(account: account, records: records),
                      let at = records.map(\.at).max(), newest.map({ at > $0.at }) ?? true else { continue }
                newest = (event, at)
            }
        }
        // An interrupted scan, or one with a failed read, runs again with the
        // next runtime; the newest is acknowledged once its toast has been seen.
        guard !Task.isCancelled, host.runtimeEventsGeneration == generation else { return }
        checkedRetainedUndeliveredChanges = readEverything
        if let newest { handle(newest.event, generation: generation, host: host) }
    }

    func handle(_ event: MarmotEventFfi, generation: Int, host: RuntimeEventHost) {
        guard host.runtimeEventsGeneration == generation else { return }
        if case .projectionUpdated(let update) = event {
            attachmentProjectionUpdates.send(update)
            if update.update.changes.contains(where: {
                if case .upsert(.messageDeleted, _) = $0 { true } else { false }
            }) {
                host.rescheduleRetentionSweep()
            }
        }
        pollVotesInvalidation.observe(event)
        if case .projectionUpdated(let update) = event,
           host.activeAccount?.accountIdHex == update.accountIdHex,
           moderationProjectionRoute?.accountID == update.accountIdHex,
           moderationProjectionRoute?.groupID == update.update.groupIdHex {
            groupProjectionUpdate = GroupRecoveryUpdate(accountID: update.accountIdHex, groupID: update.update.groupIdHex)
        }
        if case .groupJoined = event {
            host.contactsMayHaveChanged()
        }
        if case .groupStateUpdated(let accountID, let accountLabel, let groupID) = event {
            host.contactsMayHaveChanged()
            if host.activeAccount?.accountIdHex == accountID,
               host.visibleChat?.groupIdHex == groupID
                || (groupDetailsRecoveryRoute?.accountID == accountID && groupDetailsRecoveryRoute?.groupID == groupID) {
                groupRecoveryUpdate = GroupRecoveryUpdate(accountID: accountID, groupID: groupID)
            }
            host.rescheduleRetentionSweep()
            if let client = try? host.currentMarmotClient() {
                Task {
                    await ChatMuteStore.followReplacement(
                        accountIdHex: accountID, groupIdHex: groupID,
                        listRow: { try await client.chatListRow(accountRef: accountLabel, groupIdHex: groupID) },
                        group: { try await client.groupDetails(accountRef: accountLabel, groupIdHex: groupID).group }
                    )
                }
            }
        }
        // MDK applies device-local membership changes before delivering these
        // events and creates no system row. The group-record subscription can
        // deduplicate them, so the open conversation re-reads its snapshot
        // (membership) and recovery state directly.
        if case .groupEvent(let accountID, _, let groupID, let kind) = event,
           GroupEventPresentationPolicy.refreshesMembershipPresentation(kind) {
            host.contactsMayHaveChanged()
            if host.activeAccount?.accountIdHex == accountID,
               host.visibleChat?.groupIdHex == groupID {
                groupMembershipUpdate = GroupRecoveryUpdate(accountID: accountID, groupID: groupID)
            }
        }
        // The open chat offers the repair in its recovery area.
        if case .groupEvent(let accountID, _, let groupID, .groupHydrationQuarantined) = event,
           host.activeAccount?.accountIdHex == accountID,
           host.visibleChat?.groupIdHex == groupID
            || (groupDetailsRecoveryRoute?.accountID == accountID && groupDetailsRecoveryRoute?.groupID == groupID) {
            groupRecoveryUpdate = GroupRecoveryUpdate(accountID: accountID, groupID: groupID)
        }
        host.updateAccountStores(for: event)
        let noticeAccountID: String
        switch event {
        case .groupChangeSuperseded(let accountID, _, _, _, _, _, _):
            noticeAccountID = accountID
        case .groupEvent(let accountID, _, _, .queuedIntentRefused),
             .groupEvent(let accountID, _, _, .groupChangeNotDelivered),
             .groupEvent(let accountID, _, _, .groupHydrationQuarantined):
            noticeAccountID = accountID
        default:
            return
        }
        guard host.runtimeEventsGeneration == generation,
              host.accounts.contains(where: { $0.accountIdHex == noticeAccountID && !$0.signedOut }),
              let notice = GroupChangeNotice.toast(for: event),
              refusedIntentAnnouncements.admit(event) else { return }
        if case .groupEvent(let accountID, _, let groupID, .groupHydrationQuarantined(let reason)) = event,
           QuarantinedGroupPresentation.reason(reason).allowsRetry {
            Task { await announceChatToRepair(accountID: accountID, groupID: groupID, generation: generation, host: host) }
            return
        }
        // MDK keeps a given-up change until the user has seen it.
        guard case .groupEvent(let accountID, _, let groupID, .groupChangeNotDelivered(let commitID, _, _)) = event
        else {
            host.toastState.present(notice)
            return
        }
        host.toastState.enqueue(notice, accountID: accountID, groupID: groupID, commitID: commitID) { [weak host] in
            guard let client = try? host?.currentMarmotClient() else { return }
            Task {
                _ = try? await client.marmot.acknowledgeChangeNotDelivered(
                    accountRef: accountID, groupIdHex: groupID, commitIdHex: commitID
                )
            }
        }
    }
}

nonisolated enum GroupEventPresentationPolicy {
    /// Device-local membership changes (MDK 0.13): this copy was terminated or
    /// restored, or member-leave records were removed.
    static func refreshesMembershipPresentation(_ kind: GroupEventKindFfi) -> Bool {
        switch kind {
        case .localGroupCopyTerminated, .localGroupCopyRestored, .groupMemberLeavesRemoved:
            return true
        default:
            return false
        }
    }
}
