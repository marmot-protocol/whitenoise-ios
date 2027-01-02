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
        var collector = ReferenceCollector(limit: limit, plaintext: plaintext)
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
        }

        private struct IndexedAuthoredMatch {
            let location: Int
            let endLocation: Int
            let reference: NostrPublicEventReference
        }

        let limit: Int
        let plaintext: String?
        private(set) var references: [NostrPublicEventReference] = []
        private var seenStableIDs: Set<String> = []
        private var remainingNodes = NostrPublicEventReference.maxScanNodes
        private var sourceCursor: String.Index
        private var authoredMatchesByKey: [AuthoredFormKey: [IndexedAuthoredMatch]]?

        init(limit: Int, plaintext: String?) {
            self.limit = limit
            self.plaintext = plaintext
            self.sourceCursor = plaintext?.startIndex ?? "".startIndex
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
                case .codeBlock(_, let info, let content):
                    advanceSourceCursor(past: info)
                    advanceSourceCursor(past: content)
                case .mathBlock(let content):
                    advanceSourceCursor(past: content)
                case .thematicBreak:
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
                    advanceSourceCursor(past: content)
                case .emph(let children), .strong(let children), .strikethrough(let children):
                    walkInlines(children, depth: depth + 1)
                case .code(let content), .math(let content):
                    advanceSourceCursor(past: content)
                case .link(let dest, _, let children, _, _):
                    advanceSourceCursorThroughInlines(children, depth: depth + 1)
                    advanceSourceCursor(past: dest)
                case .image(let dest, _, let alt, _):
                    advanceSourceCursorThroughInlines(alt, depth: depth + 1)
                    advanceSourceCursor(past: dest)
                case .autolink(let url, _, _, _):
                    advanceSourceCursor(past: url)
                case .softBreak, .hardBreak, .timestamp:
                    break
                }
            }
        }

        private mutating func advanceSourceCursorThroughInlines(_ inlines: [MarkdownInlineFfi], depth: Int) {
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
            for inline in inlines {
                switch inline {
                case .text(let content), .code(let content), .math(let content):
                    advanceSourceCursor(past: content)
                case .emph(let children), .strong(let children), .strikethrough(let children):
                    advanceSourceCursorThroughInlines(children, depth: depth + 1)
                case .link(let dest, _, let children, _, _):
                    advanceSourceCursorThroughInlines(children, depth: depth + 1)
                    advanceSourceCursor(past: dest)
                case .image(let dest, _, let alt, _):
                    advanceSourceCursorThroughInlines(alt, depth: depth + 1)
                    advanceSourceCursor(past: dest)
                case .autolink(let url, _, _, _):
                    advanceSourceCursor(past: url)
                case .nostrUri(let entity):
                    advanceSourceCursor(pastCaseInsensitive: "nostr:\(entity.bech32)")
                case .nostrMention(let entity):
                    advanceSourceCursor(pastCaseInsensitive: entity.bech32)
                case .softBreak, .hardBreak, .timestamp:
                    break
                }
            }
        }

        private mutating func advanceSourceCursor(past snippet: String) {
            guard let plaintext, !snippet.isEmpty, sourceCursor < plaintext.endIndex else { return }
            if let range = plaintext.range(of: snippet, range: sourceCursor..<plaintext.endIndex) {
                sourceCursor = range.upperBound
                return
            }
            for line in snippet.split(whereSeparator: \.isNewline) where !line.isEmpty {
                guard sourceCursor < plaintext.endIndex else { return }
                if let range = plaintext.range(of: line, range: sourceCursor..<plaintext.endIndex) {
                    sourceCursor = range.upperBound
                }
            }
        }

        private mutating func advanceSourceCursor(pastCaseInsensitive snippet: String) {
            guard let plaintext, !snippet.isEmpty, sourceCursor < plaintext.endIndex else { return }
            if let range = plaintext.range(
                of: snippet,
                options: .caseInsensitive,
                range: sourceCursor..<plaintext.endIndex
            ) {
                sourceCursor = range.upperBound
            }
        }

        private mutating func appendEntity(_ entity: MarkdownNostrEntityFfi, defaultPrefix: String) {
            guard NostrPublicEventReferenceKind(hrp: entity.hrp) != nil else { return }
            let fallback = defaultPrefix + entity.bech32
            guard let entityParsed = NostrPublicEventReference.parse(fallback, allowInvalid: true) else { return }
            guard !seenStableIDs.contains(entityParsed.stableId) else { return }
            if let recovered = originalAuthoredForm(matching: entityParsed) {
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
            matching expected: NostrPublicEventReference
        ) -> NostrPublicEventReference? {
            guard let plaintext, !plaintext.isEmpty else {
                authoredMatchesByKey = [:]
                return nil
            }

            let key = AuthoredFormKey(bech32: expected.bech32, isValid: expected.isValid)
            let matchesByKey: [AuthoredFormKey: [IndexedAuthoredMatch]]
            if let cached = authoredMatchesByKey {
                matchesByKey = cached
            } else {
                // Scan the plaintext once per extraction into per-key location-sorted
                // matches so duplicate or rejected mixed-case tokens never cause
                // quadratic rescanning, while the monotonic `sourceCursor` skips
                // fenced/inline code and other non-visible Markdown spans.
                let nsText = plaintext as NSString
                let fullRange = NSRange(location: 0, length: nsText.length)
                let explicitMatches = Self.explicitNostrRegex.matches(in: plaintext, range: fullRange)
                let explicitRanges = explicitMatches.map(\.range)
                var index: [AuthoredFormKey: [IndexedAuthoredMatch]] = [:]

                func record(_ range: NSRange) {
                    let candidate = nsText.substring(with: range)
                    guard let parsed = NostrPublicEventReference.parse(candidate, allowInvalid: true) else { return }
                    let matchKey = AuthoredFormKey(bech32: parsed.bech32, isValid: parsed.isValid)
                    index[matchKey, default: []].append(
                        IndexedAuthoredMatch(
                            location: range.location,
                            endLocation: NSMaxRange(range),
                            reference: parsed
                        )
                    )
                }

                for match in explicitMatches {
                    record(match.range)
                }

                var explicitCursor = 0
                for match in Self.bareEventRegex.matches(in: plaintext, range: fullRange) {
                    while explicitCursor < explicitRanges.count,
                          NSMaxRange(explicitRanges[explicitCursor]) <= match.range.location {
                        explicitCursor += 1
                    }
                    if explicitCursor < explicitRanges.count,
                       NSIntersectionRange(explicitRanges[explicitCursor], match.range).length > 0 {
                        continue
                    }
                    record(match.range)
                }

                for key in index.keys {
                    index[key]?.sort { $0.location < $1.location }
                }

                authoredMatchesByKey = index
                matchesByKey = index
            }

            guard let candidates = matchesByKey[key], !candidates.isEmpty else { return nil }
            let cursorUTF16 = plaintext.utf16.distance(from: plaintext.startIndex, to: sourceCursor)

            // Binary search for the first occurrence at or after `sourceCursor` so
            // skipped examples in earlier code/math/link spans cannot supply the
            // authored spelling of a later visible occurrence.
            var low = 0
            var high = candidates.count
            while low < high {
                let mid = (low + high) / 2
                if candidates[mid].location < cursorUTF16 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }

            guard low < candidates.count else { return nil }
            let matched = candidates[low]
            if let endIndex = String.Index(utf16Offset: matched.endLocation, in: plaintext)
                .samePosition(in: plaintext),
               endIndex > sourceCursor {
                sourceCursor = endIndex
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
}
