import Foundation
import MarmotKit

// NIP-30 custom emoji. A kind-9 chat or kind-7 reaction names an image with
// `["emoji", shortcode, url]`; in Marmot that image is an ordinary encrypted
// attachment on the same event, matched by its `imeta` locator. The tag URL is
// only a matching key: it is never fetched. Everything here is pure so the
// sending follow-up can reuse the parser, matcher and catalog.

/// A NIP-30 shortcode, without its surrounding colons: ASCII letters, digits,
/// hyphens and underscores, bounded so peer text cannot make it unbounded.
nonisolated struct CustomEmojiShortcode: Hashable, Comparable, Sendable {
    static let maxLength = 64

    let name: String

    init?(_ raw: String) {
        guard (1...Self.maxLength).contains(raw.utf8.count),
              raw.utf8.allSatisfy(Self.isShortcodeByte)
        else { return nil }
        name = raw
    }

    fileprivate init(validatedName: String) {
        name = validatedName
    }

    /// Reaction content that is exactly `:shortcode:`.
    init?(reactionContent content: String) {
        guard content.utf8.count >= 3, content.utf8.count <= Self.maxLength + 2,
              content.hasPrefix(":"), content.hasSuffix(":")
        else { return nil }
        self.init(String(content.dropFirst().dropLast()))
    }

    /// The literal `:shortcode:` form shown when no image is available.
    var token: String { ":\(name):" }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.name < rhs.name }

    static func isShortcodeByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
        default: false
        }
    }

    static func isShortcodeCharacter(_ character: Character) -> Bool {
        guard character.utf8.count == 1, let byte = character.utf8.first else { return false }
        return isShortcodeByte(byte)
    }

    /// VoiceOver text for a reaction: a built-in's product name or the
    /// shortcode name for custom emoji, otherwise the sanitized reaction text.
    static func spokenReaction(_ content: String) -> String {
        Self(reactionContent: content).map(CustomEmojiBuiltins.spokenName) ?? ContentSanitizer.reactionEmoji(content)
    }
}

/// One well-formed NIP-30 `emoji` tag.
nonisolated struct CustomEmojiTag: Hashable, Sendable {
    let shortcode: CustomEmojiShortcode
    let url: String

    /// `["emoji", shortcode, url]` with an optional fourth emoji-set address.
    /// Anything else, including an empty or oversized URL, is malformed.
    init?(_ tag: MessageTagFfi) {
        let values = tag.values
        guard values.count >= 3, values.count <= 4, values[0] == "emoji",
              let shortcode = CustomEmojiShortcode(values[1])
        else { return nil }
        let url = values[2]
        guard !url.isEmpty, url.utf8.count <= ContentSanitizer.maxImageURLLength,
              url.trimmingCharacters(in: .whitespacesAndNewlines) == url
        else { return nil }
        self.shortcode = shortcode
        self.url = url
    }

    /// Well-formed tags in tag order. The first well-formed tag for a shortcode
    /// is authoritative; later duplicates are ignored, even when the first one
    /// names no attachment, so one event can never name two images.
    static func parse(_ tags: [MessageTagFfi]) -> [CustomEmojiTag] {
        var seen = Set<CustomEmojiShortcode>()
        var result: [CustomEmojiTag] = []
        for tag in tags {
            guard let parsed = CustomEmojiTag(tag), seen.insert(parsed.shortcode).inserted else { continue }
            result.append(parsed)
        }
        return result
    }
}

