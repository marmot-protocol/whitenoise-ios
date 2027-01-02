import Foundation
import MarmotKit

nonisolated enum NostrPublicEventReferenceKind: String, Hashable, Sendable {
    case note
    case nevent
    case naddr

    init?(hrp: MarkdownNostrHrpFfi) {
        switch hrp {
        case .note: self = .note
        case .nevent: self = .nevent
        case .naddr: self = .naddr
        case .npub, .nprofile, .nrelay: return nil
        }
    }
}

/// A Nostr public-event reference (`note`, `nevent`, or `naddr`) extracted from
/// a chat message. Keeps the exact original authored string for copying while
/// deriving a canonical `stableId` for cache lookup and deduplication.
nonisolated struct NostrPublicEventReference: Hashable, Identifiable, Sendable {
    static let maxCardsPerMessage = 3
    private static let maxScanNodes = 2000
    private static let maxReferenceBytes = 4096
    private static let compactThreshold = 28
    private static let compactPrefixLength = 14
    private static let compactSuffixLength = 7

    let authoredReference: String
    let bech32: String
    let kind: NostrPublicEventReferenceKind
    let stableId: String
    let isValid: Bool
    let eventIdHex: String?
    let authorPubkeyHex: String?
    let addressKind: UInt32?
    let identifier: String?

    var id: String { stableId }

    var compactLabel: String {
        guard bech32.count > Self.compactThreshold else { return bech32 }
        return "\(bech32.prefix(Self.compactPrefixLength))…\(bech32.suffix(Self.compactSuffixLength))"
    }

    // MARK: - Parsing

    /// Parses a `note1…`, `nevent1…`, or `naddr1…` reference (with or without
    /// a `nostr:` prefix). When `allowInvalid` is true, explicit references
    /// whose bech32 checksum or NIP-19 TLV payload is malformed are returned
    /// with `isValid == false` so the UI can show an invalid-reference card
    /// without making any relay request.
    static func parse(
        _ raw: String,
        allowInvalid: Bool = true
    ) -> NostrPublicEventReference? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxReferenceBytes else { return nil }

        let body: String
        let hasPrefix = hasCaseInsensitivePrefix(trimmed, "nostr:")
        if hasPrefix {
            body = String(trimmed.dropFirst("nostr:".count))
        } else {
            body = trimmed
        }
        guard !body.isEmpty else { return nil }

        let lowerBody = body.lowercased()
        let inferredKind: NostrPublicEventReferenceKind
        if lowerBody.hasPrefix("note1") {
            inferredKind = .note
        } else if lowerBody.hasPrefix("nevent1") {
            inferredKind = .nevent
        } else if lowerBody.hasPrefix("naddr1") {
            inferredKind = .naddr
        } else {
            return nil
        }

        if let decoded = decodeValidated(body: body, expectedKind: inferredKind) {
            return NostrPublicEventReference(
                authoredReference: trimmed,
                bech32: lowerBody,
                kind: inferredKind,
                stableId: decoded.stableId,
                isValid: true,
                eventIdHex: decoded.eventIdHex,
                authorPubkeyHex: decoded.authorPubkeyHex,
                addressKind: decoded.addressKind,
                identifier: decoded.identifier
            )
        }

        guard allowInvalid else { return nil }
        return NostrPublicEventReference(
            authoredReference: trimmed,
            bech32: lowerBody,
            kind: inferredKind,
            stableId: "invalid:\(lowerBody)",
            isValid: false,
            eventIdHex: nil,
            authorPubkeyHex: nil,
            addressKind: nil,
            identifier: nil
        )
    }

    // MARK: - Extraction from Markdown AST

    /// Extracts distinct public-event references (`note`, `nevent`, `naddr`) in
    /// reading order from a Rust-parsed markdown document, skipping code blocks,
    /// math blocks, and inline code. Falls back to scanning `plaintext` only
    /// when `document.blocks` is empty.
    static func extract(
        from document: MarkdownDocumentFfi,
        plaintext: String? = nil,
        limit: Int = maxCardsPerMessage
    ) -> [NostrPublicEventReference] {
        guard limit > 0 else { return [] }
        var indentedCodeLines: Set<String> = []
        if !document.blocks.isEmpty {
            collectIndentedCodeLines(in: document.blocks, into: &indentedCodeLines)
        }
        var collector = ReferenceCollector(
            limit: limit,
            plaintext: plaintext,
            indentedCodeLines: indentedCodeLines
        )
        if document.blocks.isEmpty, let plaintext, !plaintext.isEmpty {
            collector.scanText(plaintext)
        } else {
            collector.walkBlocks(document.blocks, depth: 0)
        }
        return collector.references
    }

    // MARK: - Private NIP-19 TLV Decoding

    private struct DecodedPayload {
        let stableId: String
        let eventIdHex: String?
        let authorPubkeyHex: String?
        let addressKind: UInt32?
        let identifier: String?
    }

    private static func decodeValidated(
        body: String,
        expectedKind: NostrPublicEventReferenceKind
    ) -> DecodedPayload? {
        guard let decoded = NostrProfileReference.bech32Decode(body),
              decoded.hrp == expectedKind.rawValue,
              let bytes = NostrProfileReference.convertBits(decoded.data, from: 5, to: 8, pad: false)
        else { return nil }

        switch expectedKind {
        case .note:
            guard bytes.count == 32 else { return nil }
            let hex = hexString(from: bytes)
            return DecodedPayload(
                stableId: "event:\(hex)",
                eventIdHex: hex,
                authorPubkeyHex: nil,
                addressKind: nil,
                identifier: nil
            )

        case .nevent:
            guard let entries = parseTLV(bytes) else { return nil }
            var eventIdHex: String?
            var authorPubkeyHex: String?
            var addressKind: UInt32?
            for (type, value) in entries {
                switch type {
                case 0:
                    guard value.count == 32, eventIdHex == nil else { return nil }
                    eventIdHex = hexString(from: value)
                case 1:
                    guard String(bytes: value, encoding: .utf8) != nil else { return nil }
                case 2:
                    guard value.count == 32, authorPubkeyHex == nil else { return nil }
                    authorPubkeyHex = hexString(from: value)
                case 3:
                    guard value.count == 4, addressKind == nil else { return nil }
                    addressKind = bigEndianUInt32(value)
                default:
                    break
                }
            }
            guard let eventIdHex else { return nil }
            return DecodedPayload(
                stableId: "event:\(eventIdHex)",
                eventIdHex: eventIdHex,
                authorPubkeyHex: authorPubkeyHex,
                addressKind: addressKind,
                identifier: nil
            )

        case .naddr:
            guard let entries = parseTLV(bytes) else { return nil }
            var identifier: String?
            var authorPubkeyHex: String?
            var addressKind: UInt32?
            for (type, value) in entries {
                switch type {
                case 0:
                    guard identifier == nil,
                          let decodedID = String(bytes: value, encoding: .utf8)
                    else { return nil }
                    identifier = decodedID
                case 1:
                    guard String(bytes: value, encoding: .utf8) != nil else { return nil }
                case 2:
                    guard value.count == 32, authorPubkeyHex == nil else { return nil }
                    authorPubkeyHex = hexString(from: value)
                case 3:
                    guard value.count == 4, addressKind == nil else { return nil }
                    addressKind = bigEndianUInt32(value)
                default:
                    break
                }
            }
            guard let identifier, let authorPubkeyHex, let addressKind else { return nil }
            return DecodedPayload(
                stableId: "addr:\(addressKind):\(authorPubkeyHex):\(identifier)",
                eventIdHex: nil,
                authorPubkeyHex: authorPubkeyHex,
                addressKind: addressKind,
                identifier: identifier
            )
        }
    }

    private static func parseTLV(_ bytes: [UInt8]) -> [(type: UInt8, value: [UInt8])]? {
        var entries: [(UInt8, [UInt8])] = []
        var offset = 0
        while offset < bytes.count {
            guard offset + 2 <= bytes.count else { return nil }
            let type = bytes[offset]
            let length = Int(bytes[offset + 1])
            offset += 2
            guard offset + length <= bytes.count else { return nil }
            let value = Array(bytes[offset..<(offset + length)])
            entries.append((type, value))
            offset += length
        }
        return entries
    }

    private static func bigEndianUInt32(_ bytes: [UInt8]) -> UInt32 {
        (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexString(from bytes: [UInt8]) -> String {
        let count = bytes.count * 2
        return String(unsafeUninitializedCapacity: count) { buffer in
            var offset = 0
            for byte in bytes {
                buffer[offset] = hexDigits[Int(byte >> 4)]
                buffer[offset + 1] = hexDigits[Int(byte & 0x0F)]
                offset += 2
            }
            return count
        }
    }

    private static func hasCaseInsensitivePrefix(_ string: String, _ prefix: String) -> Bool {
        guard string.utf8.count >= prefix.utf8.count else { return false }
        return zip(string.utf8, prefix.utf8).allSatisfy { lhs, rhs in
            let lowered = (lhs >= 0x41 && lhs <= 0x5A) ? (lhs | 0x20) : lhs
            return lowered == rhs
        }
    }

    // MARK: - AST Collector

    private struct ReferenceCollector {
        private static let explicitNostrRegex: NSRegularExpression = {
            try! NSRegularExpression(
                pattern: #"(?<![A-Za-z0-9_:/])nostr:(?:note|nevent|naddr)1[A-Za-z0-9]+"#,
                options: [.caseInsensitive]
            )
        }()

        private static let bareEventRegex: NSRegularExpression = {
            try! NSRegularExpression(
                pattern: #"(?<![A-Za-z0-9_:/])(?:note|nevent|naddr)1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{30,}"#,
                options: [.caseInsensitive]
            )
        }()

        private struct AuthoredFormKey: Hashable {
            let bech32: String
            let isValid: Bool
            let hasNostrPrefix: Bool
        }

        private struct IndexedAuthoredMatch {
            let location: Int
            let endLocation: Int
            let reference: NostrPublicEventReference
        }

        let limit: Int
        let plaintext: String?
        private let indentedCodeLines: Set<String>
        private(set) var references: [NostrPublicEventReference] = []
        private var seenStableIDs: Set<String> = []
        private var remainingNodes = NostrPublicEventReference.maxScanNodes
        private var lastConsumedUTF16Offset = 0
        private var authoredMatchesByKey: [AuthoredFormKey: [IndexedAuthoredMatch]]?

        init(limit: Int, plaintext: String?, indentedCodeLines: Set<String>) {
            self.limit = limit
            self.plaintext = plaintext
            self.indentedCodeLines = indentedCodeLines
        }

        private var canContinue: Bool {
            remainingNodes > 0 && references.count < limit
        }

        private mutating func consumeNode() -> Bool {
            guard canContinue else { return false }
            remainingNodes -= 1
            return true
        }

        mutating func walkBlocks(_ blocks: [MarkdownBlockFfi], depth: Int) {
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
            for block in blocks {
                guard consumeNode() else { return }
                switch block {
                case .paragraph(let inlines), .heading(_, let inlines):
                    walkInlines(inlines, depth: depth + 1)
                case .blockQuote(let inner, _):
                    walkBlocks(inner, depth: depth + 1)
                case .listBlock(_, _, let items):
                    for item in items {
                        guard consumeNode() else { return }
                        walkBlocks(item.blocks, depth: depth + 1)
                    }
                case .table(_, let header, let rows):
                    for cell in header {
                        guard consumeNode() else { return }
                        walkInlines(cell.inlines, depth: depth + 1)
                    }
                    for row in rows {
                        guard consumeNode() else { return }
                        for cell in row {
                            guard consumeNode() else { return }
                            walkInlines(cell.inlines, depth: depth + 1)
                        }
                    }
                case .details(let summary, _, let body, _):
                    walkInlines(summary, depth: depth + 1)
                    walkBlocks(body, depth: depth + 1)
                case .codeBlock, .mathBlock, .thematicBreak:
                    break
                }
            }
        }

        private mutating func walkInlines(_ inlines: [MarkdownInlineFfi], depth: Int) {
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
            for inline in inlines {
                guard consumeNode() else { return }
                switch inline {
                case .nostrUri(let entity):
                    appendEntity(entity, defaultPrefix: "nostr:")
                case .nostrMention(let entity):
                    appendEntity(entity, defaultPrefix: "")
                case .text(let content):
                    scanText(content)
                case .emph(let children), .strong(let children), .strikethrough(let children):
                    walkInlines(children, depth: depth + 1)
                case .code, .math, .link, .image, .autolink, .softBreak, .hardBreak, .timestamp:
                    break
                }
            }
        }

        private mutating func appendEntity(_ entity: MarkdownNostrEntityFfi, defaultPrefix: String) {
            guard NostrPublicEventReferenceKind(hrp: entity.hrp) != nil else { return }
            let fallback = defaultPrefix + entity.bech32
            guard let entityParsed = NostrPublicEventReference.parse(fallback, allowInvalid: true) else { return }
            guard !seenStableIDs.contains(entityParsed.stableId) else { return }
            if let recovered = originalAuthoredForm(
                matching: entityParsed,
                hasNostrPrefix: !defaultPrefix.isEmpty
            ) {
                append(recovered)
            } else {
                append(entityParsed)
            }
        }

        mutating func scanText(_ text: String) {
            guard canContinue, !text.isEmpty else { return }
            let nsText = text as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)

            struct CandidateMatch {
                let range: NSRange
                let allowInvalid: Bool
            }

            let explicitMatches = Self.explicitNostrRegex.matches(in: text, range: fullRange)
            let explicitRanges = explicitMatches.map(\.range)
            var candidates: [CandidateMatch] = explicitMatches.map {
                CandidateMatch(range: $0.range, allowInvalid: true)
            }

            for match in Self.bareEventRegex.matches(in: text, range: fullRange) {
                let overlapsExplicit = explicitRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
                guard !overlapsExplicit else { continue }
                candidates.append(CandidateMatch(range: match.range, allowInvalid: false))
            }

            candidates.sort { lhs, rhs in
                if lhs.range.location != rhs.range.location {
                    return lhs.range.location < rhs.range.location
                }
                return lhs.range.length > rhs.range.length
            }

            for candidate in candidates {
                guard canContinue else { return }
                let raw = nsText.substring(with: candidate.range)
                if let parsed = NostrPublicEventReference.parse(raw, allowInvalid: candidate.allowInvalid) {
                    append(parsed)
                }
            }
        }

        private mutating func originalAuthoredForm(
            matching expected: NostrPublicEventReference,
            hasNostrPrefix: Bool
        ) -> NostrPublicEventReference? {
            guard let plaintext, !plaintext.isEmpty else {
                authoredMatchesByKey = [:]
                return nil
            }

            let key = AuthoredFormKey(
                bech32: expected.bech32,
                isValid: expected.isValid,
                hasNostrPrefix: hasNostrPrefix
            )
            let matchesByKey: [AuthoredFormKey: [IndexedAuthoredMatch]]
            if let cached = authoredMatchesByKey {
                matchesByKey = cached
            } else {
                // Mask non-visible Markdown spans (fenced/indented code, math, HTML
                // comments, autolinks, inline/reference links & images including
                // titles, and link reference definitions anywhere in the document)
                // once in linear time, then index visible matches by key and offset.
                let visiblePlaintext = MarkdownVisibleSourceMask.mask(
                    plaintext,
                    indentedCodeLines: indentedCodeLines
                )
                let nsText = visiblePlaintext as NSString
                let fullRange = NSRange(location: 0, length: nsText.length)
                let explicitMatches = Self.explicitNostrRegex.matches(in: visiblePlaintext, range: fullRange)
                let explicitRanges = explicitMatches.map(\.range)
                var index: [AuthoredFormKey: [IndexedAuthoredMatch]] = [:]

                func record(_ range: NSRange, explicitPrefix: Bool) {
                    let candidate = nsText.substring(with: range)
                    guard let parsed = NostrPublicEventReference.parse(candidate, allowInvalid: true) else { return }
                    let matchKey = AuthoredFormKey(
                        bech32: parsed.bech32,
                        isValid: parsed.isValid,
                        hasNostrPrefix: explicitPrefix
                    )
                    index[matchKey, default: []].append(
                        IndexedAuthoredMatch(
                            location: range.location,
                            endLocation: NSMaxRange(range),
                            reference: parsed
                        )
                    )
                }

                for match in explicitMatches {
                    record(match.range, explicitPrefix: true)
                }

                var explicitCursor = 0
                for match in Self.bareEventRegex.matches(in: visiblePlaintext, range: fullRange) {
                    while explicitCursor < explicitRanges.count,
                          NSMaxRange(explicitRanges[explicitCursor]) <= match.range.location {
                        explicitCursor += 1
                    }
                    if explicitCursor < explicitRanges.count,
                       NSIntersectionRange(explicitRanges[explicitCursor], match.range).length > 0 {
                        continue
                    }
                    record(match.range, explicitPrefix: false)
                }

                for matchKey in index.keys {
                    index[matchKey]?.sort { $0.location < $1.location }
                }

                authoredMatchesByKey = index
                matchesByKey = index
            }

            guard let candidates = matchesByKey[key], !candidates.isEmpty else { return nil }

            var low = 0
            var high = candidates.count
            while low < high {
                let mid = (low + high) / 2
                if candidates[mid].location < lastConsumedUTF16Offset {
                    low = mid + 1
                } else {
                    high = mid
                }
            }

            guard low < candidates.count else { return nil }
            let matched = candidates[low]
            if matched.endLocation > lastConsumedUTF16Offset {
                lastConsumedUTF16Offset = matched.endLocation
            }
            return matched.reference
        }

        private mutating func append(_ reference: NostrPublicEventReference) {
            guard references.count < limit,
                  seenStableIDs.insert(reference.stableId).inserted
            else { return }
            references.append(reference)
        }
    }

    private static func collectIndentedCodeLines(
        in blocks: [MarkdownBlockFfi],
        depth: Int = 0,
        into lines: inout Set<String>
    ) {
        guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
        for block in blocks {
            switch block {
            case .codeBlock(let kind, _, let content):
                if kind == .indented {
                    for line in content.split(whereSeparator: \.isNewline) {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if !trimmed.isEmpty { lines.insert(trimmed) }
                    }
                }
            case .blockQuote(let inner, _):
                collectIndentedCodeLines(in: inner, depth: depth + 1, into: &lines)
            case .listBlock(_, _, let items):
                for item in items {
                    collectIndentedCodeLines(in: item.blocks, depth: depth + 1, into: &lines)
                }
            case .details(_, _, let body, _):
                collectIndentedCodeLines(in: body, depth: depth + 1, into: &lines)
            case .paragraph, .heading, .table, .mathBlock, .thematicBreak:
                break
            }
        }
    }

    /// Linear-time CommonMark/GFM visibility masker that blanks out non-visible
    /// spans (fenced/indented code, math blocks/spans, HTML comments, autolinks,
    /// link reference definitions, and inline/reference links & images including
    /// destinations and titles) while preserving UTF-16 offsets of visible text.
    private enum MarkdownVisibleSourceMask {
        private static let space: UInt16 = 0x0020
        private static let tab: UInt16 = 0x0009
        private static let lineFeed: UInt16 = 0x000A
        private static let carriageReturn: UInt16 = 0x000D
        private static let bang: UInt16 = 0x0021
        private static let doubleQuote: UInt16 = 0x0022
        private static let dollar: UInt16 = 0x0024
        private static let singleQuote: UInt16 = 0x0027
        private static let openParen: UInt16 = 0x0028
        private static let closeParen: UInt16 = 0x0029
        private static let hyphen: UInt16 = 0x002D
        private static let colon: UInt16 = 0x003A
        private static let lessThan: UInt16 = 0x003C
        private static let greaterThan: UInt16 = 0x003E
        private static let atSign: UInt16 = 0x0040
        private static let openBracket: UInt16 = 0x005B
        private static let backslash: UInt16 = 0x005C
        private static let closeBracket: UInt16 = 0x005D
        private static let backtick: UInt16 = 0x0060
        private static let tilde: UInt16 = 0x007E

        static func mask(_ plaintext: String, indentedCodeLines: Set<String>) -> String {
            var units = Array(plaintext.utf16)
            let definedLabels = maskBlockConstructs(in: &units, indentedCodeLines: indentedCodeLines)
            maskInlineConstructs(in: &units, definedReferenceLabels: definedLabels)
            return String(utf16CodeUnits: units, count: units.count)
        }

        private static func blank(_ start: Int, _ end: Int, in units: inout [UInt16]) {
            guard start < end else { return }
            for index in start..<min(end, units.count) {
                let unit = units[index]
                if unit != lineFeed && unit != carriageReturn {
                    units[index] = space
                }
            }
        }

        private struct LineRange {
            let start: Int
            let end: Int
            let nextLineStart: Int
        }

        private static func splitLines(_ units: [UInt16]) -> [LineRange] {
            var lines: [LineRange] = []
            var start = 0
            let count = units.count
            while start < count {
                var end = start
                while end < count && units[end] != lineFeed && units[end] != carriageReturn {
                    end += 1
                }
                var nextStart = end
                if nextStart < count && units[nextStart] == carriageReturn {
                    nextStart += 1
                }
                if nextStart < count && units[nextStart] == lineFeed {
                    nextStart += 1
                }
                lines.append(LineRange(start: start, end: end, nextLineStart: nextStart))
                start = nextStart
            }
            return lines
        }

        private static func maskBlockConstructs(
            in units: inout [UInt16],
            indentedCodeLines: Set<String>
        ) -> Set<String> {
            let lines = splitLines(units)
            var definedLabels: Set<String> = []
            var openFence: (char: UInt16, count: Int)?
            var inMathBlock = false
            var inHTMLComment = false
            var previousLineWasParagraph = false

            var lineIndex = 0
            while lineIndex < lines.count {
                let line = lines[lineIndex]
                let contentStart = skipBlockQuotePrefixes(from: line.start, limit: line.end, in: units)
                let firstNonSpace = skipHorizontalSpaces(from: contentStart, limit: line.end, in: units)
                let isBlank = firstNonSpace == line.end

                if let fence = openFence {
                    if isClosingFence(char: fence.char, minCount: fence.count, from: contentStart, limit: line.end, in: units) {
                        openFence = nil
                    }
                    blank(line.start, line.end, in: &units)
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if inMathBlock {
                    if lineEndsMathBlock(from: contentStart, limit: line.end, in: units) {
                        inMathBlock = false
                    }
                    blank(line.start, line.end, in: &units)
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if inHTMLComment {
                    if let closeEnd = findHTMLCommentEnd(from: line.start, limit: line.end, in: units) {
                        blank(line.start, closeEnd, in: &units)
                        inHTMLComment = false
                    } else {
                        blank(line.start, line.end, in: &units)
                    }
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if isBlank {
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if !previousLineWasParagraph,
                   !indentedCodeLines.isEmpty,
                   hasCodeIndent(from: contentStart, limit: line.end, in: units) {
                    let trimmed = String(utf16CodeUnits: Array(units[firstNonSpace..<line.end]), count: line.end - firstNonSpace)
                        .trimmingCharacters(in: .whitespaces)
                    if indentedCodeLines.contains(trimmed) {
                        blank(line.start, line.end, in: &units)
                        lineIndex += 1
                        continue
                    }
                }

                let blockCheckStart = skipOptionalListMarker(from: contentStart, limit: line.end, in: units)

                if let fence = parseOpeningFence(from: blockCheckStart, limit: line.end, in: units) {
                    blank(line.start, line.end, in: &units)
                    openFence = fence
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if let mathResult = parseOpeningMathBlock(from: blockCheckStart, limit: line.end, in: units) {
                    blank(line.start, mathResult.maskEnd, in: &units)
                    inMathBlock = !mathResult.closedOnSameLine
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if startsWithHTMLComment(from: contentStart, limit: line.end, in: units) {
                    if let closeEnd = findHTMLCommentEnd(from: firstNonSpace + 4, limit: line.end, in: units) {
                        blank(firstNonSpace, closeEnd, in: &units)
                    } else {
                        blank(line.start, line.end, in: &units)
                        inHTMLComment = true
                    }
                    previousLineWasParagraph = false
                    lineIndex += 1
                    continue
                }

                if !previousLineWasParagraph,
                   let def = parseLinkReferenceDefinition(from: contentStart, limit: line.end, in: units) {
                    definedLabels.insert(def.normalizedLabel)
                    blank(line.start, def.endOffset, in: &units)
                    while lineIndex < lines.count && lines[lineIndex].nextLineStart <= def.endOffset {
                        lineIndex += 1
                    }
                    if lineIndex < lines.count && lines[lineIndex].start < def.endOffset {
                        lineIndex += 1
                    }
                    previousLineWasParagraph = false
                    continue
                }

                previousLineWasParagraph = !isNonParagraphBlockStart(from: contentStart, limit: line.end, in: units)
                lineIndex += 1
            }

            return definedLabels
        }

        private static func maskInlineConstructs(
            in units: inout [UInt16],
            definedReferenceLabels: Set<String>
        ) {
            let count = units.count
            var index = 0
            var unmatchedBacktickLengths: Set<Int> = []

            while index < count {
                let unit = units[index]

                if unit == backslash {
                    if index + 1 < count && isASCIIPunctuation(units[index + 1]) {
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }

                if unit == backtick {
                    var runEnd = index
                    while runEnd < count && units[runEnd] == backtick {
                        runEnd += 1
                    }
                    let runLen = runEnd - index
                    if !unmatchedBacktickLengths.contains(runLen) {
                        if let closeEnd = findClosingBackticks(length: runLen, from: runEnd, in: units) {
                            blank(index, closeEnd, in: &units)
                            index = closeEnd
                            continue
                        }
                        unmatchedBacktickLengths.insert(runLen)
                    }
                    index = runEnd
                    continue
                }

                if unit == lessThan {
                    if index + 3 < count,
                       units[index + 1] == bang,
                       units[index + 2] == hyphen,
                       units[index + 3] == hyphen,
                       let closeEnd = findHTMLCommentEnd(from: index + 4, limit: count, in: units) {
                        blank(index, closeEnd, in: &units)
                        index = closeEnd
                        continue
                    }
                    if let autolinkEnd = parseAutolinkEnd(from: index, in: units) {
                        blank(index, autolinkEnd, in: &units)
                        index = autolinkEnd
                        continue
                    }
                    index += 1
                    continue
                }

                if unit == dollar {
                    if let mathEnd = parseInlineMathEnd(from: index, in: units) {
                        blank(index, mathEnd, in: &units)
                        index = mathEnd
                        continue
                    }
                    index += 1
                    continue
                }

                if unit == openBracket || (unit == bang && index + 1 < count && units[index + 1] == openBracket) {
                    let openIndex = unit == bang ? index + 1 : index
                    if let closeBracket = findClosingBracket(from: openIndex, in: units) {
                        if closeBracket + 1 < count && units[closeBracket + 1] == openParen,
                           let closeParen = parseInlineLinkTailEnd(from: closeBracket + 1, in: units) {
                            blank(index, closeParen, in: &units)
                            index = closeParen
                            continue
                        }
                        if closeBracket + 1 < count && units[closeBracket + 1] == openBracket,
                           let ref = parseBracketLabel(from: closeBracket + 1, in: units) {
                            let labelKey = ref.normalizedLabel.isEmpty
                                ? normalizeLabel(openIndex + 1, closeBracket, in: units)
                                : ref.normalizedLabel
                            if !labelKey.isEmpty && definedReferenceLabels.contains(labelKey) {
                                blank(index, ref.endOffset, in: &units)
                                index = ref.endOffset
                                continue
                            }
                        } else {
                            let shortcutKey = normalizeLabel(openIndex + 1, closeBracket, in: units)
                            if !shortcutKey.isEmpty && definedReferenceLabels.contains(shortcutKey) {
                                blank(index, closeBracket + 1, in: &units)
                                index = closeBracket + 1
                                continue
                            }
                        }
                    }
                    index += 1
                    continue
                }

                index += 1
            }
        }

        // MARK: - Block helpers

        private static func skipBlockQuotePrefixes(from start: Int, limit: Int, in units: [UInt16]) -> Int {
            var index = start
            while index < limit {
                var probe = index
                var spaces = 0
                while probe < limit && units[probe] == space && spaces < 3 {
                    probe += 1
                    spaces += 1
                }
                guard probe < limit && units[probe] == greaterThan else { break }
                probe += 1
                if probe < limit && (units[probe] == space || units[probe] == tab) {
                    probe += 1
                }
                index = probe
            }
            return index
        }

        private static func skipHorizontalSpaces(from start: Int, limit: Int, in units: [UInt16]) -> Int {
            var index = start
            while index < limit && (units[index] == space || units[index] == tab) {
                index += 1
            }
            return index
        }

        private static func skipUpToThreeSpaces(from start: Int, limit: Int, in units: [UInt16]) -> Int? {
            var index = start
            var spaces = 0
            while index < limit && units[index] == space {
                spaces += 1
                if spaces > 3 { return nil }
                index += 1
            }
            if index < limit && units[index] == tab { return nil }
            return index
        }

        private static func hasCodeIndent(from start: Int, limit: Int, in units: [UInt16]) -> Bool {
            var index = start
            var columns = 0
            while index < limit && columns < 4 {
                if units[index] == space {
                    columns += 1
                } else if units[index] == tab {
                    columns += 4
                } else {
                    break
                }
                index += 1
            }
            return columns >= 4
        }

        private static func skipOptionalListMarker(from start: Int, limit: Int, in units: [UInt16]) -> Int {
            guard var index = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  index < limit else { return start }
            let unit = units[index]
            if unit == hyphen || unit == 0x002A /* '*' */ || unit == 0x002B /* '+' */ {
                if index + 1 < limit && (units[index + 1] == space || units[index + 1] == tab) {
                    return skipHorizontalSpaces(from: index + 1, limit: limit, in: units)
                }
            } else if unit >= 0x0030 && unit <= 0x0039 {
                var digits = 0
                while index < limit && units[index] >= 0x0030 && units[index] <= 0x0039 && digits < 9 {
                    index += 1
                    digits += 1
                }
                if index < limit && (units[index] == 0x002E /* '.' */ || units[index] == closeParen),
                   index + 1 < limit && (units[index + 1] == space || units[index + 1] == tab) {
                    return skipHorizontalSpaces(from: index + 1, limit: limit, in: units)
                }
            }
            return start
        }

        private static func parseOpeningFence(
            from start: Int,
            limit: Int,
            in units: [UInt16]
        ) -> (char: UInt16, count: Int)? {
            guard let first = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  first < limit else { return nil }
            let char = units[first]
            guard char == backtick || char == tilde else { return nil }
            var index = first
            while index < limit && units[index] == char {
                index += 1
            }
            let count = index - first
            guard count >= 3 else { return nil }
            if char == backtick {
                for probe in index..<limit where units[probe] == backtick {
                    return nil
                }
            }
            return (char, count)
        }

        private static func isClosingFence(
            char: UInt16,
            minCount: Int,
            from start: Int,
            limit: Int,
            in units: [UInt16]
        ) -> Bool {
            guard let first = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  first < limit else { return false }
            var index = first
            while index < limit && units[index] == char {
                index += 1
            }
            guard index - first >= minCount else { return false }
            return skipHorizontalSpaces(from: index, limit: limit, in: units) == limit
        }

        private static func parseOpeningMathBlock(
            from start: Int,
            limit: Int,
            in units: [UInt16]
        ) -> (maskEnd: Int, closedOnSameLine: Bool)? {
            guard let first = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  first + 1 < limit,
                  units[first] == dollar,
                  units[first + 1] == dollar else { return nil }
            var probe = first + 2
            while probe + 1 < limit {
                if units[probe] == backslash {
                    probe += 2
                    continue
                }
                if units[probe] == dollar && units[probe + 1] == dollar {
                    return (probe + 2, true)
                }
                probe += 1
            }
            return (limit, false)
        }

        private static func lineEndsMathBlock(from start: Int, limit: Int, in units: [UInt16]) -> Bool {
            var end = limit
            while end > start && (units[end - 1] == space || units[end - 1] == tab) {
                end -= 1
            }
            return end - start >= 2 && units[end - 1] == dollar && units[end - 2] == dollar
        }

        private static func startsWithHTMLComment(from start: Int, limit: Int, in units: [UInt16]) -> Bool {
            guard let first = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  first + 3 < limit else { return false }
            return units[first] == lessThan
                && units[first + 1] == bang
                && units[first + 2] == hyphen
                && units[first + 3] == hyphen
        }

        private static func findHTMLCommentEnd(from start: Int, limit: Int, in units: [UInt16]) -> Int? {
            var index = start
            while index + 2 < limit {
                if units[index] == hyphen && units[index + 1] == hyphen && units[index + 2] == greaterThan {
                    return index + 3
                }
                index += 1
            }
            return nil
        }

        private static func isNonParagraphBlockStart(from start: Int, limit: Int, in units: [UInt16]) -> Bool {
            guard let first = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  first < limit else { return false }
            let unit = units[first]
            if unit == 0x0023 /* '#' */ { return true }
            if unit == hyphen || unit == 0x002A /* '*' */ || unit == 0x005F /* '_' */ {
                var count = 0
                var probe = first
                while probe < limit {
                    if units[probe] == unit {
                        count += 1
                    } else if units[probe] != space && units[probe] != tab {
                        return false
                    }
                    probe += 1
                }
                return count >= 3
            }
            return false
        }

        private struct LinkRefDef {
            let normalizedLabel: String
            let endOffset: Int
        }

        private static func parseLinkReferenceDefinition(
            from start: Int,
            limit: Int,
            in units: [UInt16]
        ) -> LinkRefDef? {
            guard let openIndex = skipUpToThreeSpaces(from: start, limit: limit, in: units),
                  openIndex < limit,
                  units[openIndex] == openBracket else { return nil }
            guard let label = parseBracketLabel(from: openIndex, in: units),
                  !label.normalizedLabel.isEmpty,
                  label.endOffset < units.count,
                  units[label.endOffset] == colon else { return nil }

            let afterColon = skipOptionalSpacesAndSingleNewline(from: label.endOffset + 1, in: units)
            guard let destEnd = parseLinkDestinationEnd(from: afterColon, allowEmpty: false, in: units) else {
                return nil
            }

            let afterDestHorizontal = skipHorizontalSpaces(from: destEnd, limit: units.count, in: units)
            let destLineEnd = endOfCurrentLine(from: afterDestHorizontal, in: units)
            let hasOnlyDestOnLine = afterDestHorizontal == destLineEnd

            let titleProbe = skipOptionalSpacesAndSingleNewline(from: destEnd, in: units)
            if titleProbe > destEnd,
               let titleEnd = parseLinkTitleEnd(from: titleProbe, in: units) {
                let afterTitleHorizontal = skipHorizontalSpaces(from: titleEnd, limit: units.count, in: units)
                let titleLineEnd = endOfCurrentLine(from: afterTitleHorizontal, in: units)
                if afterTitleHorizontal == titleLineEnd {
                    return LinkRefDef(normalizedLabel: label.normalizedLabel, endOffset: titleLineEnd)
                }
            }

            guard hasOnlyDestOnLine else { return nil }
            return LinkRefDef(normalizedLabel: label.normalizedLabel, endOffset: destLineEnd)
        }

        // MARK: - Inline helpers

        private static func findClosingBackticks(length: Int, from start: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            var index = start
            while index < count {
                if units[index] == backtick {
                    var runEnd = index
                    while runEnd < count && units[runEnd] == backtick {
                        runEnd += 1
                    }
                    if runEnd - index == length {
                        return runEnd
                    }
                    index = runEnd
                } else {
                    index += 1
                }
            }
            return nil
        }

        private static func parseAutolinkEnd(from openIndex: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            var index = openIndex + 1
            guard index < count else { return nil }
            var sawColon = false
            var sawAt = false
            var schemeLen = 0
            while index < count {
                let unit = units[index]
                if unit == greaterThan {
                    let bodyLen = index - (openIndex + 1)
                    guard bodyLen >= 3, sawColon || sawAt else { return nil }
                    return index + 1
                }
                if unit <= space || unit == lessThan {
                    return nil
                }
                if !sawColon {
                    if unit == colon {
                        guard schemeLen >= 2 && schemeLen <= 32 else { return nil }
                        sawColon = true
                    } else if isSchemeChar(unit, isFirst: schemeLen == 0) {
                        schemeLen += 1
                    } else {
                        schemeLen = -1
                    }
                }
                if unit == atSign {
                    sawAt = true
                }
                index += 1
            }
            return nil
        }

        private static func parseInlineMathEnd(from openIndex: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            guard openIndex + 1 < count else { return nil }
            let first = units[openIndex + 1]
            guard first != dollar && first != space && first != tab && first != lineFeed && first != carriageReturn else {
                return nil
            }
            var index = openIndex + 1
            var prevWasNewline = false
            while index < count {
                let unit = units[index]
                if unit == backslash {
                    index += 2
                    prevWasNewline = false
                    continue
                }
                if unit == lineFeed || unit == carriageReturn {
                    if prevWasNewline { return nil }
                    if unit == carriageReturn && index + 1 < count && units[index + 1] == lineFeed {
                        index += 1
                    }
                    prevWasNewline = true
                    index += 1
                    continue
                }
                if unit == dollar {
                    let prev = units[index - 1]
                    let nextIsDollar = index + 1 < count && units[index + 1] == dollar
                    if !nextIsDollar && prev != space && prev != tab && prev != lineFeed && prev != carriageReturn {
                        return index + 1
                    }
                    return nil
                }
                if unit != space && unit != tab {
                    prevWasNewline = false
                }
                index += 1
            }
            return nil
        }

        private static func findClosingBracket(from openIndex: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            var index = openIndex + 1
            var depth = 1
            var sawBlankLine = false
            while index < count {
                let unit = units[index]
                if unit == backslash {
                    index += 2
                    sawBlankLine = false
                    continue
                }
                if unit == backtick {
                    var runEnd = index
                    while runEnd < count && units[runEnd] == backtick {
                        runEnd += 1
                    }
                    if let closeEnd = findClosingBackticks(length: runEnd - index, from: runEnd, in: units) {
                        index = closeEnd
                    } else {
                        index = runEnd
                    }
                    sawBlankLine = false
                    continue
                }
                if unit == lineFeed || unit == carriageReturn {
                    if unit == carriageReturn && index + 1 < count && units[index + 1] == lineFeed {
                        index += 1
                    }
                    if sawBlankLine { return nil }
                    sawBlankLine = true
                    index += 1
                    continue
                }
                if unit != space && unit != tab && unit != greaterThan {
                    sawBlankLine = false
                }
                if unit == openBracket {
                    depth += 1
                } else if unit == closeBracket {
                    depth -= 1
                    if depth == 0 { return index }
                }
                index += 1
            }
            return nil
        }

        private static func parseInlineLinkTailEnd(from openParenIndex: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            var index = skipOptionalSpacesAndSingleNewline(from: openParenIndex + 1, in: units)
            guard index < count else { return nil }
            if units[index] == closeParen {
                return index + 1
            }
            guard let destEnd = parseLinkDestinationEnd(from: index, allowEmpty: true, in: units) else {
                return nil
            }
            index = skipOptionalSpacesAndSingleNewline(from: destEnd, in: units)
            guard index < count else { return nil }
            if units[index] == closeParen {
                return index + 1
            }
            guard index > destEnd,
                  let titleEnd = parseLinkTitleEnd(from: index, in: units) else {
                return nil
            }
            index = skipOptionalSpacesAndSingleNewline(from: titleEnd, in: units)
            guard index < count && units[index] == closeParen else { return nil }
            return index + 1
        }

        private static func parseLinkDestinationEnd(
            from start: Int,
            allowEmpty: Bool,
            in units: [UInt16]
        ) -> Int? {
            let count = units.count
            guard start < count else { return allowEmpty ? start : nil }
            if units[start] == lessThan {
                var index = start + 1
                while index < count {
                    let unit = units[index]
                    if unit == backslash {
                        index += 2
                        continue
                    }
                    if unit == greaterThan {
                        return index + 1
                    }
                    if unit == lessThan || unit == lineFeed || unit == carriageReturn {
                        return nil
                    }
                    index += 1
                }
                return nil
            }

            var index = start
            var parenDepth = 0
            while index < count {
                let unit = units[index]
                if unit == backslash {
                    if index + 1 < count && isASCIIPunctuation(units[index + 1]) {
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                if unit <= space {
                    break
                }
                if unit == openParen {
                    parenDepth += 1
                    if parenDepth > 32 { return nil }
                } else if unit == closeParen {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                }
                index += 1
            }
            guard parenDepth == 0 else { return nil }
            if index == start && !allowEmpty { return nil }
            return index
        }

        private static func parseLinkTitleEnd(from start: Int, in units: [UInt16]) -> Int? {
            let count = units.count
            guard start < count else { return nil }
            let openQuote = units[start]
            let closeQuote: UInt16
            switch openQuote {
            case doubleQuote: closeQuote = doubleQuote
            case singleQuote: closeQuote = singleQuote
            case openParen: closeQuote = closeParen
            default: return nil
            }
            var index = start + 1
            var sawBlankLine = false
            while index < count {
                let unit = units[index]
                if unit == backslash {
                    index += 2
                    sawBlankLine = false
                    continue
                }
                if openQuote == openParen && unit == openParen {
                    return nil
                }
                if unit == closeQuote {
                    return index + 1
                }
                if unit == lineFeed || unit == carriageReturn {
                    if unit == carriageReturn && index + 1 < count && units[index + 1] == lineFeed {
                        index += 1
                    }
                    if sawBlankLine { return nil }
                    sawBlankLine = true
                    index += 1
                    continue
                }
                if unit != space && unit != tab && unit != greaterThan {
                    sawBlankLine = false
                }
                index += 1
            }
            return nil
        }

        private struct BracketLabel {
            let normalizedLabel: String
            let endOffset: Int
        }

        private static func parseBracketLabel(from openIndex: Int, in units: [UInt16]) -> BracketLabel? {
            let count = units.count
            guard openIndex < count && units[openIndex] == openBracket else { return nil }
            var index = openIndex + 1
            var charCount = 0
            var sawBlankLine = false
            while index < count && charCount <= 999 {
                let unit = units[index]
                if unit == backslash {
                    index += 2
                    charCount += 2
                    sawBlankLine = false
                    continue
                }
                if unit == openBracket {
                    return nil
                }
                if unit == closeBracket {
                    return BracketLabel(
                        normalizedLabel: normalizeLabel(openIndex + 1, index, in: units),
                        endOffset: index + 1
                    )
                }
                if unit == lineFeed || unit == carriageReturn {
                    if unit == carriageReturn && index + 1 < count && units[index + 1] == lineFeed {
                        index += 1
                    }
                    if sawBlankLine { return nil }
                    sawBlankLine = true
                    index += 1
                    charCount += 1
                    continue
                }
                if unit != space && unit != tab && unit != greaterThan {
                    sawBlankLine = false
                }
                index += 1
                charCount += 1
            }
            return nil
        }

        private static func normalizeLabel(_ start: Int, _ end: Int, in units: [UInt16]) -> String {
            guard start < end else { return "" }
            let raw = String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
            let collapsed = raw
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            return collapsed.lowercased()
        }

        private static func skipOptionalSpacesAndSingleNewline(from start: Int, in units: [UInt16]) -> Int {
            let count = units.count
            var index = skipHorizontalSpaces(from: start, limit: count, in: units)
            if index < count && (units[index] == lineFeed || units[index] == carriageReturn) {
                if units[index] == carriageReturn && index + 1 < count && units[index + 1] == lineFeed {
                    index += 2
                } else {
                    index += 1
                }
                index = skipBlockQuotePrefixes(from: index, limit: count, in: units)
                index = skipHorizontalSpaces(from: index, limit: count, in: units)
            }
            return index
        }

        private static func endOfCurrentLine(from start: Int, in units: [UInt16]) -> Int {
            let count = units.count
            var index = start
            while index < count && units[index] != lineFeed && units[index] != carriageReturn {
                index += 1
            }
            return index
        }

        private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
            (unit >= 0x21 && unit <= 0x2F)
                || (unit >= 0x3A && unit <= 0x40)
                || (unit >= 0x5B && unit <= 0x60)
                || (unit >= 0x7B && unit <= 0x7E)
        }

        private static func isSchemeChar(_ unit: UInt16, isFirst: Bool) -> Bool {
            let isLetter = (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A)
            if isFirst { return isLetter }
            let isDigit = unit >= 0x30 && unit <= 0x39
            return isLetter || isDigit || unit == 0x2B /* '+' */ || unit == 0x2D /* '-' */ || unit == 0x2E /* '.' */
        }
    }
}
