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
            locale: locale == .autoupdatingCurrent ? .current : locale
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

        init(
            messageIdHex: String,
            kind: UInt64,
            content: String,
            timelineAt: UInt64,
            isLinkEligible: Bool? = nil
        ) {
            self.messageIdHex = messageIdHex
            self.kind = kind
            self.content = content
            self.timelineAt = timelineAt
            self.isLinkEligible = isLinkEligible ?? (kind == SharedMediaLibraryPresentation.chatMessageKind)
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

    struct LinkScanPage: Equatable, Sendable {
        let messages: [LinkScanRecord]
        let hasMoreBefore: Bool
    }

    struct LinkScanResult: Equatable, Sendable {
        let links: [LinkItem]
        let isTruncated: Bool
    }

    /// Walks ascending timeline pages backwards off the MainActor using each
    /// page's oldest (`.first`) row as the exclusive `before` cursor per MDK's
    /// pagination contract. Reverses each ascending page so extracted links
    /// preserve newest-first order. When `stopAfterFirstLink` is true (e.g.
    /// when voice or files are already present so a single link makes the row
    /// generic), stops immediately upon finding one link. Any other early stop
    /// while `hasMoreBefore` is true marks `isTruncated = true`.
    @concurrent
    static func scanLinks(
        messageLimit: Int = linkScanMessageLimit,
        stopAfterFirstLink: Bool = false,
        fetchPage: @Sendable (_ before: UInt64?, _ beforeMessageId: String?) async throws -> LinkScanPage?
    ) async throws -> LinkScanResult? {
        var links: [LinkItem] = []
        var seen: Set<String> = []
        var scannedCount = 0
        var before: UInt64?
        var beforeMessageId: String?
        var truncated = false
        while true {
            try Task.checkCancellation()
            guard let page = try await fetchPage(before, beforeMessageId) else { return nil }
            scannedCount += page.messages.count
            for record in page.messages.reversed() {
                appendLinks(from: record, into: &links, seen: &seen)
                if stopAfterFirstLink, !links.isEmpty {
                    return LinkScanResult(links: [links[0]], isTruncated: false)
                }
            }
            guard page.hasMoreBefore else { break }
            if scannedCount >= messageLimit {
                truncated = true
                break
            }
            guard let oldest = page.messages.first else {
                truncated = true
                break
            }
            let nextBefore = oldest.timelineAt
            let nextBeforeMessageId = oldest.messageIdHex
            if before == nextBefore, beforeMessageId == nextBeforeMessageId {
                truncated = true
                break
            }
            before = nextBefore
            beforeMessageId = nextBeforeMessageId
        }
        try Task.checkCancellation()
        return LinkScanResult(
            links: links,
            isTruncated: truncated
        )
    }

    static let chatMessageKind: UInt64 = 9
    static let maxLinkLength = 2048
    private static let trailingTrim = CharacterSet(charactersIn: ").,;:!?]}\"'>")
    private static let leadingTrim = CharacterSet(charactersIn: "([{<\"'")

    /// Extracts HTTP(S) links from chat messages, newest-first input order
    /// preserved, deduplicated per message. Display text is sanitized and
    /// bounded; peer-controlled URLs are never rendered unbounded.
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
        guard record.isLinkEligible, record.content.contains("://") else { return }
        for token in record.content.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            guard token.contains("://"), let urlString = normalizedLink(String(token)) else { continue }
            let dedupeKey = "\(record.messageIdHex)#\(urlString.lowercased())"
            guard seen.insert(dedupeKey).inserted else { continue }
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
    }

    /// Trims wrapping punctuation and validates shape: http(s), a host, and a
    /// bounded length. The link must start the token, or be a Markdown
    /// destination starting right after `](` (`[x](https://…)`). A scheme
    /// anywhere else in a token is not a link: `javascript:…//https://…` is
    /// rejected, not sliced down to its harmless-looking tail. Returns the
    /// cleaned URL string or nil.
    static func normalizedLink(_ raw: String) -> String? {
        guard raw.count <= maxLinkLength, raw.contains("://") else { return nil }
        var value = raw.trimmingCharacters(in: leadingTrim)
        if !startsWithWebScheme(value), let destination = value.range(of: "](") {
            value = String(value[destination.upperBound...])
        }
        while let last = value.unicodeScalars.last, trailingTrim.contains(last) {
            value.removeLast()
        }
        guard value.count <= maxLinkLength, startsWithWebScheme(value) else { return nil }
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        return value
    }

    private static func startsWithWebScheme(_ value: String) -> Bool {
        let lowered = value.prefix(8).lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }
}