/// `:shortcode:` tokenizing for plain strings and attributed display runs.
nonisolated enum CustomEmojiText {
    enum Token: Equatable {
        case text(String)
        case emoji(CustomEmojiShortcode)
    }

    enum AttributedSegment: Equatable {
        case text(AttributedString)
        /// `original` keeps the run's own styling for the literal fallback.
        case emoji(CustomEmojiShortcode, original: AttributedString)
    }

    /// Character-offset ranges of `:shortcode:` tokens naming one of
    /// `resolvable`. Scans left to right; an unresolvable candidate does not
    /// consume its closing colon, so `:a:b:` still finds `:b:`.
    static func matches(
        in characters: [Character],
        resolvable: Set<CustomEmojiShortcode>
    ) -> [(range: Range<Int>, shortcode: CustomEmojiShortcode)] {
        guard !resolvable.isEmpty else { return [] }
        var result: [(range: Range<Int>, shortcode: CustomEmojiShortcode)] = []
        var index = 0
        while index < characters.count {
            guard characters[index] == ":" else {
                index += 1
                continue
            }
            var end = index + 1
            while end < characters.count, end - index - 1 <= CustomEmojiShortcode.maxLength,
                  CustomEmojiShortcode.isShortcodeCharacter(characters[end]) {
                end += 1
            }
            guard end < characters.count else { break }
            if characters[end] == ":" {
                let length = end - index - 1
                if length > 0, length <= CustomEmojiShortcode.maxLength {
                    let candidate = CustomEmojiShortcode(validatedName: String(characters[(index + 1)..<end]))
                    if resolvable.contains(candidate) {
                        result.append((index..<(end + 1), candidate))
                        index = end + 1
                        continue
                    }
                }
                index = end
            } else {
                index = end + 1
            }
        }
        return result
    }

    /// Scans `text` directly over UTF-8 bytes without materializing `[Character]`
    /// or building lookup dictionaries. Returns `String.Index` ranges of resolvable
    /// `:shortcode:` tokens.
    static func matches(
        in text: String,
        resolvable: Set<CustomEmojiShortcode>
    ) -> [(range: Range<String.Index>, shortcode: CustomEmojiShortcode)] {
        guard !resolvable.isEmpty, text.utf8.contains(0x3A) else { return [] }
        var result: [(range: Range<String.Index>, shortcode: CustomEmojiShortcode)] = []
        forEachMatch(in: text, resolvable: resolvable) { range, shortcode in
            result.append((range, shortcode))
            return true
        }
        return result
    }

    private static func forEachMatch(
        in text: String,
        resolvable: Set<CustomEmojiShortcode>,
        _ body: (Range<String.Index>, CustomEmojiShortcode) -> Bool
    ) {
        let utf8 = text.utf8
        let endOfUTF8 = utf8.endIndex
        var index = utf8.startIndex
        while index < endOfUTF8 {
            guard utf8[index] == 0x3A, index.samePosition(in: text) != nil else {
                index = utf8.index(after: index)
                continue
            }
            let nameStart = utf8.index(after: index)
            var end = nameStart
            var length = 0
            while end < endOfUTF8, length <= CustomEmojiShortcode.maxLength,
                  CustomEmojiShortcode.isShortcodeByte(utf8[end]) {
                end = utf8.index(after: end)
                length += 1
            }
            guard end < endOfUTF8 else { break }
            if utf8[end] == 0x3A {
                if length > 0, length <= CustomEmojiShortcode.maxLength {
                    let afterClose = utf8.index(after: end)
                    // An ASCII byte or end-of-string after `:` cannot form a combining
                    // cluster with `:`; check Swift grapheme boundaries only for non-ASCII.
                    let isStandaloneClose = afterClose == endOfUTF8
                        || utf8[afterClose] < 0x80
                        || text.index(after: end) == afterClose
                    if isStandaloneClose {
                        let candidate = CustomEmojiShortcode(validatedName: String(text[nameStart..<end]))
                        if resolvable.contains(candidate) {
                            guard body(index..<afterClose, candidate) else { return }
                            index = afterClose
                            continue
                        }
                    }
                }
                index = end
            } else {
                index = utf8.index(after: end)
            }
        }
    }

    /// Distinct resolvable shortcodes that occur in `text`.
    static func shortcodes(in text: String, among candidates: Set<CustomEmojiShortcode>) -> Set<CustomEmojiShortcode> {
        guard !candidates.isEmpty, text.utf8.contains(0x3A) else { return [] }
        var found = Set<CustomEmojiShortcode>()
        forEachMatch(in: text, resolvable: candidates) { _, shortcode in
            found.insert(shortcode)
            return found.count < candidates.count
        }
        return found
    }

    static func tokens(in text: String, resolvable: Set<CustomEmojiShortcode>) -> [Token] {
        guard !text.isEmpty else { return [] }
        guard !resolvable.isEmpty, text.utf8.contains(0x3A) else { return [.text(text)] }
        var tokens: [Token] = []
        var cursor = text.startIndex
        forEachMatch(in: text, resolvable: resolvable) { range, shortcode in
            if range.lowerBound > cursor {
                tokens.append(.text(String(text[cursor..<range.lowerBound])))
            }
            tokens.append(.emoji(shortcode))
            cursor = range.upperBound
            return true
        }
        if cursor < text.endIndex {
            tokens.append(.text(String(text[cursor...])))
        }
        return tokens
    }

    /// Splits a display run around resolvable shortcodes, preserving the
    /// attributes (links, emphasis, code) of every surrounding slice.
    static func segments(of attributed: AttributedString, resolvable: Set<CustomEmojiShortcode>) -> [AttributedSegment] {
        guard !resolvable.isEmpty, attributed.characters.contains(":") else { return [.text(attributed)] }
        let characters = Array(attributed.characters)
        let found = matches(in: characters, resolvable: resolvable)
        guard !found.isEmpty else { return [.text(attributed)] }
        func index(_ offset: Int) -> AttributedString.Index {
            attributed.characters.index(attributed.startIndex, offsetBy: offset)
        }
        var segments: [AttributedSegment] = []
        var cursor = 0
        for match in found {
            if match.range.lowerBound > cursor {
                segments.append(.text(AttributedString(attributed[index(cursor)..<index(match.range.lowerBound)])))
            }
            let original = AttributedString(attributed[index(match.range.lowerBound)..<index(match.range.upperBound)])
            segments.append(.emoji(match.shortcode, original: original))
            cursor = match.range.upperBound
        }
        if cursor < characters.count {
            segments.append(.text(AttributedString(attributed[index(cursor)...])))
        }
        return segments
    }
}

