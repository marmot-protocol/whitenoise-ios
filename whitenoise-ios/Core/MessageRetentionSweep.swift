import Foundation
import MarmotKit

/// Pure decisions for the foreground expiration sweep: which accounts and
/// groups to visit and whether a pass may touch the runtime at all.
nonisolated enum MessageRetentionSweepPolicy {

    static let sweepIntervalNanoseconds: UInt64 = 30_000_000_000
    static let minimumWakeGapNanoseconds: UInt64 = 5_000_000_000
    static let failureBackoffNanoseconds: UInt64 = 60_000_000_000
    static let idlePollIntervalNanoseconds: UInt64 = 30_000_000_000
    static let maxWakeIntervalNanoseconds: UInt64 = 30_000_000_000

    /// Computes the next wake delay from MDK's `nextRetentionSweepDue` results
    /// across accounts. Applies a minimum gap so deferred groups never busy-loop,
    /// backs off on prune failures, and caps the maximum wait.
    static func nextWakeNanoseconds(
        dueAtMsValues: [UInt64?],
        hadFailure: Bool,
        nowMs: UInt64
    ) -> UInt64 {
        if hadFailure {
            return failureBackoffNanoseconds
        }
        guard let earliestDueMs = dueAtMsValues.compactMap({ $0 }).min() else {
            return idlePollIntervalNanoseconds
        }
        guard earliestDueMs > nowMs else {
            return minimumWakeGapNanoseconds
        }
        let deltaMs = earliestDueMs - nowMs
        let deltaNs = deltaMs.multipliedReportingOverflow(by: 1_000_000)
        let rawNs = deltaNs.overflow ? maxWakeIntervalNanoseconds : deltaNs.partialValue
        return min(max(rawNs, minimumWakeGapNanoseconds), maxWakeIntervalNanoseconds)
    }

    /// A pass needs a live foreground runtime with an active account; the
    /// local-foreground gate already folds scene, suspension, and client state.
    static func canSweep(
        phase: AppState.Phase,
        canUseRuntimeForLocalForegroundWork: Bool
    ) -> Bool {
        phase == .ready && canUseRuntimeForLocalForegroundWork
    }

    static func sweepAccountRefs(from accounts: [AccountSummaryFfi]) -> [String] {
        accounts.filter { !$0.signedOut }.map(\.label)
    }

    static func sweepGroupIds(from groups: [AppGroupRecordFfi]) -> [String] {
        var seen = Set<String>()
        return groups
            .filter { $0.disappearingMessageSecs > 0 && seen.insert($0.groupIdHex).inserted }
            .map(\.groupIdHex)
    }
}

nonisolated enum MessageRetentionSweep {
    struct Outcome {
        var prunedGroupIds: Set<String> = []
        var prunedMessageCount: UInt64 = 0
        var requiresFullMediaPurge = false
        var hadFailure = false
    }

    /// One sweep pass delegates expiry eligibility to Marmot so unread-message,
    /// clock-skew, and bounded-scan deferrals stay engine-owned. MDK owns retained
    /// bytes; a media expiry also clears legacy host caches without scanning history.
    static func run(
        client: MarmotClient,
        groupsByAccountRef: [String: [AppGroupRecordFfi]],
        nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000)
    ) async -> Outcome {
        var outcome = Outcome()
        for accountRef in groupsByAccountRef.keys.sorted() {
            guard !Task.isCancelled else { break }
            guard !Task.isCancelled,
                  let report = try? await client.sweepExpiredRetention(
                    accountRef: accountRef,
                    nowMs: nowMs
                  )
            else { continue }
            for group in report.groups {
                if group.status == .failed { outcome.hadFailure = true }
                let ciphertextHashes = Set(group.mediaCiphertextSha256.map { $0.lowercased() })
                if group.prunedMessages > 0 || !ciphertextHashes.isEmpty {
                    outcome.prunedGroupIds.insert(group.groupIdHex)
                    outcome.prunedMessageCount &+= group.prunedMessages
                }
                if !ciphertextHashes.isEmpty { outcome.requiresFullMediaPurge = true }
            }
        }
        return outcome
    }

    /// The app's decrypted files are copies of attachments MDK stores. MDK
    /// records each one it lets go of, for example because its message or chat
    /// was deleted. By then nothing says which file it was, so all of them go,
    /// and the others are read from MDK again. Returns false if the files are
    /// still to be cleared.
    @concurrent
    static func followMediaRemovals(
        of accounts: [AccountSummaryFfi],
        purge: Bool = false,
        cachesDirectory: URL,
        read: @Sendable (_ accountRef: String, _ cursor: String?) async throws -> AttachmentBodyRemovalPageFfi
    ) async -> Bool {
        let known = MessageMediaCache.removalCursors(cachesDirectory: cachesDirectory)
        // Only what this pass has read is saved. A profile that is gone can't
        // come back that way, and one that couldn't be read starts over.
        var reached: [String: String] = [:]
        var purge = purge
        for account in accounts where !account.signedOut {
            var cursor = known[account.accountIdHex]
            var hasMore = true
            while hasMore, !Task.isCancelled, let page = try? await read(account.label, cursor) {
                purge = purge || page.resetRequired || !page.removals.isEmpty
                cursor = page.nextCursor
                reached[account.accountIdHex] = cursor
                hasMore = page.hasMore
            }
        }
        guard !Task.isCancelled else { return !purge }
        if purge {
            guard MessageMediaCache.purgeAllDecryptedMedia(cachesDirectory: cachesDirectory) else { return false }
        } else if reached == known {
            return true
        }
        guard !Task.isCancelled else { return true }
        MessageMediaCache.saveRemovalCursors(reached, cachesDirectory: cachesDirectory)
        return true
    }

    /// One-shot snapshot loading for background maintenance. The foreground
    /// sweeper retains its subscriptions separately across periodic passes.
    static func loadGroupSnapshots(
        client: MarmotClient,
        accountRefs: [String]
    ) async -> [String: [AppGroupRecordFfi]] {
        var groupsByAccountRef: [String: [AppGroupRecordFfi]] = [:]
        for accountRef in accountRefs {
            guard !Task.isCancelled else { break }
            guard let subscription = try? await client.subscribeChats(
                accountRef: accountRef,
                includeArchived: true
            ) else { continue }
            groupsByAccountRef[accountRef] = await client.chatsSubscriptionSnapshot(subscription)
        }
        return groupsByAccountRef
    }
}

