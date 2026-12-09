import Foundation

/// Notification previews carry MDK's raw message text, so a mention would show
/// as a 63-character npub. These replace each one with `@Name`, falling back to
/// a short npub, before the preview is cut to length.
nonisolated enum NotificationMentionText {
    /// Bounds the text scanned for mentions in one preview. Text past it is
    /// kept as is; replacing mentions only shortens text, so this covers far
    /// more than a preview shows.
    static let maxScannedCharacters = 4_096
    /// MDK's `cachedIdentityProjections` page size: one read covers a wake.
    static let maxLookups = 100

    static func replacingMentions(in text: String, name: (String) -> String?) -> String {
        let scanEnd = scanEnd(of: text)
        guard mayContainMention(text[..<scanEnd]) else { return text }
        var result = ""
        var index = text.startIndex
        while index < scanEnd {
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
        return result + text[index...]
    }

    /// Distinct mentioned account ids in first-seen order.
    static func mentionedAccountIdHexes(in text: String) -> [String] {
        let scanEnd = scanEnd(of: text)
        guard mayContainMention(text[..<scanEnd]) else { return [] }
        var ids: [String] = []
        var index = text.startIndex
        while index < scanEnd {
            if let mention = NostrMentionScanner.mention(in: text, at: index) {
                if !ids.contains(mention.accountIdHex) { ids.append(mention.accountIdHex) }
                index = mention.endIndex
                continue
            }
            index = text.index(after: index)
        }
        return ids
    }

    private static func mayContainMention(_ text: Substring) -> Bool {
        text.contains("npub1") || text.contains("nprofile1")
    }

    private static func scanEnd(of text: String) -> String.Index {
        text.index(text.startIndex, offsetBy: maxScannedCharacters, limitedBy: text.endIndex) ?? text.endIndex
    }
}