/// Inline custom emoji for one message row.
nonisolated struct CustomEmojiRowResolution: Equatable {
    /// Shortcode → the row's own accepted image attachment to draw inline.
    let inline: [CustomEmojiShortcode: MessageMediaAttachment]
    /// The row's attachments minus those drawn inline, for the media grid.
    let gridItems: [MessageMediaAttachment]
    /// Built-in shortcodes the displayed text uses that the row does not
    /// define itself, drawn from the app bundle.
    var builtin: Set<CustomEmojiShortcode> = []

    static let empty = Self(inline: [:], gridItems: [])

    func usesBuiltinArtwork(for shortcode: CustomEmojiShortcode) -> Bool {
        if builtin.contains(shortcode) { return true }
        guard let item = inline[shortcode], let builtIn = CustomEmojiBuiltins.builtin(shortcode) else { return false }
        if let reference = item.reference {
            return reference.plaintextSha256.lowercased() == builtIn.plaintextSha256
        }
        return item.localData == builtIn.data
    }

    var shortcodes: Set<CustomEmojiShortcode> { Set(inline.keys).union(builtin) }
    var isEmpty: Bool { inline.isEmpty && builtin.isEmpty }
}

nonisolated enum CustomEmojiResolver {
    /// Shortcode → the row's attachment whose `imeta` locator equals that
    /// shortcode's first well-formed `emoji` tag URL. Malformed tags and URLs
    /// without an attachment produce nothing, so those shortcodes stay text.
    static func candidates(
        tags: [MessageTagFfi],
        attachments: [MessageMediaAttachment]
    ) -> [CustomEmojiShortcode: MessageMediaAttachment] {
        guard !attachments.isEmpty else { return [:] }
        var result: [CustomEmojiShortcode: MessageMediaAttachment] = [:]
        for tag in CustomEmojiTag.parse(tags) {
            if let attachment = attachment(forURL: tag.url, in: attachments) {
                result[tag.shortcode] = attachment
            }
        }
        return result
    }

    /// Keeps the candidates whose `:shortcode:` occurs in the text the bubble
    /// actually displays. Only those are drawn inline and leave the media grid;
    /// a shortcode that appears only in a link destination, hidden metadata or
    /// budget-truncated content leaves its attachment in the grid.
    /// A row's own definition of a shortcode wins over a built-in one.
    static func claim(
        _ candidates: [CustomEmojiShortcode: MessageMediaAttachment],
        attachments: [MessageMediaAttachment],
        displayedRuns: [String],
        builtins: Set<CustomEmojiShortcode> = []
    ) -> CustomEmojiRowResolution {
        let names = Set(candidates.keys).union(builtins)
        guard !names.isEmpty else { return CustomEmojiRowResolution(inline: [:], gridItems: attachments) }
        var used = Set<CustomEmojiShortcode>()
        for run in displayedRuns where used.count < names.count && run.contains(":") {
            used.formUnion(CustomEmojiText.shortcodes(in: run, among: names))
        }
        let inline = candidates.filter { used.contains($0.key) }
        let builtin = used.intersection(builtins).subtracting(candidates.keys)
        let inlineIDs = Set(inline.values.map(\.id))
        return CustomEmojiRowResolution(inline: inline, gridItems: attachments.filter { !inlineIDs.contains($0.id) },
                                        builtin: builtin)
    }

    /// `candidates` then `claim` against one displayed string.
    static func resolve(
        text: String,
        tags: [MessageTagFfi],
        attachments: [MessageMediaAttachment],
        builtins: Set<CustomEmojiShortcode> = []
    ) -> CustomEmojiRowResolution {
        claim(candidates(tags: tags, attachments: attachments), attachments: attachments, displayedRuns: [text],
              builtins: builtins)
    }

    /// The first accepted, decodable image attachment carrying `url` as a
    /// locator. Rejected slots and unsafe locator sets never match.
    static func attachment(forURL url: String, in attachments: [MessageMediaAttachment]) -> MessageMediaAttachment? {
        attachments.first { item in
            guard item.rejectionKind == nil, item.isImage, let reference = item.reference else { return false }
            return reference.locators.contains { $0.value == url }
                && EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators)
        }
    }
}

