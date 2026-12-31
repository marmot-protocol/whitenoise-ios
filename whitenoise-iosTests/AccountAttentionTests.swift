import Foundation
import Testing
import MarmotKit
@testable import whitenoise_ios

@MainActor
struct AccountAttentionTests {
    @Test func unavailableRetainsLastKnownButOmittedAndSignedOutAccountsDisappear() {
        let accounts = [account("a"), account("b")]
        let store = AccountUnreadStore()
        store.applyAttention(snapshot([
            entry("a", .ready(total: total(9, reminders: 1))),
            entry("b", .ready(total: total(3))),
        ]), accounts: accounts)
        #expect(store.applicationBadgeCount() == 13)
        store.applyAttention(snapshot([
            entry("a", .unavailable(reason: .readFailed)),
            entry("b", .unavailable(reason: .resetting)),
        ]), accounts: accounts)
        #expect(store.applicationBadgeCount() == 13)
        #expect(store.unavailableAccountIds == ["a", "b"])
        #expect(store.badgeCount(forAccountIdHex: "a") == nil)
        store.applyAttention(snapshot([entry("a", .unavailable(reason: .preparing))]), accounts: accounts)
        #expect(store.applicationBadgeCount() == 10)
        store.applyAttention(snapshot([entry("a", .ready(total: total(99)))]), accounts: [account("a", signedOut: true)])
        #expect(store.applicationBadgeCount() == 0)
        #expect(store.unavailableAccountIds.isEmpty)
    }

    @Test func unavailableWithoutPriorTotalDoesNotInventZero() {
        let store = AccountUnreadStore()
        store.applyAttention(snapshot([entry("a", .unavailable(reason: .preparing))]), accounts: [account("a")])
        #expect(store.summary(forAccountIdHex: "a") == nil)
        #expect(store.unavailableAccountIds.contains("a"))
        #expect(store.applicationBadgeCount() == nil)
        store.applyAttention(snapshot([entry("a", .ready(total: total(0)))]), accounts: [account("a")])
        #expect(store.summary(forAccountIdHex: "a")?.unreadCount == 0)
        #expect(store.applicationBadgeCount() == 0)
        #expect(store.unavailableAccountIds.isEmpty)
    }

    @Test func unavailableFencesFiniteRefreshEvenWithoutCachedTotal() {
        let store = AccountUnreadStore()
        let accounts = [account("a")]
        let baseline = store.incrementalRevisionSnapshot()
        store.applyAttention(snapshot([entry("a", .unavailable(reason: .readFailed))]), accounts: accounts)
        store.refreshed(from: [AccountUnreadFfi(
            accountIdHex: "a", unreadCount: 7, unreadConversations: 1,
            attentionOnlyConversations: 0, hasUnread: true
        )], accounts: accounts, preservingUpdatesAfter: baseline)
        #expect(store.summary(forAccountIdHex: "a") == nil)
        #expect(store.unavailableAccountIds.contains("a"))
    }

    @Test func pendingInvitationAttentionIsCountedOnce() {
        let store = AccountUnreadStore()
        store.applyAttention(snapshot([entry("a", .ready(total: total(4, reminders: 2)))]), accounts: [account("a")])
        #expect(store.applicationBadgeCount() == 6)
        #expect(store.badgeCount(forAccountIdHex: "a") == 6)
    }

    @Test func duplicateCommandReplyAndOldHandleUpdatesCannotRegressSequence() {
        var cursor = ProjectionSequenceCursor(generation: "current", sequence: 4)
        let newer = cursor.accept(generation: "current", sequence: 6)
        let duplicate = cursor.accept(generation: "current", sequence: 6)
        let older = cursor.accept(generation: "current", sequence: 5)
        let replaced = cursor.accept(generation: "replaced", sequence: 100)
        #expect(newer && !duplicate && !older && !replaced)
        #expect(cursor.sequence == 6)
    }

