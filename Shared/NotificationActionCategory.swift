import Foundation
import MarmotKit

/// Category and action identifiers for actionable message notifications.
/// Shared so both the main app's local presentations and the NSE's decorated
/// content stamp the same category; only the main app registers the actions.
nonisolated enum NotificationActionCategory {
    static let message = "dm_message_actions"
    static let messageWithReaction = "dm_message_actions_react"
    static let replyActionIdentifier = "dm_action_reply"
    static let reactActionIdentifier = "dm_action_react"
    static let markReadActionIdentifier = "dm_action_mark_read"

    static func isMessageCategory(_ identifier: String) -> Bool {
        identifier == message || identifier == messageWithReaction
    }

    /// Actions need a concrete message target — reply publishes into the
    /// notified conversation, react acknowledges the notified message, and
    /// mark-read advances the read marker past it — so invites and summary
    /// presentations stay action-free.
    static func identifier(
        trigger: NotificationTriggerFfi,
        messageIdHex: String?,
        allowsQuickReaction: Bool = false
    ) -> String? {
        switch trigger {
        case .newMessage:
            guard let messageIdHex, !messageIdHex.isEmpty else { return nil }
            return allowsQuickReaction ? messageWithReaction : message
        case .groupInvite, .removedFromGroup, .madeAdmin, .removedAsAdmin:
            return nil
        }
    }
}
