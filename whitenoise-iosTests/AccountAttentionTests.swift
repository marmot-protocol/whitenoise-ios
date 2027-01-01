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

    @Test func unavailableAccountWithoutInMemoryTotalSuppressesBadgeClearUntilReady() {
        let accounts = [account("a"), account("b")]
        let store = AccountUnreadStore()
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

    @Test func finiteRefreshOmittedSignedInAccountPreservesInMemoryTotalOrSuppressesClear() {
        let accounts = [account("a"), account("b")]
        let store = AccountUnreadStore()
        store.refreshed(from: [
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
        #expect(store.applicationBadgeCount() == 5)

        // Omitting unreadable profile B reuses its in-memory total instead of inventing 0.
        store.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: accounts)
        #expect(store.unavailableAccountIds == ["b"])
        #expect(store.applicationBadgeCount() == 2)

        // Omitting a never-known signed-in account suppresses badge clear.
        store.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: [account("a"), account("c")])
        #expect(store.unavailableAccountIds == ["c"])
        #expect(store.applicationBadgeCount() == nil)

        // Signing out B drops it cleanly so the badge clears to 0.
        store.refreshed(from: [
            AccountUnreadFfi(
                accountIdHex: "a",
                unreadCount: 0,
                unreadConversations: 0,
                attentionOnlyConversations: 0,
                hasUnread: false
            ),
        ], accounts: [account("a"), account("b", signedOut: true)])
        #expect(store.applicationBadgeCount() == 0)
    }

    @Test func aggregateReadFailurePreservesInMemoryBadgeOrSkipsWhenUnknown() {
        let store = AccountUnreadStore()
        store.applyAttention(snapshot([entry("a", .ready(total: total(4)))]), accounts: [account("a")])

        // Known in-memory total for `a` is preserved across aggregate read failure.
        store.pruneToCurrentAccounts([account("a")])
        #expect(store.applicationBadgeCount() == 4)

        // When an eligible profile has no known in-memory total, aggregate read
        // failure marks it unavailable and skips writing the badge (`nil`) instead of 0.
        store.pruneToCurrentAccounts([account("a"), account("b")])
        #expect(store.unavailableAccountIds.contains("b"))
        #expect(store.applicationBadgeCount() == nil)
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
