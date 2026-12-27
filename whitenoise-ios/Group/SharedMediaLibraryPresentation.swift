import Foundation
import MarmotKit

/// Pure projection rules for the shared-media library: category split,
/// month grouping, and link extraction from message history.
nonisolated enum SharedMediaLibraryPresentation {
    static let linkScanMessageLimit = 2000
    static let linkScanPageLimit: UInt32 = 200

    enum Category: String, CaseIterable, Identifiable, Hashable, Sendable {
        case media
        case voice
        case files
        case links

        var id: String { rawValue }
    }

    static func voiceItems(from items: [GroupSharedMediaItem]) -> [GroupSharedMediaItem] {
        items.filter { $0.attachment.kind == .audio }
    }

    static func fileItems(from items: [GroupSharedMediaItem]) -> [GroupSharedMediaItem] {
        items.filter { !$0.isVisual && $0.attachment.kind != .audio }
    }

    // MARK: - Month sections

    struct MonthSection: Identifiable, Equatable {
        let id: String
        let title: String
        var items: [GroupSharedMediaItem]
    }

    private struct MonthFormatterKey: Hashable, Sendable {
        let calendar: Calendar
        let locale: Locale
    }

    private static let monthFormatters = BoundedFormatterCache<MonthFormatterKey, DateFormatter>(maxEntries: 8)

    private static func monthTitle(for date: Date, key: MonthFormatterKey) -> String {
        monthFormatters.withFormatter(for: key) {
            let formatter = DateFormatter()
            formatter.calendar = key.calendar
            formatter.timeZone = key.calendar.timeZone
            formatter.locale = key.locale
            formatter.setLocalizedDateFormatFromTemplate("MMMM y")
            return formatter
        } use: { formatter in
            formatter.string(from: date)
        }
    }

    /// Contiguous month sections preserve MDK order even when display dates move backward.
    static func monthSections(
        _ items: [GroupSharedMediaItem],
        calendar: Calendar = .current,
        locale: Locale = AppLanguage.currentLocale
    ) -> [MonthSection] {
        let calendar = calendar == .autoupdatingCurrent ? Calendar.current : calendar
        let formatterKey = MonthFormatterKey(
            calendar: calendar,
            locale: locale.formatterSnapshot
        )
        var sections: [MonthSection] = []
        var previousKey: String?
        for item in items {
            let date = item.timestamp > 0 ? Date(timeIntervalSince1970: TimeInterval(item.timestamp)) : nil
            let key: String
            if let date {
                let components = calendar.dateComponents([.year, .month], from: date)
                key = "\(components.year ?? 0)-\(components.month ?? 0)"
            } else {
                key = "undated"
            }
            if previousKey == key, !sections.isEmpty {
                sections[sections.count - 1].items.append(item)
            } else {
                let title = date.map { monthTitle(for: $0, key: formatterKey) } ?? L10n.string("Recent")
                sections.append(MonthSection(id: "\(key):\(item.id)", title: title, items: [item]))
                previousKey = key
            }
        }
        return sections
    }

    // MARK: - Links

    /// Minimal shape of a history record for link scanning, so the extraction
    /// rules stay testable without constructing full FFI records.
    struct LinkScanRecord: Equatable, Sendable {
        let messageIdHex: String
        let kind: UInt64
        let content: String
        let timelineAt: UInt64
        let isLinkEligible: Bool
        let markdown: MarkdownDocumentFfi?

        init(
            messageIdHex: String,
            kind: UInt64,
            content: String,
            timelineAt: UInt64,
            isLinkEligible: Bool? = nil,
            markdown: MarkdownDocumentFfi? = nil
        ) {
            self.messageIdHex = messageIdHex
            self.kind = kind
            self.content = content
            self.timelineAt = timelineAt
            self.isLinkEligible = isLinkEligible ?? (kind == SharedMediaLibraryPresentation.chatMessageKind)
            self.markdown = markdown
        }
    }

    /// True for regular kind-9 chat messages and NIP-22 kind-1111 thread replies
    /// that have a parent (which White Noise renders inline as chat activity).
    static func isLinkEligibleMessage(kind: UInt64, tags: [MessageTagFfi]) -> Bool {
        kind == MessageSemantics.kindChat
            || (kind == MessageSemantics.kindComment && MessageSemantics.isChatActivity(kind: kind, tags: tags))
    }

    struct LinkItem: Identifiable, Equatable, Sendable {
        let id: String
        let messageIdHex: String
        let urlString: String
        let display: String
        let timelineAt: UInt64
        /// True for internationalized (IDN) hosts — both `xn--` punycode and
        /// raw non-ASCII Unicode — so the view flags lookalike domains using
        /// the same rule as chat link confirmation.
        let hasInternationalizedHost: Bool
    }

    struct LinkScanCursor: Equatable, Sendable {
        let before: UInt64
        let beforeMessageId: String
    }

    struct LinkScanPage: Equatable, Sendable {
        let messages: [LinkScanRecord]
        let hasMoreBefore: Bool
    }

    struct LinkScanResult: Equatable, Sendable {
        let links: [LinkItem]
        let isTruncated: Bool
        let nextCursor: LinkScanCursor?
        let scannedMessageCount: Int

        init(
            links: [LinkItem],
            isTruncated: Bool,
            nextCursor: LinkScanCursor? = nil,
            scannedMessageCount: Int = 0
        ) {
            self.links = links
            self.isTruncated = isTruncated
            self.nextCursor = nextCursor
            self.scannedMessageCount = scannedMessageCount
        }
    }

    /// Preserves links and cursor progress collected before a mid-batch page
    /// fetch failure so callers can keep found links and retry from the failed
    /// cursor without losing work.
    struct LinkScanPartialError: Error {
        let partialResult: LinkScanResult
        let underlying: any Error
    }

    /// Walks ascending timeline pages backwards off the MainActor using each
    /// page's oldest (`.first`) row as the exclusive `before` cursor per MDK's
    /// pagination contract. Reverses each ascending page so extracted links
    /// preserve newest-first order. When `stopAfterFirstLink` is true (e.g.
    /// when voice or files are already present so a single link makes the row
    /// generic), stops immediately upon finding one link. Any other early stop
    /// while `hasMoreBefore` is true marks `isTruncated = true` and returns
    /// `nextCursor` whenever history can be continued from an advancing row.
    @concurrent
    static func scanLinks(
        messageLimit: Int = linkScanMessageLimit,
        stopAfterFirstLink: Bool = false,
        startingCursor: LinkScanCursor? = nil,
        fetchPage: @Sendable (_ before: UInt64?, _ beforeMessageId: String?) async throws -> LinkScanPage?
    ) async throws -> LinkScanResult? {
        var links: [LinkItem] = []
        var seen: Set<String> = []
        var scannedCount = 0
        var before: UInt64? = startingCursor?.before
        var beforeMessageId: String? = startingCursor?.beforeMessageId
        var truncated = false
        var nextCursor: LinkScanCursor?
        while true {
            try Task.checkCancellation()
            let page: LinkScanPage
            do {
                guard let fetched = try await fetchPage(before, beforeMessageId) else { return nil }
                page = fetched
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if scannedCount > 0 {
                    let resumeCursor: LinkScanCursor? = if let before, let beforeMessageId {
                        LinkScanCursor(before: before, beforeMessageId: beforeMessageId)
                    } else {
                        nil
                    }
                    throw LinkScanPartialError(
                        partialResult: LinkScanResult(
                            links: links,
                            isTruncated: true,
                            nextCursor: resumeCursor,
                            scannedMessageCount: scannedCount
                        ),
                        underlying: error
                    )
                }
                throw error
            }
            scannedCount += page.messages.count
            for record in page.messages.reversed() {
                appendLinks(from: record, into: &links, seen: &seen)
                if stopAfterFirstLink, !links.isEmpty {
                    return LinkScanResult(
                        links: [links[0]],
                        isTruncated: false,
                        nextCursor: nil,
                        scannedMessageCount: scannedCount
                    )
                }
            }
            guard page.hasMoreBefore else { break }
            let candidateCursor: LinkScanCursor?
            if let oldest = page.messages.first,
               before != oldest.timelineAt || beforeMessageId != oldest.messageIdHex {
                candidateCursor = LinkScanCursor(
                    before: oldest.timelineAt,
                    beforeMessageId: oldest.messageIdHex
                )
            } else {
                candidateCursor = nil
            }
            if scannedCount >= messageLimit {
                truncated = true
                nextCursor = candidateCursor
                break
            }
            guard let candidateCursor else {
                truncated = true
                nextCursor = nil
                break
            }
            before = candidateCursor.before
            beforeMessageId = candidateCursor.beforeMessageId
        }
        try Task.checkCancellation()
        return LinkScanResult(
            links: links,
            isTruncated: truncated,
            nextCursor: nextCursor,
            scannedMessageCount: scannedCount
        )
    }

    static let chatMessageKind: UInt64 = 9
    static let maxLinkLength = 2048
    static let maxFallbackScanCharacters = 131_072
    private static let maxMarkdownDepth = 32
    static let maxMarkdownNodes = 2000
    private static let trailingTrim = CharacterSet(charactersIn: ").,;:!?]}\"'>")
    private static let leadingTrim = CharacterSet(charactersIn: "([{<\"'")

    /// Extracts HTTP(S) and bare `www.` links from chat messages, newest-first
    /// input order preserved, deduplicated per message. Display text is
    /// sanitized and bounded; peer-controlled URLs are never rendered unbounded.
    static func linkItems(from records: [LinkScanRecord]) -> [LinkItem] {
        var results: [LinkItem] = []
        var seen: Set<String> = []
        for record in records {
            appendLinks(from: record, into: &results, seen: &seen)
        }
        return results
    }

    private static func appendLinks(
        from record: LinkScanRecord,
        into results: inout [LinkItem],
        seen: inout Set<String>
    ) {
        guard record.isLinkEligible else { return }
        if let markdown = record.markdown, !markdown.blocks.isEmpty {
            for urlString in markdownWebURLs(in: markdown) {
                appendLink(urlString, from: record, into: &results, seen: &seen)
            }
            if !markdown.truncated {
                return
            }
        }
        guard record.content.contains("://") || record.content.localizedCaseInsensitiveContains("www.") else { return }
        let scannable = stripMarkdownCode(from: record.content)
        guard scannable.contains("://") || scannable.localizedCaseInsensitiveContains("www.") else { return }
        for token in scannable.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            guard token.contains("://") || token.localizedCaseInsensitiveContains("www."),
                  let urlString = normalizedLink(String(token))
            else { continue }
            appendLink(urlString, from: record, into: &results, seen: &seen)
        }
    }

    /// Removes CommonMark fenced code blocks (`` ``` `` / `~~~`) and inline
    /// code spans in a single O(n) pass bounded by `maxFallbackScanCharacters`,
    /// so plain-text fallback extraction for truncated Markdown never lifts
    /// URLs out of code.
    private static func stripMarkdownCode(from content: String) -> String {
        let bounded: String
        if let limitIndex = content.index(
            content.startIndex,
            offsetBy: maxFallbackScanCharacters,
            limitedBy: content.endIndex
        ), limitIndex < content.endIndex {
            // Avoid slicing a URL mid-token when truncating oversized plaintext.
            let prefix = content[..<limitIndex]
            if let boundary = prefix.lastIndex(where: { $0.isWhitespace || $0.isNewline }) {
                bounded = String(prefix[..<boundary])
            } else {
                bounded = String(prefix)
            }
        } else {
            bounded = content
        }
        guard bounded.contains("`") || bounded.contains("~") else { return bounded }

        var openFence: (char: Character, length: Int, quoteDepth: Int)?
        var paragraphs: [String] = []
        var currentParagraph: [Substring] = []

        func flushParagraph() {
            guard !currentParagraph.isEmpty else { return }
            paragraphs.append(currentParagraph.joined(separator: "\n"))
            currentParagraph.removeAll(keepingCapacity: true)
        }

        for rawLine in bounded.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
            let prefix = stripFencePrefix(line)

            if let fence = openFence {
                if fence.quoteDepth > 0 && prefix.quoteDepth < fence.quoteDepth {
                    openFence = nil
                } else {
                    if isClosingFence(prefix.slice, char: fence.char, minLength: fence.length) {
                        openFence = nil
                    }
                    continue
                }
            }

            if let opening = openingFence(in: prefix.slice) {
                flushParagraph()
                openFence = (opening.char, opening.length, prefix.quoteDepth)
                continue
            }

            if line.allSatisfy({ $0 == " " || $0 == "\t" }) {
                flushParagraph()
            } else {
                currentParagraph.append(line)
            }
        }
        flushParagraph()

        return paragraphs.map(stripInlineCodeSpans).joined(separator: "\n")
    }

    /// Skips optional CommonMark blockquote markers and up to 3 leading spaces
    /// before checking for a code fence delimiter.
    private static func stripFencePrefix(_ line: Substring) -> (slice: Substring, quoteDepth: Int) {
        var index = line.startIndex
        var quoteDepth = 0
        while index < line.endIndex {
            var cursor = index
            var spaces = 0
            while cursor < line.endIndex, line[cursor] == " ", spaces < 3 {
                cursor = line.index(after: cursor)
                spaces += 1
            }
            if cursor < line.endIndex, line[cursor] == ">" {
                quoteDepth += 1
                cursor = line.index(after: cursor)
                if cursor < line.endIndex, line[cursor] == " " {
                    cursor = line.index(after: cursor)
                }
                index = cursor
            } else {
                return (line[cursor...], quoteDepth)
            }
        }
        return (line[index...], quoteDepth)
    }

    private static func openingFence(in slice: Substring) -> (char: Character, length: Int)? {
        guard let first = slice.first, first == "`" || first == "~" else { return nil }
        var cursor = slice.startIndex
        var count = 0
        while cursor < slice.endIndex, slice[cursor] == first {
            cursor = slice.index(after: cursor)
            count += 1
        }
        guard count >= 3 else { return nil }
        if first == "`", slice[cursor...].contains("`") {
            return nil
        }
        return (first, count)
    }

    private static func isClosingFence(_ slice: Substring, char: Character, minLength: Int) -> Bool {
        var cursor = slice.startIndex
        var count = 0
        while cursor < slice.endIndex, slice[cursor] == char {
            cursor = slice.index(after: cursor)
            count += 1
        }
        guard count >= minLength else { return false }
        return slice[cursor...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func stripInlineCodeSpans(in paragraph: String) -> String {
        guard paragraph.contains("`") else { return paragraph }
        var runs: [(start: String.Index, end: String.Index, length: Int, canOpen: Bool)] = []
        var positionsByLength: [Int: [Int]] = [:]

        var index = paragraph.startIndex
        while index < paragraph.endIndex {
            if paragraph[index] == "`" {
                let start = index
                var backslashes = 0
                var lookback = start
                while lookback > paragraph.startIndex {
                    lookback = paragraph.index(before: lookback)
                    if paragraph[lookback] == "\\" {
                        backslashes += 1
                    } else {
                        break
                    }
                }
                var length = 0
                while index < paragraph.endIndex, paragraph[index] == "`" {
                    index = paragraph.index(after: index)
                    length += 1
                }
                let runIndex = runs.count
                runs.append((start: start, end: index, length: length, canOpen: backslashes.isMultiple(of: 2)))
                positionsByLength[length, default: []].append(runIndex)
            } else {
                index = paragraph.index(after: index)
            }
        }

        guard runs.count >= 2 else { return paragraph }

        var output = ""
        output.reserveCapacity(paragraph.count)
        var cursorByLength: [Int: Int] = [:]
        var emitStart = paragraph.startIndex
        var runIndex = 0

        while runIndex < runs.count {
            guard runs[runIndex].canOpen else {
                runIndex += 1
                continue
            }
            let length = runs[runIndex].length
            let positions = positionsByLength[length] ?? []
            var positionCursor = cursorByLength[length, default: 0]
            while positionCursor < positions.count, positions[positionCursor] <= runIndex {
                positionCursor += 1
            }
            cursorByLength[length] = positionCursor

            if positionCursor < positions.count {
                let closingRunIndex = positions[positionCursor]
                cursorByLength[length] = positionCursor + 1
                output.append(contentsOf: paragraph[emitStart..<runs[runIndex].start])
                output.append(" ")
                emitStart = runs[closingRunIndex].end
                runIndex = closingRunIndex + 1
            } else {
                runIndex += 1
            }
        }
        output.append(contentsOf: paragraph[emitStart..<paragraph.endIndex])
        return output
    }

    private static func appendLink(
        _ urlString: String,
        from record: LinkScanRecord,
        into results: inout [LinkItem],
        seen: inout Set<String>
    ) {
        let dedupeKey = "\(record.messageIdHex)#\(urlString.lowercased())"
        guard seen.insert(dedupeKey).inserted else { return }
        let display = ContentSanitizer.compactSingleLine(urlString, maxLength: 120) ?? urlString
        let parsed = URL(string: urlString)
        let decodedHost = parsed?.host(percentEncoded: false) ?? ""
        let encodedHost = parsed?.host(percentEncoded: true) ?? ""
        let isIDN = MessageExternalLinkConfirmation.isInternationalizedHost(decodedHost)
            || MessageExternalLinkConfirmation.isInternationalizedHost(encodedHost)
        results.append(LinkItem(
            id: dedupeKey,
            messageIdHex: record.messageIdHex,
            urlString: urlString,
            display: display,
            timelineAt: record.timelineAt,
            hasInternationalizedHost: isIDN
        ))
    }

    private struct MarkdownWalkBudget {
        var remainingNodes = SharedMediaLibraryPresentation.maxMarkdownNodes

        mutating func consumeNode() -> Bool {
            guard remainingNodes > 0 else { return false }
            remainingNodes -= 1
            return true
        }
    }

    private static func markdownWebURLs(in document: MarkdownDocumentFfi) -> [String] {
        var urls: [String] = []
        var budget = MarkdownWalkBudget()
        collectMarkdownWebURLs(in: document.blocks, depth: 0, budget: &budget, into: &urls)
        return urls
    }

    private static func collectMarkdownWebURLs(
        in blocks: [MarkdownBlockFfi],
        depth: Int,
        budget: inout MarkdownWalkBudget,
        into urls: inout [String]
    ) {
        guard depth < maxMarkdownDepth else { return }
        for block in blocks {
            guard budget.consumeNode() else { return }
            switch block {
            case .paragraph(let inlines), .heading(_, let inlines):
                collectMarkdownWebURLs(in: inlines, depth: depth + 1, budget: &budget, into: &urls)
            case .blockQuote(let nested, _):
                collectMarkdownWebURLs(in: nested, depth: depth + 1, budget: &budget, into: &urls)
            case .listBlock(_, _, let items):
                for item in items {
                    guard budget.consumeNode() else { return }
                    collectMarkdownWebURLs(in: item.blocks, depth: depth + 1, budget: &budget, into: &urls)
                }
            case .table(_, let header, let rows):
                collectMarkdownTableRow(header, depth: depth + 1, budget: &budget, into: &urls)
                for row in rows {
                    guard budget.remainingNodes > 0 else { return }
                    collectMarkdownTableRow(row, depth: depth + 1, budget: &budget, into: &urls)
                }
            case .details(let summary, _, let body, _):
                collectMarkdownWebURLs(in: summary, depth: depth + 1, budget: &budget, into: &urls)
                collectMarkdownWebURLs(in: body, depth: depth + 1, budget: &budget, into: &urls)
            case .codeBlock, .thematicBreak, .mathBlock:
                break
            }
        }
    }

    private static func collectMarkdownTableRow(
        _ cells: [MarkdownTableCellFfi],
        depth: Int,
        budget: inout MarkdownWalkBudget,
        into urls: inout [String]
    ) {
        guard depth < maxMarkdownDepth, budget.consumeNode() else { return }
        for cell in cells {
            guard budget.consumeNode() else { return }
            collectMarkdownWebURLs(in: cell.inlines, depth: depth + 1, budget: &budget, into: &urls)
        }
    }

    private static func collectMarkdownWebURLs(
        in inlines: [MarkdownInlineFfi],
        depth: Int,
        budget: inout MarkdownWalkBudget,
        into urls: inout [String]
    ) {
        guard depth < maxMarkdownDepth else { return }
        for inline in inlines {
            guard budget.consumeNode() else { return }
            switch inline {
            case .link(_, _, let children, _, let verdict):
                if case .external(let raw, _, _) = verdict, let normalized = normalizedLink(raw) {
                    urls.append(normalized)
                }
                collectMarkdownWebURLs(in: children, depth: depth + 1, budget: &budget, into: &urls)
            case .autolink(_, _, _, let verdict):
                if case .external(let raw, _, _) = verdict, let normalized = normalizedLink(raw) {
                    urls.append(normalized)
                }
            case .emph(let children), .strong(let children), .strikethrough(let children):
                collectMarkdownWebURLs(in: children, depth: depth + 1, budget: &budget, into: &urls)
            case .text, .softBreak, .hardBreak, .code, .image, .math, .nostrMention, .nostrUri, .timestamp:
                break
            }
        }
    }

    /// Trims wrapping punctuation and validates shape: http(s) or bare `www.`
    /// (normalized to `https://`), a valid host, and a bounded length. The link
    /// must start the token, or be a Markdown destination starting right after
    /// `](` (`[x](https://…)` / `[x](www.…)`). A scheme or `www.` anywhere else
    /// in a token is not a link: `javascript:…//https://…` and
    /// `javascript:…//www.…` are rejected, not sliced down to their
    /// harmless-looking tail. Returns the cleaned URL string or nil.
    static func normalizedLink(_ raw: String) -> String? {
        guard raw.count <= maxLinkLength,
              raw.contains("://") || raw.localizedCaseInsensitiveContains("www.")
        else { return nil }
        var value = raw.trimmingCharacters(in: leadingTrim)
        if !startsWithWebScheme(value), !startsWithBareWWW(value), let destination = value.range(of: "](") {
            value = String(value[destination.upperBound...])
        }
        while let last = value.unicodeScalars.last, trailingTrim.contains(last) {
            value.removeLast()
        }
        let wasBareWWW = startsWithBareWWW(value)
        if wasBareWWW {
            value = "https://\(value)"
        }
        guard value.count <= maxLinkLength, startsWithWebScheme(value) else { return nil }
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        if wasBareWWW {
            guard isValidBareWWWHost(host) else { return nil }
        }
        return value
    }

    private static func startsWithWebScheme(_ value: String) -> Bool {
        let lowered = value.prefix(8).lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }

    private static func startsWithBareWWW(_ value: String) -> Bool {
        value.prefix(4).lowercased() == "www."
    }

    private static func isValidBareWWWHost(_ host: String) -> Bool {
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 3 && labels[0].lowercased() == "www" && labels.allSatisfy { !$0.isEmpty }
    }
}
