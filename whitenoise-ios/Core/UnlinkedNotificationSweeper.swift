import Foundation
import MarmotKit

/// Owns unlinked-account notification marks, delivery-suppression predicates,
/// and serialized Notification Center cleanup so `AccountStore` stays focused
/// on mirroring MDK's account list and `DeviceLinkStore` stays focused on
/// device-linking UI state.
@MainActor
final class UnlinkedNotificationSweeper {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {
        activeSweepTask?.cancel()
    }

    private(set) var epoch: UInt64 = 0
    private var unlinkedAccountIds: Set<String> = []
    private var unlinkedAccountRefsById: [String: Set<String>] = [:]
    private var activeSweepTask: Task<Void, Never>?
    private var activeSweepTaskID = UUID()

    func noteUnlinked(accountIdHex: String, accountRef: String? = nil) {
        let refs: Set<String> = accountRef.map { [$0] } ?? []
        noteUnlinked(accountIdHex: accountIdHex, accountRefs: refs)
    }

    func noteUnlinked(accountIdHex: String, accountRefs: Set<String>) {
        let normalizedId = AccountNotificationCleanupPolicy.normalizedAccountIdHex(accountIdHex)
        guard !normalizedId.isEmpty else { return }
        epoch &+= 1
        unlinkedAccountIds.insert(normalizedId)
        let normalizedRefs = AccountNotificationCleanupPolicy.normalizedAccountRefSet(accountRefs)
        if !normalizedRefs.isEmpty {
            unlinkedAccountRefsById[normalizedId, default: []].formUnion(normalizedRefs)
        }
    }

    func noteAccountSignedIn(accountIdHex: String) {
        let normalizedId = AccountNotificationCleanupPolicy.normalizedAccountIdHex(accountIdHex)
        guard !normalizedId.isEmpty else { return }
        clearUnlinkedMark(normalizedAccountIdHex: normalizedId)
    }

    @discardableResult
    func reconcile(
        accounts: [AccountSummaryFfi],
        readStartedAtEpoch: UInt64
    ) -> (accountIdHexes: Set<String>, accountRefs: Set<String>) {
        var unlinkedIds = Set<String>()
        var unlinkedRefs = Set<String>()
        for account in accounts {
            let normalizedId = AccountNotificationCleanupPolicy.normalizedAccountIdHex(account.accountIdHex)
            let normalizedRef = AccountNotificationCleanupPolicy.normalizedAccountRef(account.label)
            if account.unlinked {
                if !normalizedId.isEmpty {
                    unlinkedAccountIds.insert(normalizedId)
                    unlinkedIds.insert(normalizedId)
                    if !normalizedRef.isEmpty {
                        unlinkedAccountRefsById[normalizedId, default: []].insert(normalizedRef)
                        unlinkedRefs.insert(normalizedRef)
                    }
                } else if !normalizedRef.isEmpty {
                    unlinkedRefs.insert(normalizedRef)
                }
            } else if !account.signedOut, readStartedAtEpoch == epoch, !normalizedId.isEmpty {
                // Only clear an earlier unlink mark when the account list read
                // started after the latest live unlink event, so an older
                // in-flight refresh can't erase a fresh unlink mark.
                clearUnlinkedMark(normalizedAccountIdHex: normalizedId)
            }
        }
        return (unlinkedIds, unlinkedRefs)
    }

    func isKnownAccount(
        accountIdHex: String?,
        accountRef: String?,
        in accounts: [AccountSummaryFfi]
    ) -> Bool {
        let normalizedId = Self.nonEmptyNormalizedId(accountIdHex)
        let normalizedRef = Self.nonEmptyNormalizedRef(accountRef)
        return Self.matchingAccount(
            normalizedId: normalizedId,
            normalizedRef: normalizedRef,
            in: accounts
        ) != nil
    }

    /// True only when this device is known to have been unlinked from the given
    /// account (via a live unlink event or an `account.unlinked` snapshot),
    /// excluding accounts that are merely absent from `accounts` due to a
    /// transient refresh or checkpoint-read exclusion.
    func isUnlinkedAccount(
        accountIdHex: String?,
        accountRef: String?,
        in accounts: [AccountSummaryFfi]
    ) -> Bool {
        let normalizedId = Self.nonEmptyNormalizedId(accountIdHex)
        let normalizedRef = Self.nonEmptyNormalizedRef(accountRef)

        if let normalizedId {
            if unlinkedAccountIds.contains(normalizedId) { return true }
        } else if let normalizedRef,
                  unlinkedAccountRefsById.values.contains(where: { $0.contains(normalizedRef) }) {
            return true
        }
        guard normalizedId != nil || normalizedRef != nil else { return false }
        return Self.matchingAccount(
            normalizedId: normalizedId,
            normalizedRef: normalizedRef,
            in: accounts
        )?.unlinked ?? false
    }

