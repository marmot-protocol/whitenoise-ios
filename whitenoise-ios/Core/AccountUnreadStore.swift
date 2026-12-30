import Foundation
import MarmotKit

/// Mirrors MDK's account-wide attention totals independently of loaded chat rows.
@MainActor
@Observable
final class AccountUnreadStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private struct PersistedAccountUnread: Codable, Equatable {
        let unreadCount: UInt64
        let unreadConversations: UInt64
        let attentionOnlyConversations: UInt64
        let hasUnread: Bool

        init(summary: AccountUnreadFfi) {
            unreadCount = summary.unreadCount
            unreadConversations = summary.unreadConversations
            attentionOnlyConversations = summary.attentionOnlyConversations
            hasUnread = summary.hasUnread
        }

        func toSummary(accountIdHex: String) -> AccountUnreadFfi {
            AccountUnreadFfi(
                accountIdHex: accountIdHex,
                unreadCount: unreadCount,
                unreadConversations: unreadConversations,
                attentionOnlyConversations: attentionOnlyConversations,
                hasUnread: hasUnread
            )
        }
    }

    nonisolated static let persistedTotalsKey = "account_unread_last_known_v1"

    /// Cached per-account unread totals keyed by account id hex.
    private(set) var byAccountId: [String: AccountUnreadFfi] = [:]
    private(set) var unavailableAccountIds: Set<String> = []
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var persistedByAccountId: [String: AccountUnreadFfi] = [:]
    @ObservationIgnored private var incrementalRevision: UInt64 = 0
    @ObservationIgnored private var incrementalRevisionByAccountId: [String: UInt64] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        self.persistedByAccountId = Self.loadPersistedTotals(from: defaults)
    }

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
        // An unavailable account with no prior or persisted trustworthy total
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
        let knownAccountIds = Set(accounts.filter { !$0.signedOut }.map(\.accountIdHex))
        let signedOutAccountIds = Set(accounts.filter(\.signedOut).map(\.accountIdHex))
        var nextUnavailable = unavailableAccountIds
        var nextPersisted = persistedByAccountId
        for signedOutId in signedOutAccountIds {
            nextPersisted.removeValue(forKey: signedOutId)
        }
        for account in accounts {
            let accountIdHex = account.accountIdHex
            guard knownAccountIds.contains(accountIdHex) else { continue }
            let hasNewerLiveUpdate = incrementalRevisionByAccountId[accountIdHex, default: 0]
                > baseline[accountIdHex, default: 0]
            if hasNewerLiveUpdate {
                refreshed[accountIdHex] = byAccountId[accountIdHex]
            } else if let summary = refreshed[accountIdHex] {
                nextUnavailable.remove(accountIdHex)
                nextPersisted[accountIdHex] = summary
            } else {
                // Signed-in account omitted by MDK's unread summary (unreadable):
                // keep it unavailable and reuse its last known total instead of zero.
                nextUnavailable.insert(accountIdHex)
                refreshed[accountIdHex] = byAccountId[accountIdHex] ?? nextPersisted[accountIdHex]
            }
        }
        nextUnavailable.formIntersection(knownAccountIds)
        if byAccountId != refreshed {
            byAccountId = refreshed
        }
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
        savePersistedTotalsIfChanged(nextPersisted)
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter {
            knownAccountIds.contains($0.key)
        }
    }

    func applyAttention(_ snapshot: AccountAttentionSnapshotFfi, accounts: [AccountSummaryFfi]) {
        let known = Set(accounts.filter { !$0.signedOut }.map(\.accountIdHex))
        let signedOut = Set(accounts.filter(\.signedOut).map(\.accountIdHex))
        let included = Set(snapshot.accounts.map(\.accountIdHex)).intersection(known)
        var nextByAccountId = byAccountId.filter { included.contains($0.key) }
        var nextUnavailable = unavailableAccountIds.intersection(included)
        var nextPersisted = persistedByAccountId
        for signedOutId in signedOut {
            nextPersisted.removeValue(forKey: signedOutId)
        }
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter { included.contains($0.key) }
        for entry in snapshot.accounts where known.contains(entry.accountIdHex) {
            // Even an unavailable update fences an older finite refresh.
            incrementalRevision &+= 1
            incrementalRevisionByAccountId[entry.accountIdHex] = incrementalRevision
            guard case .ready(let total) = entry.state else {
                nextUnavailable.insert(entry.accountIdHex)
                if nextByAccountId[entry.accountIdHex] == nil,
                   let persisted = nextPersisted[entry.accountIdHex] {
                    nextByAccountId[entry.accountIdHex] = persisted
                }
                continue
            }
            nextUnavailable.remove(entry.accountIdHex)
            let summary = AccountUnreadFfi(
                accountIdHex: entry.accountIdHex,
                unreadCount: total.unreadCount,
                unreadConversations: total.unreadConversations,
                attentionOnlyConversations: total.attentionOnlyConversations,
                hasUnread: total.unreadConversations > 0
            )
            nextByAccountId[entry.accountIdHex] = summary
            nextPersisted[entry.accountIdHex] = summary
        }
        if byAccountId != nextByAccountId {
            byAccountId = nextByAccountId
        }
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
        savePersistedTotalsIfChanged(nextPersisted)
    }

    /// Patch one account's total from a live chat-list update; ignores ids that
    /// aren't currently known accounts.
    func update(accountIdHex: String, chatListRows: [ChatListRowFfi], accounts: [AccountSummaryFfi]) {
        guard accounts.contains(where: { $0.accountIdHex == accountIdHex && !$0.signedOut }) else { return }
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
        var nextPersisted = persistedByAccountId
        nextPersisted[accountIdHex] = next
        savePersistedTotalsIfChanged(nextPersisted)
    }

    /// Drop entries for accounts that no longer exist (used as the fallback when
    /// a refresh fetch fails, so stale signed-out totals don't linger).
    func pruneToCurrentAccounts(_ accounts: [AccountSummaryFfi]) {
        let knownAccountIds = Set(accounts.filter { !$0.signedOut }.map(\.accountIdHex))
        let signedOutAccountIds = Set(accounts.filter(\.signedOut).map(\.accountIdHex))
        let nextByAccountId = byAccountId.filter { knownAccountIds.contains($0.key) }
        if byAccountId != nextByAccountId {
            byAccountId = nextByAccountId
        }
        let nextUnavailable = unavailableAccountIds.intersection(knownAccountIds)
        if unavailableAccountIds != nextUnavailable {
            unavailableAccountIds = nextUnavailable
        }
        if !signedOutAccountIds.isEmpty {
            var nextPersisted = persistedByAccountId
            for signedOutId in signedOutAccountIds {
                nextPersisted.removeValue(forKey: signedOutId)
            }
            savePersistedTotalsIfChanged(nextPersisted)
        }
        incrementalRevisionByAccountId = incrementalRevisionByAccountId.filter {
            knownAccountIds.contains($0.key)
        }
    }

    func removePersistedTotal(forAccountIdHex accountIdHex: String) {
        guard !accountIdHex.isEmpty else { return }
        var nextPersisted = persistedByAccountId
        nextPersisted.removeValue(forKey: accountIdHex)
        savePersistedTotalsIfChanged(nextPersisted)
    }

    func clearPersistedTotals() {
        savePersistedTotalsIfChanged([:])
    }

    private func savePersistedTotalsIfChanged(_ next: [String: AccountUnreadFfi]) {
        guard next != persistedByAccountId else { return }
        persistedByAccountId = next
        guard let defaults else { return }
        if next.isEmpty {
            defaults.removeObject(forKey: Self.persistedTotalsKey)
            return
        }
        let payload = next.mapValues(PersistedAccountUnread.init(summary:))
        guard let encoded = try? JSONEncoder().encode(payload) else { return }
        defaults.set(encoded, forKey: Self.persistedTotalsKey)
    }

    private nonisolated static func loadPersistedTotals(
        from defaults: UserDefaults?
    ) -> [String: AccountUnreadFfi] {
        guard let data = defaults?.data(forKey: persistedTotalsKey),
              let decoded = try? JSONDecoder().decode([String: PersistedAccountUnread].self, from: data)
        else {
            return [:]
        }
        var result: [String: AccountUnreadFfi] = [:]
        for (accountIdHex, entry) in decoded where !accountIdHex.isEmpty {
            result[accountIdHex] = entry.toSummary(accountIdHex: accountIdHex)
        }
        return result
    }
}
