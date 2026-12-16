import Foundation

/// Finds profile mentions in plain message text. The composer sends the
/// canonical `@npub1…` handle; other clients may send a NIP-21 `nostr:npub1…`
/// or `nostr:nprofile1…` URI. Shared so the Notification Service Extension
/// names mentions the way the conversation does.
nonisolated enum NostrMentionScanner {
    private static let canonicalNpubLength = 63
    /// An nprofile carries relay hints; anything longer is not a mention.
    static let maxURIEntityLength = 512

    private static let uriScheme = "nostr:"
    private static let alphanumerics = CharacterSet.alphanumerics

    struct Mention: Equatable {
        let accountIdHex: String
        let endIndex: String.Index
    }

    static func isBoundary(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            let value = scalar.value
            if value < 0x80 {
                if (value >= 0x30 && value <= 0x39)
                    || (value >= 0x41 && value <= 0x5A)
                    || (value >= 0x61 && value <= 0x7A)
                    || value == 0x5F
                    || value == 0x2F {
                    return false
                }
            } else if alphanumerics.contains(scalar) {
                return false
            }
        }
        return true
    }

    static func leftBoundaryAllowsMention(at index: String.Index, in text: String) -> Bool {
        if index == text.startIndex { return true }
        return isBoundary(text[text.index(before: index)])
    }

    /// The canonical `@npub1…` handle at `atIndex`, which must hold the `@`.
    static func canonicalNpub(
        in text: String,
        at atIndex: String.Index
    ) -> (npub: String, accountIdHex: String, endIndex: String.Index)? {
        guard text[atIndex] == "@" else { return nil }
        let afterAt = text.index(after: atIndex)
        guard text[afterAt...].hasPrefix("npub1") else { return nil }
        var endIndex = afterAt
        var byteCount = 0
        while endIndex < text.endIndex, !isBoundary(text[endIndex]) {
            byteCount += text[endIndex].utf8.count
            guard byteCount <= canonicalNpubLength else { return nil }
            endIndex = text.index(after: endIndex)
        }
        guard byteCount == canonicalNpubLength else { return nil }
        let npub = String(text[afterAt..<endIndex])
        guard let accountIdHex = NostrProfileReference.pubkeyHex(fromBech32: npub) else {
            return nil
        }
        return (npub, accountIdHex, endIndex)
    }

    /// Any profile mention starting at `index`: `@npub1…`, `nostr:npub1…`,
    /// `nostr:nprofile1…`, or either URI written after an `@`.
    static func mention(in text: String, at index: String.Index) -> Mention? {
        let character = text[index]
        guard character == "@" || character == "n",
              leftBoundaryAllowsMention(at: index, in: text)
        else { return nil }
        if character == "@" {
            if let match = canonicalNpub(in: text, at: index) {
                return Mention(accountIdHex: match.accountIdHex, endIndex: match.endIndex)
            }
            return uriMention(in: text, at: text.index(after: index))
        }
        return uriMention(in: text, at: index)
    }

    private static func uriMention(in text: String, at index: String.Index) -> Mention? {
        guard text[index...].hasPrefix(uriScheme) else { return nil }
        let entityStart = text.index(index, offsetBy: uriScheme.count)
        var endIndex = entityStart
        var byteCount = 0
        while endIndex < text.endIndex, !isBoundary(text[endIndex]) {
            byteCount += text[endIndex].utf8.count
            guard byteCount <= maxURIEntityLength else { return nil }
            endIndex = text.index(after: endIndex)
        }
        let entity = text[entityStart..<endIndex]
        guard entity.hasPrefix("npub1") || entity.hasPrefix("nprofile1"),
              let hex = NostrProfileReference.pubkeyHex(fromBech32: String(entity))
        else { return nil }
        return Mention(accountIdHex: hex, endIndex: endIndex)
    }
}
