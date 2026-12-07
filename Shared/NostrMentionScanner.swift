import Foundation

/// Finds the canonical `@npub1…` mention handle the composer sends in plain
/// message text.
nonisolated enum NostrMentionScanner {
    private static let canonicalNpubLength = 63
    private static let underscoreScalar = UnicodeScalar("_")
    private static let slashScalar = UnicodeScalar("/")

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
}