/// Retains one live group subscription and folds its updates into the initial
/// one-shot snapshot. `ChatsSubscription.snapshot()` is consumed exactly once;
/// later sweep passes read this cache while the update task keeps it current.
@MainActor
private final class MessageRetentionGroupSubscription {
    private var groupsById: [String: AppGroupRecordFfi]
    private var updateTask: Task<Void, Never>?

    init(subscription: ChatsSubscription, initialGroups: [AppGroupRecordFfi]) {
        groupsById = Dictionary(
            initialGroups.map { ($0.groupIdHex, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        updateTask = Task { [weak self, subscription] in
            for await group in SubscriptionDriver.chats(subscription) {
                guard !Task.isCancelled else { return }
                self?.groupsById[group.groupIdHex] = group
            }
        }
    }

    deinit {
        updateTask?.cancel()
    }

    var groups: [AppGroupRecordFfi] {
        Array(groupsById.values)
    }

    func cancel() {
        updateTask?.cancel()
        updateTask = nil
    }
}

/// Owns the foreground expiration-sweep loop: one pass on start (foreground
/// resume / ready maintenance), then periodic passes while the runtime stays
/// available. Cancelled alongside the other foreground maintenance when the
/// app suspends.
@MainActor
final class MessageRetentionSweeper {
    /// Waits out the interval between sweep passes; throws when cancelled.
    typealias Sleep = @MainActor (_ nanoseconds: UInt64) async throws -> Void
    /// The production interval wait.
    nonisolated static let taskSleep: Sleep = { try await Task.sleep(nanoseconds: $0) }
    /// Reads a page of MDK's record of removed attachments.
    typealias ReadMediaRemovals = @Sendable (
        _ client: MarmotClient, _ accountRef: String, _ cursor: String?
    ) async throws -> AttachmentBodyRemovalPageFfi
    nonisolated static let liveMediaRemovals: ReadMediaRemovals = {
        try await $0.attachmentRemovals(accountRef: $1, cursor: $2)
    }

    private var sweepTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Error>?
    private var wakeRequested = false
    private var groupSubscriptionsByAccountRef: [String: MessageRetentionGroupSubscription] = [:]
    private var pendingFullMediaPurge = false
    private weak var appState: AppState?
    private let sleep: Sleep
    private let cachesDirectory: URL?
    private let readMediaRemovals: ReadMediaRemovals

    init(
        sleep: @escaping Sleep = MessageRetentionSweeper.taskSleep,
        cachesDirectory: URL? = MessageMediaCache.defaultCachesDirectory,
        readMediaRemovals: @escaping ReadMediaRemovals = MessageRetentionSweeper.liveMediaRemovals
    ) {
        self.sleep = sleep
        self.cachesDirectory = cachesDirectory
        self.readMediaRemovals = readMediaRemovals
    }

    deinit {
        sweepTask?.cancel()
    }

    func start(appState: AppState) {
        self.appState = appState
        guard appState.phase == .ready else { return }
        let previousTask = sweepTask
        previousTask?.cancel()
        cancelGroupSubscriptions()
        sweepTask = Task { [weak self] in
            // Drain the prior loop so two passes can never overlap.
            await previousTask?.value
            self?.cancelGroupSubscriptions()
            await self?.runSweepLoop()
        }
    }

    func cancelWithoutAwaiting() {
        sleepTask?.cancel()
        sleepTask = nil
        sweepTask?.cancel()
        cancelGroupSubscriptions()
    }

    func cancel() async {
        sleepTask?.cancel()
        sleepTask = nil
        let task = sweepTask
        sweepTask = nil
        task?.cancel()
        cancelGroupSubscriptions()
        await task?.value
        if sweepTask == nil {
            cancelGroupSubscriptions()
        }
    }

    /// Wakes a sleeping sweeper immediately so it re-queries
    /// `nextRetentionSweepDue` after a send, sync, retention change, read mark,
    /// or block-list change that may have introduced an earlier deadline, and
    /// clears the media of a deleted message. During a pass it asks for another.
    func reschedule() {
        wakeRequested = true
        sleepTask?.cancel()
    }

    private func runSweepLoop() async {
        while !Task.isCancelled {
            wakeRequested = false
            let wakeDelay = await sweepOnce()
            guard !Task.isCancelled else { return }
            if wakeRequested { continue }
            let waiter = Task { [sleep] in
                try await sleep(wakeDelay)
            }
            sleepTask = waiter
            do {
                try await waiter.value
            } catch {
                sleepTask = nil
                // Outer task cancellation ends the loop; cancelling only `sleepTask`
                // via `reschedule()` wakes the loop immediately to re-check deadlines.
                if Task.isCancelled { return }
                continue
            }
            sleepTask = nil
        }
    }

    private func sweepOnce() async -> UInt64 {
        guard let appState,
              MessageRetentionSweepPolicy.canSweep(
                phase: appState.phase,
                canUseRuntimeForLocalForegroundWork: appState.canUseRuntimeForLocalForegroundWork
              ),
              let client = try? appState.currentMarmotClient()
        else { return MessageRetentionSweepPolicy.sweepIntervalNanoseconds }
        let accountRefs = MessageRetentionSweepPolicy.sweepAccountRefs(from: appState.accounts)
        guard !accountRefs.isEmpty else { return MessageRetentionSweepPolicy.idlePollIntervalNanoseconds }
        let groupsByAccountRef = await groupSnapshots(client: client, accountRefs: accountRefs)
        let outcome = await MessageRetentionSweep.run(
            client: client,
            groupsByAccountRef: groupsByAccountRef
        )
        if let cachesDirectory {
            pendingFullMediaPurge = await !MessageRetentionSweep.followMediaRemovals(
                of: appState.accounts,
                purge: pendingFullMediaPurge || outcome.requiresFullMediaPurge,
                cachesDirectory: cachesDirectory,
                read: { [readMediaRemovals] in try await readMediaRemovals(client, $0, $1) }
            )
        }
        if !Task.isCancelled, !outcome.prunedGroupIds.isEmpty {
            appState.noteRetentionSweepCompleted(prunedGroupIds: outcome.prunedGroupIds)
        }
        return await nextWakeDelay(client: client, accountRefs: accountRefs, hadFailure: outcome.hadFailure)
    }

    private func nextWakeDelay(
        client: MarmotClient,
        accountRefs: [String],
        hadFailure: Bool
    ) async -> UInt64 {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        var dueValues: [UInt64?] = []
        var anySucceeded = false
        for accountRef in accountRefs {
            guard !Task.isCancelled else { break }
            if let due = try? await client.nextRetentionSweepDue(accountRef: accountRef, nowMs: nowMs) {
                anySucceeded = true
                dueValues.append(due.dueAtMs)
            }
        }
        guard anySucceeded else {
            return MessageRetentionSweepPolicy.sweepIntervalNanoseconds
        }
        return MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: dueValues,
            hadFailure: hadFailure,
            nowMs: nowMs
        )
    }

    private func groupSnapshots(
        client: MarmotClient,
        accountRefs: [String]
    ) async -> [String: [AppGroupRecordFfi]] {
        let currentAccounts = Set(accountRefs)
        let removedAccountRefs = groupSubscriptionsByAccountRef.keys.filter {
            !currentAccounts.contains($0)
        }
        for accountRef in removedAccountRefs {
            groupSubscriptionsByAccountRef.removeValue(forKey: accountRef)?.cancel()
        }

        var groupsByAccountRef: [String: [AppGroupRecordFfi]] = [:]
        for accountRef in accountRefs {
            guard !Task.isCancelled else { break }
            let state: MessageRetentionGroupSubscription
            if let existing = groupSubscriptionsByAccountRef[accountRef] {
                state = existing
            } else {
                guard let created = try? await client.subscribeChats(
                    accountRef: accountRef,
                    includeArchived: true
                ) else { continue }
                let initialGroups = await client.chatsSubscriptionSnapshot(created)
                guard !Task.isCancelled else { break }
                let createdState = MessageRetentionGroupSubscription(
                    subscription: created,
                    initialGroups: initialGroups
                )
                groupSubscriptionsByAccountRef[accountRef] = createdState
                state = createdState
            }
            groupsByAccountRef[accountRef] = state.groups
        }
        return groupsByAccountRef
    }

    private func cancelGroupSubscriptions() {
        for state in groupSubscriptionsByAccountRef.values {
            state.cancel()
        }
        groupSubscriptionsByAccountRef.removeAll()
    }
}