    /// True when a notification for the given account must be suppressed
    /// because this device was unlinked from it, or because the account was
    /// known when notification preparation began and was removed concurrently.
    func shouldSuppressNotification(
        accountIdHex: String?,
        accountRef: String?,
        wasKnownAtStart: Bool = false,
        in accounts: [AccountSummaryFfi]
    ) -> Bool {
        let normalizedId = Self.nonEmptyNormalizedId(accountIdHex)
        let normalizedRef = Self.nonEmptyNormalizedRef(accountRef)

        if let normalizedId {
            if unlinkedAccountIds.contains(normalizedId) { return true }
        } else if let normalizedRef,
                  unlinkedAccountRefsById.values.contains(where: { $0.contains(normalizedRef) }) {
            return true
        }
        guard normalizedId != nil || normalizedRef != nil else { return false }
        if let account = Self.matchingAccount(
            normalizedId: normalizedId,
            normalizedRef: normalizedRef,
            in: accounts
        ) {
            return account.unlinked
        }
        return wasKnownAtStart
    }

    @discardableResult
    func scheduleSweep(
        accountIdHexes: Set<String>,
        accountRefs: Set<String> = [],
        includingIdentifiers: [String] = [],
        in notifications: AppNotifications
    ) -> Task<Void, Never> {
        let normalizedIds = AccountNotificationCleanupPolicy.normalizedAccountIdHexSet(accountIdHexes)
        var normalizedRefs = AccountNotificationCleanupPolicy.normalizedAccountRefSet(accountRefs)
        for id in normalizedIds {
            if let knownRefs = unlinkedAccountRefsById[id] {
                normalizedRefs.formUnion(knownRefs)
            }
        }
        let explicitIds = includingIdentifiers.filter { !$0.isEmpty }
        guard !normalizedIds.isEmpty || !normalizedRefs.isEmpty || !explicitIds.isEmpty else {
            return activeSweepTask ?? Task {}
        }

        // Cancel in-memory foreground batches synchronously before awaiting so
        // a 2-second batch timer cannot fire while an earlier sweep finishes.
        let cancelledBatches = notifications.cancelForegroundBatches(
            accountIdHexes: normalizedIds,
            accountRefs: normalizedRefs
        )
        let allExplicitIds = cancelledBatches + explicitIds

        let previous = activeSweepTask
        let id = UUID()
        activeSweepTaskID = id
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await notifications.removeNotifications(
                forAccountIdHexes: normalizedIds,
                accountRefs: normalizedRefs,
                includingIdentifiers: allExplicitIds
            )
            self?.clearCompletedSweepTask(id: id)
        }
        activeSweepTask = task
        return task
    }

    func sweep(
        accountIdHexes: Set<String>,
        accountRefs: Set<String> = [],
        includingIdentifiers: [String] = [],
        in notifications: AppNotifications
    ) async {
        await scheduleSweep(
            accountIdHexes: accountIdHexes,
            accountRefs: accountRefs,
            includingIdentifiers: includingIdentifiers,
            in: notifications
        ).value
    }

    func sweepUnlinkedAccounts(
        in accounts: [AccountSummaryFfi],
        readStartedAtEpoch: UInt64,
        notifications: AppNotifications
    ) async {
        let unlinked = reconcile(accounts: accounts, readStartedAtEpoch: readStartedAtEpoch)
        guard !unlinked.accountIdHexes.isEmpty || !unlinked.accountRefs.isEmpty else { return }
        await sweep(
            accountIdHexes: unlinked.accountIdHexes,
            accountRefs: unlinked.accountRefs,
            in: notifications
        )
    }

    func drain() async {
        await activeSweepTask?.value
    }

    func resetForErasure() {
        epoch &+= 1
        unlinkedAccountIds.removeAll()
        unlinkedAccountRefsById.removeAll()
        activeSweepTask?.cancel()
        activeSweepTask = nil
        activeSweepTaskID = UUID()
    }

    private func clearUnlinkedMark(normalizedAccountIdHex: String) {
        unlinkedAccountIds.remove(normalizedAccountIdHex)
        unlinkedAccountRefsById.removeValue(forKey: normalizedAccountIdHex)
    }

    private func clearCompletedSweepTask(id: UUID) {
        guard activeSweepTaskID == id else { return }
        activeSweepTask = nil
    }

    private static func nonEmptyNormalizedId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = AccountNotificationCleanupPolicy.normalizedAccountIdHex(raw)
        return normalized.isEmpty ? nil : normalized
    }

    private static func nonEmptyNormalizedRef(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = AccountNotificationCleanupPolicy.normalizedAccountRef(raw)
        return normalized.isEmpty ? nil : normalized
    }

    private static func matchingAccount(
        normalizedId: String?,
        normalizedRef: String?,
        in accounts: [AccountSummaryFfi]
    ) -> AccountSummaryFfi? {
        if let normalizedId {
            return accounts.first {
                AccountNotificationCleanupPolicy.normalizedAccountIdHex($0.accountIdHex) == normalizedId
            }
        }
        if let normalizedRef {
            return accounts.first {
                AccountNotificationCleanupPolicy.normalizedAccountRef($0.label) == normalizedRef
            }
        }
        return nil
    }
}
