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
    private static let underscoreScalar = UnicodeScalar("_")
    private static let slashScalar = UnicodeScalar("/")

    struct Mention: Equatable {
        let accountIdHex: String
        let endIndex: String.Index
    }

    static func isBoundary(_ character: Character) -> Bool {
        !character.unicodeScalars.contains(where: { scalar in
            CharacterSet.alphanumerics.contains(scalar)
                || scalar == underscoreScalar
                || scalar == slashScalar
        })
    }

    static func leftBoundaryAllowsMention(at index: String.Index, in text: String) -> Bool {
        if index == text.startIndex { return true }
        return isBoundary(text[text.index(before: index)])
    }

    /// The canonical `@npub1…` handle at `atIndex`, which must hold the `@`.
    static func canonicalNpub(
        in text: String,
        at atIndex: String.Index
    ) -> (npub: String, endIndex: String.Index)? {
        guard text[atIndex] == "@" else { return nil }
        var endIndex = text.index(after: atIndex)
        var byteCount = 0
        while endIndex < text.endIndex, !isBoundary(text[endIndex]) {
            byteCount += text[endIndex].utf8.count
            guard byteCount <= canonicalNpubLength else { return nil }
            endIndex = text.index(after: endIndex)
        }
        let npub = String(text[text.index(after: atIndex)..<endIndex])
        guard byteCount == canonicalNpubLength,
              npub.hasPrefix("npub1"),
              NostrProfileReference.pubkeyHex(fromBech32: npub) != nil
        else { return nil }
        return (npub, endIndex)
    }

    /// Any profile mention starting at `index`: `@npub1…`, `nostr:npub1…`,
    /// `nostr:nprofile1…`, or either URI written after an `@`.
    static func mention(in text: String, at index: String.Index) -> Mention? {
        let character = text[index]
        guard character == "@" || character == "n",
              leftBoundaryAllowsMention(at: index, in: text)
        else { return nil }
        if character == "@" {
            if let match = canonicalNpub(in: text, at: index),
               let hex = NostrProfileReference.pubkeyHex(fromBech32: match.npub) {
                return Mention(accountIdHex: hex, endIndex: match.endIndex)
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