    @Test func unavailableAccountReusesPersistedTotalAcrossRelaunchSoReadyProfileUpdatesBadge() throws {
        let suiteName = "AccountAttentionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accounts = [account("a"), account("b")]
        let initialStore = AccountUnreadStore(defaults: defaults)
        initialStore.applyAttention(snapshot([
            entry("a", .ready(total: total(4))),
            entry("b", .ready(total: total(2))),
        ]), accounts: accounts)
        #expect(initialStore.applicationBadgeCount() == 6)

        // Simulate cold relaunch: profile A was read down to 0 while profile B
        // is unavailable since startup. B reuses its last-known persisted total
        // so the app badge lowers from 6 to 2 instead of stalling at nil.
        let relaunched = AccountUnreadStore(defaults: defaults)
        relaunched.applyAttention(snapshot([
            entry("a", .ready(total: total(0))),
            entry("b", .unavailable(reason: .readFailed)),
        ]), accounts: accounts)
        #expect(relaunched.applicationBadgeCount() == 2)
        #expect(relaunched.unavailableAccountIds == ["b"])
        #expect(relaunched.badgeCount(forAccountIdHex: "b") == nil)

        // Linked-device read sync later reports B ready at 0 -> badge clears.
        relaunched.applyAttention(snapshot([
            entry("a", .ready(total: total(0))),
            entry("b", .ready(total: total(0))),
        ]), accounts: accounts)
        #expect(relaunched.applicationBadgeCount() == 0)
        #expect(relaunched.unavailableAccountIds.isEmpty)
    }

    @Test func unavailableAccountWithoutPersistedTotalStillSuppressesBadgeClear() throws {
        let suiteName = "AccountAttentionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accounts = [account("a"), account("b")]
        let store = AccountUnreadStore(defaults: defaults)
        store.applyAttention(snapshot([
            entry("a", .ready(total: total(0))),
            entry("b", .unavailable(reason: .preparing)),
        ]), accounts: accounts)
        #expect(store.summary(forAccountIdHex: "b") == nil)
        #expect(store.applicationBadgeCount() == nil)

        store.applyAttention(snapshot([
            entry("a", .ready(total: total(0))),
            entry("b", .ready(total: total(3))),
        ]), accounts: accounts)
        #expect(store.applicationBadgeCount() == 3)
    }