/// The text runs a message bubble renders from prepared markdown blocks, the
/// same leaves `CustomEmojiTextComposer` replaces shortcodes in.
enum CustomEmojiDisplayText {
    static func containsColon(in blocks: [MarkdownDisplayBlock]) -> Bool {
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(let text), .codeBlock(let text, _):
                if text.characters.contains(":") { return true }
            case .blockQuote(let nested):
                if containsColon(in: nested) { return true }
            case .list(let items, _):
                if items.contains(where: { containsColon(in: $0.blocks) }) { return true }
            case .thematicBreak:
                break
            }
        }
        return false
    }

    static func runs(in blocks: [MarkdownDisplayBlock]) -> [String] {
        var runs: [String] = []
        func walk(_ blocks: [MarkdownDisplayBlock]) {
            for block in blocks {
                switch block {
                case .paragraph(let text), .heading(let text), .codeBlock(let text, _):
                    runs.append(String(text.characters))
                case .blockQuote(let nested):
                    walk(nested)
                case .list(let items, _):
                    items.forEach { walk($0.blocks) }
                case .thematicBreak:
                    break
                }
            }
        }
        walk(blocks)
        return runs
    }
}

/// One custom emoji the conversation already holds, with the encrypted
/// reference a sender can reuse (`sendTaggedMedia` / `reactWithMedia`).
nonisolated struct CustomEmojiCatalogEntry: Hashable {
    enum Source: Hashable {
        case message(messageIdHex: String, attachmentIndex: UInt32?)
        /// The image slot of a `:shortcode:` reaction, from `reactionAttachment`.
        case reaction(reactionMessageIdHex: String, attachmentIndex: UInt32)
    }

    let shortcode: CustomEmojiShortcode
    let reference: MediaAttachmentReferenceFfi
    let source: Source
}

nonisolated enum CustomEmojiCatalog {
    /// Message-inline emoji first, then any reaction entries, deduplicated by
    /// shortcode and plaintext digest (first seen wins), sorted by shortcode.
    static func merge(messages: [CustomEmojiCatalogEntry], reactions: [CustomEmojiCatalogEntry]) -> [CustomEmojiCatalogEntry] {
        var seen = Set<String>()
        var result: [CustomEmojiCatalogEntry] = []
        for entry in messages + reactions {
            let key = "\(entry.shortcode.name)|\(entry.reference.plaintextSha256.lowercased())"
            guard seen.insert(key).inserted else { continue }
            result.append(entry)
        }
        return result.enumerated()
            .sorted { $0.element.shortcode == $1.element.shortcode ? $0.offset < $1.offset : $0.element.shortcode < $1.element.shortcode }
            .map(\.element)
    }

    static func messageEntries(messageIdHex: String, resolution: CustomEmojiRowResolution) -> [CustomEmojiCatalogEntry] {
        resolution.inline.compactMap { shortcode, item in
            guard let reference = item.reference else { return nil }
            return CustomEmojiCatalogEntry(shortcode: shortcode, reference: reference,
                source: .message(messageIdHex: messageIdHex,
                    attachmentIndex: item.localTarget?.attachmentIndex ?? item.sourceHint?.slot))
        }
    }
}

/// Account, runtime and chat a custom emoji image belongs to. Results computed
/// under one scope are never shown under another.
nonisolated struct CustomEmojiScope: Hashable, Sendable {
    let accountRef: String
    let runtimeGeneration: Int
    let groupIdHex: String
}

/// Identity of one decoded inline emoji image: the scope it was read under,
/// the row-scoped attachment display id and the decoded pixel size.
nonisolated struct CustomEmojiImageKey: Hashable, Sendable {
    let scope: CustomEmojiScope
    let itemID: String
    let pixelSize: Int

    /// A late result is accepted only while its scope is still current.
    static func accepts(_ key: Self, currentScope: CustomEmojiScope?) -> Bool {
        key.scope == currentScope
    }
}

nonisolated enum CustomEmojiInlinePresentation {
    /// The loaded images a message body may show now: only those decoded under
    /// the current scope and size for the row's current inline attachments.
    /// Without a scope nothing shows and every shortcode stays literal text.
    /// Built-in images are bundled, not chat data, so they show without a
    /// scope too.
    static func images<Image>(
        for resolution: CustomEmojiRowResolution,
        loaded: [CustomEmojiImageKey: Image],
        scope: CustomEmojiScope?,
        pixelSize: Int,
        builtin: (CustomEmojiShortcode) -> Image? = { _ in nil }
    ) -> [CustomEmojiShortcode: Image] {
        var result: [CustomEmojiShortcode: Image] = [:]
        for shortcode in resolution.builtin {
            result[shortcode] = builtin(shortcode)
        }
        guard let scope else { return result }
        for (shortcode, item) in resolution.inline {
            if let image = loaded[CustomEmojiImageKey(scope: scope, itemID: item.id, pixelSize: pixelSize)] {
                result[shortcode] = image
            }
        }
        return result
    }
}
