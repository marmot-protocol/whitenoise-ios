import Foundation
import MarmotKit

/// Category and action identifiers for actionable message notifications.
/// Shared so both the main app's local presentations and the NSE's decorated
/// content stamp the same category; only the main app registers the actions.
nonisolated enum NotificationActionCategory {
    static let message = "dm_message_actions"
    static let messageWithReactionPrefix = "dm_message_actions_react_"
    static let deviceSecuritySignIn = "dm_device_security_sign_in"
    static let deviceSecurityCompromise = "dm_device_security_compromise"
    static let replyActionIdentifier = "dm_action_reply"
    static let reactActionIdentifier = "dm_action_react"
    static let markReadActionIdentifier = "dm_action_mark_read"

    /// Maximum UTF-8 hex length decoded from a reaction category identifier,
    /// matching `NotificationQuickReactionStore.maxEmojiUTF8Bytes`.
    private static let maxReactionCategoryHexLength = NotificationQuickReactionStore.maxEmojiUTF8Bytes * 2

    /// Stable, emoji-specific category identifier so changing quick-reaction
    /// settings later never mutates the `React %@` title on already-delivered
    /// notifications in Notification Center.
    static func messageWithReaction(emoji: String) -> String {
        let hex = emoji.utf8.map { String(format: "%02x", $0) }.joined()
        return "\(messageWithReactionPrefix)\(hex)"
    }

    /// Extracts the validated quick-reaction emoji encoded in a
    /// `dm_message_actions_react_<hex>` category identifier, if any.
    static func quickReactionEmoji(fromCategoryIdentifier identifier: String) -> String? {
        guard identifier.hasPrefix(messageWithReactionPrefix) else { return nil }
        let hex = identifier.dropFirst(messageWithReactionPrefix.count)
        guard !hex.isEmpty,
              hex.count <= maxReactionCategoryHexLength,
              hex.count.isMultiple(of: 2)
        else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            bytes.append(byte)
            index = nextIndex
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8) else { return nil }
        return NotificationQuickReactionStore.validatedEmoji(decoded)
    }

    static func isMessageCategory(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier == message || identifier.hasPrefix(messageWithReactionPrefix)
    }

    /// Actions need a concrete message target — reply publishes into the
    /// notified conversation, react acknowledges the notified message, and
    /// mark-read advances the read marker past it — so invites and summary
    /// presentations stay action-free.
    static func identifier(
        trigger: NotificationTriggerFfi,
        messageIdHex: String?,
        quickReactionEmoji: String? = nil
    ) -> String? {
        switch trigger {
        case .newMessage:
            guard let messageIdHex, !messageIdHex.isEmpty else { return nil }
            if let quickReactionEmoji, !quickReactionEmoji.isEmpty {
                return messageWithReaction(emoji: quickReactionEmoji)
            }
            return message
        case .groupInvite, .removedFromGroup, .madeAdmin, .removedAsAdmin:
            return nil
        }
    }
}