    @Test func finiteRefreshOmittedSignedInAccountPreservesUnavailabilityAndLastKnownTotal() throws {
        let suiteName = "AccountAttentionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accounts = [account("a"), account("b")]
        let initialStore = AccountUnreadStore(defaults: defaults)
        initialStore.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 3,
                unreadConversations: 1,
                attentionOnlyConversations: 0,
                hasUnread: true
            ),
            AccountUnreadFfi(
                accountIdHex: "b",
                unreadCount: 2,
                unreadConversations: 1,
                attentionOnlyConversations: 0,
                hasUnread: true
            ),
        ], accounts: accounts)
        #expect(initialStore.applicationBadgeCount() == 5)

        // Relaunch where MDK's legacy summary omits unreadable profile B:
        // B stays unavailable using its persisted 2 instead of inventing 0.
        let relaunched = AccountUnreadStore(defaults: defaults)
        relaunched.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: accounts)
        #expect(relaunched.unavailableAccountIds == ["b"])
        #expect(relaunched.applicationBadgeCount() == 2)

        // Omitting a never-known signed-in account suppresses badge clear.
        relaunched.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: [account("a"), account("c")])
        #expect(relaunched.unavailableAccountIds == ["c"])
        #expect(relaunched.applicationBadgeCount() == nil)

        // Signing out B drops its persisted total so a relaunch clears cleanly.
        relaunched.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: [account("a"), account("b", signedOut: true)])
        #expect(relaunched.applicationBadgeCount() == 0)
        let afterSignOut = AccountUnreadStore(defaults: defaults)
        afterSignOut.applyAttention(snapshot([
            entry("a", .ready(total: total(0))),
            entry("b", .unavailable(reason: .readFailed)),
        ]), accounts: [account("a"), account("b")])
        #expect(afterSignOut.applicationBadgeCount() == nil)
    }

    @Test func aggregateReadFailurePreservesLastKnownBadgeOrSkipsWhenUnknown() throws {
        let suiteName = "AccountAttentionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let knownStore = AccountUnreadStore(defaults: defaults)
        knownStore.applyAttention(snapshot([entry("a", .ready(total: total(4)))]), accounts: [account("a")])

        // Fresh store with empty in-memory projection (before first attention update):
        // an aggregate read failure reuses the persisted total for `a` instead of publishing 0.
        let withPersisted = AccountUnreadStore(defaults: defaults)
        withPersisted.pruneToCurrentAccounts([account("a")])
        #expect(withPersisted.applicationBadgeCount() == 4)

        // When an eligible profile has no persisted total, aggregate read failure
        // marks it unavailable and skips writing the badge (`nil`) instead of 0.
        withPersisted.pruneToCurrentAccounts([account("a"), account("b")])
        #expect(withPersisted.unavailableAccountIds.contains("b"))
        #expect(withPersisted.applicationBadgeCount() == nil)
    }

    @Test func attentionUpdateForSubsetOfAccountsPreservesPersistedTotalForOmittedStoredProfile() throws {
        let suiteName = "AccountAttentionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = AccountUnreadStore(defaults: defaults)
        initial.applyAttention(
            snapshot([
                entry("a", .ready(total: total(1))),
                entry("b", .ready(total: total(3))),
            ]),
            accounts: [account("a"), account("b")]
        )

        // Omitting `b` from ready routing accounts (e.g. failed onboarding checkpoint read)
        // must NOT drop `b`'s persisted total when `a` receives an attention update.
        let relaunched = AccountUnreadStore(defaults: defaults)
        relaunched.applyAttention(snapshot([entry("a", .ready(total: total(0)))]), accounts: [account("a")])

        // When `b` later appears as unavailable in attention, its persisted total 3 is still intact.
        relaunched.applyAttention(
            snapshot([
                entry("a", .ready(total: total(0))),
                entry("b", .unavailable(reason: .readFailed)),
            ]),
            accounts: [account("a"), account("b")]
        )
        #expect(relaunched.applicationBadgeCount() == 3)

        // Durable inventory pruning drops a profile only once absent or signed out on disk.
        relaunched.prunePersistedTotals(durableAccounts: [account("a"), account("b")])
        let stillKept = AccountUnreadStore(defaults: defaults)
        stillKept.pruneToCurrentAccounts([account("b")])
        #expect(stillKept.applicationBadgeCount() == 3)

        relaunched.prunePersistedTotals(durableAccounts: [account("a")])
        let pruned = AccountUnreadStore(defaults: defaults)
        pruned.pruneToCurrentAccounts([account("b")])
        #expect(pruned.applicationBadgeCount() == nil)
    }

    private func account(_ id: String, signedOut: Bool = false) -> AccountSummaryFfi {
        AccountSummaryFfi(label: id, accountIdHex: id, localSigning: true, signedOut: signedOut, running: false)
    }
    private func total(_ unread: UInt64, reminders: UInt64 = 0) -> AccountAttentionTotalFfi {
        AccountAttentionTotalFfi(unreadCount: unread, unreadMentionCount: 0,
            unreadConversations: (unread > 0 ? 1 : 0) + reminders, attentionOnlyConversations: reminders)
    }
    private func entry(_ id: String, _ state: AccountAttentionStateFfi) -> AccountAttentionEntryFfi {
        AccountAttentionEntryFfi(accountIdHex: id, state: state)
    }
    private func snapshot(_ entries: [AccountAttentionEntryFfi]) -> AccountAttentionSnapshotFfi {
        AccountAttentionSnapshotFfi(subscriptionGeneration: "test", sequence: 0, accounts: entries)
    }
}
