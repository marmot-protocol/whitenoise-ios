import Foundation
import UserNotifications

/// Extension-safe identity tuple for an account MDK reports as unlinked.
nonisolated struct UnlinkedAccountIdentity: Equatable, Hashable, Sendable {
    let accountIdHex: String
    let accountRef: String
}

/// Extension-safe snapshot of a pending or delivered notification's routing
/// metadata used by read reconciliation and unlinked-account cleanup.
nonisolated struct DeliveredNotificationDescriptor: Equatable, Sendable {
    let identifier: String
    let route: LocalNotificationRoute?
    let isMessageNotification: Bool
    let isActionFailure: Bool
    let accountIdHex: String?
    let accountRef: String?

    init(
        identifier: String,
        route: LocalNotificationRoute?,
        isMessageNotification: Bool,
        isActionFailure: Bool,
        accountIdHex: String? = nil,
        accountRef: String? = nil
    ) {
        self.identifier = identifier
        self.route = route
        self.isMessageNotification = isMessageNotification
        self.isActionFailure = isActionFailure
        self.accountIdHex = accountIdHex
        self.accountRef = accountRef ?? route?.accountRef
    }

    init(request: UNNotificationRequest) {
        let content = request.content
        let route = LocalNotificationProjection.route(from: content.userInfo)
        self.init(
            identifier: request.identifier,
            route: route,
            isMessageNotification: content.categoryIdentifier == NotificationActionCategory.message,
            isActionFailure: LocalNotificationProjection.isActionFailure(from: content.userInfo),
            accountIdHex: LocalNotificationProjection.accountIdHex(from: content.userInfo),
            accountRef: (content.userInfo[LocalNotificationProjection.accountRefKey] as? String)
                ?? route?.accountRef
        )
    }
}

/// Matches delivered and pending notifications belonging to one or more
/// accounts so device unlinking withdraws every alert for the unlinked account
/// without touching other accounts or account-agnostic fallback alerts.
nonisolated enum AccountNotificationCleanupPolicy {
    static func normalizedAccountIdHex(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizedAccountRef(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedAccountIdHexSet(_ rawIds: Set<String>) -> Set<String> {
        Set(rawIds.map(normalizedAccountIdHex)).subtracting([""])
    }

    static func normalizedAccountRefSet(_ rawRefs: Set<String>) -> Set<String> {
        Set(rawRefs.map(normalizedAccountRef)).subtracting([""])
    }

    /// True when a notification (or update) with the given account metadata
    /// belongs to any of the already-normalized target account ids or refs.
    /// When an explicit `accountIdHex` is present and `targetAccountIdHexes` is
    /// non-empty, matching uses `accountIdHex` alone so label reuse can never
    /// cross accounts.
    static func matchesAccount(
        accountIdHex: String?,
        accountRef: String?,
        normalizedTargetAccountIdHexes targetIds: Set<String>,
        normalizedTargetAccountRefs targetRefs: Set<String>
    ) -> Bool {
        if let rawId = accountIdHex {
            let normalizedId = normalizedAccountIdHex(rawId)
            if !normalizedId.isEmpty, !targetIds.isEmpty {
                return targetIds.contains(normalizedId)
            }
        }
        if let rawRef = accountRef {
            let normalizedRef = normalizedAccountRef(rawRef)
            if !normalizedRef.isEmpty, targetRefs.contains(normalizedRef) {
                return true
            }
        }
        return false
    }

    static func identifiersToRemove(
        from notifications: [DeliveredNotificationDescriptor],
        matchingAccountIdHexes accountIdHexes: Set<String>,
        accountRefs: Set<String> = [],
        includingIdentifiers: [String] = []
    ) -> [String] {
        let targetIds = normalizedAccountIdHexSet(accountIdHexes)
        let targetRefs = normalizedAccountRefSet(accountRefs)

        let matched = notifications.compactMap { notification -> String? in
            matchesAccount(
                accountIdHex: notification.accountIdHex,
                accountRef: notification.accountRef ?? notification.route?.accountRef,
                normalizedTargetAccountIdHexes: targetIds,
                normalizedTargetAccountRefs: targetRefs
            ) ? notification.identifier : nil
        }

        // One request can appear in both pending and delivered snapshots, or
        // also be passed explicitly in `includingIdentifiers`.
        var seen = Set<String>()
        return (matched + includingIdentifiers).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
