import Foundation

/// Persisted default emoji sent when the user double-taps a message bubble.
nonisolated enum DoubleTapReaction {
    static let storageKey = "appearance.doubleTapReaction"
    static let defaultEmoji = "👍"

    static func resolved(rawValue: String?) -> String {
        guard let rawValue else { return defaultEmoji }
        let sanitized = ContentSanitizer.reactionEmoji(rawValue)
        guard let emoji = SingleEmojiMessagePresentation.emoji(in: sanitized) else {
            return defaultEmoji
        }
        return emoji
    }
}
