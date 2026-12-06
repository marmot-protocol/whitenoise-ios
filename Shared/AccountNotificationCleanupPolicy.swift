import Foundation
import UserNotifications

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

/// Matches pending and delivered notifications belonging to one or more
/// accounts so device unlinking withdraws every alert for the unlinked account
/// without touching other accounts or account-agnostic fallback alerts.
nonisolated enum AccountNotificationCleanupPolicy {
    /// True when a notification with the given metadata belongs to any target
    /// account id or ref. When an explicit `accountIdHex` is present and
    /// `accountIdHexes` is non-empty, matching uses `accountIdHex` alone so
    /// label reuse can never cross accounts.
    static func matchesAccount(
        accountIdHex: String?,
        accountRef: String?,
        accountIdHexes: Set<String>,
        accountRefs: Set<String>
    ) -> Bool {
        if let accountIdHex, !accountIdHex.isEmpty, !accountIdHexes.isEmpty {
            return accountIdHexes.contains(accountIdHex)
        }
        if let accountRef, !accountRef.isEmpty, accountRefs.contains(accountRef) {
            return true
        }
        return false
    }

    static func identifiersToRemove(
        from notifications: [DeliveredNotificationDescriptor],
        matchingAccountIdHexes accountIdHexes: Set<String>,
        accountRefs: Set<String> = [],
        includingIdentifiers: [String] = []
    ) -> [String] {
        let matched = notifications.compactMap { notification -> String? in
            matchesAccount(
                accountIdHex: notification.accountIdHex,
                accountRef: notification.accountRef ?? notification.route?.accountRef,
                accountIdHexes: accountIdHexes,
                accountRefs: accountRefs
            ) ? notification.identifier : nil
        }

        var seen = Set<String>()
        return (matched + includingIdentifiers).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
