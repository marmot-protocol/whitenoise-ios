import Foundation
import MarmotKit
import UserNotifications

/// What a notification response resolved to. `openChat` is the default tap;
/// the other cases run against the runtime without foregrounding the app.
enum NotificationActionOperation: Equatable {
    case openChat(LocalNotificationRoute)
    case reply(LocalNotificationRoute, text: String)
    /// A reply over the protocol's max length: nothing is sent (#1276) and the
    /// user sees the composer's "Message too long" notice (#1288).
    case rejectedReply(LocalNotificationRoute, text: String)
    case react(LocalNotificationRoute, accountIdHex: String?, messageIdHex: String, emoji: String)
    case markRead(LocalNotificationRoute, messageIdHex: String)
}

/// Pure decision point mapping a notification response (action identifier +
/// inline text) onto an operation, so the routing is testable without
/// constructing `UNNotificationResponse`.
nonisolated enum NotificationActionRouting {
    static func operation(
        actionIdentifier: String,
        userText: String?,
        route: LocalNotificationRoute,
        accountIdHex: String? = nil,
        reactionEmoji: String? = nil
    ) -> NotificationActionOperation? {
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            return .openChat(route)
        case NotificationActionCategory.replyActionIdentifier:
            guard let text = outgoingReplyText(userText) else { return nil }
            guard OutgoingSendSizePolicy.admitsText(text) else { return .rejectedReply(route, text: text) }
            return .reply(route, text: text)
        case NotificationActionCategory.reactActionIdentifier:
            guard let messageIdHex = route.messageIdHex, !messageIdHex.isEmpty,
                  let emoji = NotificationQuickReactionStore.validatedEmoji(reactionEmoji)
            else { return nil }
            return .react(route, accountIdHex: accountIdHex, messageIdHex: messageIdHex, emoji: emoji)
        case NotificationActionCategory.markReadActionIdentifier:
            guard let messageIdHex = route.messageIdHex, !messageIdHex.isEmpty else { return nil }
            return .markRead(route, messageIdHex: messageIdHex)
        default:
            // Dismiss and unknown actions carry no work.
            return nil
        }
    }

    /// Mirrors the composer's outgoing-text rules: trimmed and non-empty.
    /// Length is checked separately so oversized text is never shortened.
    static func outgoingReplyText(_ userText: String?) -> String? {
        guard let trimmed = userText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

/// Pure eligibility checks for reacting to a notified message from an iOS
/// notification action (#1528). Keeps deleted, expired, invalidated, blocked,
/// or non-writable chat targets from receiving reactions, and detects already-
/// owned reactions for idempotent repeat handling across cold launches.
nonisolated enum NotificationReactionEligibility {
    static func isAccountEligible(_ account: AccountSummaryFfi) -> Bool {
        !account.unlinked && !account.signedOut
    }

    private static let nonReactableKinds: Set<UInt64> = [
        MessageSemantics.kindReaction,
        MessageSemantics.kindGroupSystem,
        MessageSemantics.kindDelete,
        MessageSemantics.kindEdit,
        MessageSemantics.kindAgentOperation,
    ]

    static func isChatEligible(_ row: ChatListRowFfi) -> Bool {
        !row.pendingConfirmation
            && row.selfMembership == .member
            && !row.leaveRequestPending
            && !row.disbanding
            && row.lifecycleState != .disbanded
            && row.lifecycleState != .reinitialized
            && row.lifecycleState != .unrecoverable
    }

    static func isMessageEligible(
        _ message: TimelineMessageRecordFfi,
        nowSeconds: UInt64,
        blockedSenders: Set<String>
    ) -> Bool {
        guard !message.deleted,
              message.invalidationStatus == nil,
              message.groupSystem == nil,
              !nonReactableKinds.contains(message.kind)
        else { return false }
        if let expiresAt = message.retentionExpiresAt, expiresAt <= nowSeconds {
            return false
        }
        return !blockedSenders.contains(message.sender.lowercased())
    }

    static func alreadyReacted(
        _ reactions: [TimelineUserReactionFfi],
        accountIdHex: String,
        emoji: String
    ) -> Bool {
        reactions.contains { reaction in
            reaction.sender.caseInsensitiveCompare(accountIdHex) == .orderedSame
                && NotificationQuickReactionStore.sameEmoji(reaction.emoji, emoji)
        }
    }
}
