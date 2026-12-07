import Foundation

/// Notification previews carry MDK's raw message text, so a mention would show
/// as a 63-character npub. These replace each one with `@Name`, falling back to
/// a short npub, before the preview is cut to length.
nonisolated enum NotificationMentionText {
    /// Bounds the text scanned for one preview. Replacing mentions only
    /// shortens it, so this leaves far more than a preview shows.
    static let maxScannedCharacters = 4_096
    /// MDK's `cachedIdentityProjections` page size: one read covers a wake.
    static let maxLookups = 100

    static func replacingMentions(in text: String, name: (String) -> String?) -> String {
        let text = bounded(text)
        guard mayContainMention(text) else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if let mention = NostrMentionScanner.mention(in: text, at: index) {
                result += "@" + IdentityPresentation.text(
                    accountIdHex: mention.accountIdHex,
                    knownName: name(mention.accountIdHex)
                )
                index = mention.endIndex
                continue
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    /// Distinct mentioned account ids in first-seen order.
    static func mentionedAccountIdHexes(in text: String) -> [String] {
        let text = bounded(text)
        guard mayContainMention(text) else { return [] }
        var ids: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            if let mention = NostrMentionScanner.mention(in: text, at: index) {
                if !ids.contains(mention.accountIdHex) { ids.append(mention.accountIdHex) }
                index = mention.endIndex
                continue
            }
            index = text.index(after: index)
        }
        return ids
    }

    private static func mayContainMention(_ text: String) -> Bool {
        text.contains("npub1") || text.contains("nprofile1")
    }

    private static func bounded(_ text: String) -> String {
        guard let end = text.index(text.startIndex, offsetBy: maxScannedCharacters, limitedBy: text.endIndex)
        else { return text }
        return String(text[..<end])
    }
}
