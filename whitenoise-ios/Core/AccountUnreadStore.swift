import Foundation
import MarmotKit

/// Mirrors MDK's account-wide attention totals independently of loaded chat rows.
@MainActor
@Observable
final class AccountUnreadStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    /// Cached per-account unread totals keyed by account id hex.
    private(set) var byAccountId: [String: AccountUnreadFfi] = [:]
    private(set) var unavailableAccountIds: Set<String> = []
    @ObservationIgnored private var incrementalRevision: UInt64 = 0
    @ObservationIgnored private var incrementalRevisionByAccountId: [String: UInt64] = [:]

    func summary(forAccountIdHex accountIdHex: String) -> AccountUnreadFfi? {
        byAccountId[accountIdHex]
    }

    func badgeCount(forAccountIdHex accountIdHex: String) -> UInt64? {
        guard !unavailableAccountIds.contains(accountIdHex) else { return nil }
        guard let summary = byAccountId[accountIdHex] else { return nil }
        let count = ApplicationBadgeCountProjection.contribution(for: summary)
        return count > 0 ? count : nil
    }

    func applicationBadgeCount() -> Int? {
        // An unavailable account with no prior in-memory trustworthy total
        // must not invent zero and clear its unread messages from the system badge.
        guard unavailableAccountIds.allSatisfy({ byAccountId[$0] != nil }) else { return nil }
        return ApplicationBadgeCountProjection.count(for: byAccountId.values)
    }

    /// Replace the whole index from a fresh Marmot aggregate. Empty accounts
    /// clears it (nothing to attribute unread to).
    func incrementalRevisionSnapshot() -> [String: UInt64] {
        incrementalRevisionByAccountId
    }

    func refreshed(
        from summaries: [AccountUnreadFfi],
        accounts: [AccountSummaryFfi],
        preservingUpdatesAfter baseline: [String: UInt64] = [:]
    ) {
        guard !accounts.isEmpty else {
            if !byAccountId.isEmpty { byAccountId = [:] }
            if !unavailableAccountIds.isEmpty { unavailableAccountIds = [] }
            incrementalRevisionByAccountId = [:]
            return
        }
        var refreshed = AccountUnreadSummaryProjection.byAccountId(summaries, accounts: accounts)
        let knownAccountIds = Set(accounts.filter { !$0.signedOut && !$0.unlinked }.map(\.accountIdHex))
        var nextUnavailable = unavailableAccountIds
        for account in accounts {
            let accountIdHex = account.accountIdHex
            guard knownAccountIds.contains(accountIdHex) else { continue }
            let hasNewerLiveUpdate = incrementalRevisionByAccountId[accountIdHex, default: 0]
                > baseline[accountIdHex, default: 0]
            if hasNewerLiveUpdate {
                refreshed[accountIdHex] = byAccountId[accountIdHex]
            } else if refreshed[accountIdHex] != nil {
                nextUnavailable.remove(accountIdHex)
            } else {
                // Signed-in account omitted by MDK's unread summary (unreadable):
                // keep it unavailable and reuse its last known in-memory total instead of zero.
                nextUnavailable.insert(accountIdHex)
                refreshed[accountIdHex] = byAccountId[accountIdHex]
            }
        }
        nextUnavailable.formIntersection(knownAccountIds)
        if byAccountId != refreshed {
            byAccountId = refreshed
        }
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter {
            knownAccountIds.contains($0.key)
        }
    }

    func applyAttention(_ snapshot: AccountAttentionSnapshotFfi, accounts: [AccountSummaryFfi]) {
        let known = Set(accounts.filter { !$0.signedOut && !$0.unlinked }.map(\.accountIdHex))
        let included = Set(snapshot.accounts.map(\.accountIdHex)).intersection(known)
        var nextByAccountId = byAccountId.filter { included.contains($0.key) }
        var nextUnavailable = unavailableAccountIds.intersection(included)
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter { included.contains($0.key) }
        for entry in snapshot.accounts where known.contains(entry.accountIdHex) {
            // Even an unavailable update fences an older finite refresh.
            incrementalRevision &+= 1
            incrementalRevisionByAccountId[entry.accountIdHex] = incrementalRevision
            guard case .ready(let total) = entry.state else {
                nextUnavailable.insert(entry.accountIdHex)
                continue
            }
            nextUnavailable.remove(entry.accountIdHex)
            nextByAccountId[entry.accountIdHex] = AccountUnreadFfi(
                accountIdHex: entry.accountIdHex,
                unreadCount: total.unreadCount,
                unreadConversations: total.unreadConversations,
                attentionOnlyConversations: total.attentionOnlyConversations,
                hasUnread: total.unreadConversations > 0
            )
        }
        if byAccountId != nextByAccountId {
            byAccountId = nextByAccountId
        }
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
    }

    /// Patch one account's total from a live chat-list update; ignores ids that
    /// aren't currently known signed-in, linked accounts.
    func update(accountIdHex: String, chatListRows: [ChatListRowFfi], accounts: [AccountSummaryFfi]) {
        guard accounts.contains(where: { $0.accountIdHex == accountIdHex && !$0.signedOut && !$0.unlinked }) else { return }
        incrementalRevision &+= 1
        incrementalRevisionByAccountId[accountIdHex] = incrementalRevision
        let next = AccountUnreadSummaryProjection.summary(
            accountIdHex: accountIdHex,
            rows: chatListRows
        )
        if byAccountId[accountIdHex] != next {
            byAccountId[accountIdHex] = next
        }
        unavailableAccountIds.remove(accountIdHex)
    }

    /// Fallback when an aggregate unread summary fetch fails: drops entries for
    /// signed-out/unlinked accounts, preserves last-known in-memory totals for
    /// eligible accounts, and marks any eligible account with no known total
    /// unavailable so `applicationBadgeCount()` skips writing zero instead of
    /// clearing the system badge.
    func pruneToCurrentAccounts(_ accounts: [AccountSummaryFfi]) {
        let knownAccountIds = Set(accounts.filter { !$0.signedOut && !$0.unlinked }.map(\.accountIdHex))
        let nextByAccountId = byAccountId.filter { knownAccountIds.contains($0.key) }
        var nextUnavailable = unavailableAccountIds.intersection(knownAccountIds)
        for accountIdHex in knownAccountIds where nextByAccountId[accountIdHex] == nil {
            nextUnavailable.insert(accountIdHex)
        }
        if byAccountId != nextByAccountId {
            byAccountId = nextByAccountId
        }
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter {
            knownAccountIds.contains($0.key)
        }
    }
}
