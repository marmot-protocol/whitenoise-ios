import Foundation
import MarmotKit
import SwiftUI

nonisolated enum NostrPublicEventCardKind: String, Equatable, Hashable, Sendable {
    case article
    case note
    case highlight
    case video
    case file
    case generic

    var localizedLabel: String {
        switch self {
        case .article: L10n.string("Nostr Article")
        case .note: L10n.string("Nostr Note")
        case .highlight: L10n.string("Nostr Highlight")
        case .video: L10n.string("Video")
        case .file: L10n.string("Nostr File")
        case .generic: L10n.string("Nostr Post")
        }
    }

    var systemImage: String {
        switch self {
        case .article: "doc.richtext"
        case .note: "text.bubble"
        case .highlight: "highlighter"
        case .video: "play.rectangle"
        case .file: "doc"
        case .generic: "doc.text"
        }
    }
}

/// Verified NIP-01 public event decoded from MDK's signature-verified `eventJson`.
nonisolated struct NostrPublicEvent: Equatable, Sendable {
    let id: String
    let pubkey: String
    let createdAt: Int64
    let kind: Int
    let tags: [[String]]
    let content: String

    private struct RawEvent: Decodable {
        let id: String
        let pubkey: String
        let createdAt: Int64
        let kind: Int
        let tags: [[String]]
        let content: String

        enum CodingKeys: String, CodingKey {
            case id
            case pubkey
            case createdAt = "created_at"
            case kind
            case tags
            case content
        }
    }

    static func decode(from json: String) -> NostrPublicEvent? {
        guard let data = json.data(using: .utf8),
              let raw = try? JSONDecoder().decode(RawEvent.self, from: data),
              Hex.is32Bytes(raw.id),
              Hex.is32Bytes(raw.pubkey),
              raw.createdAt >= 0,
              raw.kind >= 0
        else { return nil }
        return NostrPublicEvent(
            id: raw.id.lowercased(),
            pubkey: raw.pubkey.lowercased(),
            createdAt: raw.createdAt,
            kind: raw.kind,
            tags: raw.tags,
            content: raw.content
        )
    }

    func firstTagValue(_ name: String) -> String? {
        for tag in tags where tag.count >= 2 && tag[0] == name {
            if !tag[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return tag[1]
            }
        }
        return nil
    }
}

/// Presentation model for a verified public Nostr post, shared between the chat
/// preview card and the native SwiftUI reader.
nonisolated struct NostrPublicEventCardModel: Equatable, Hashable, Sendable {
    static let maxTitleLength = 200
    static let maxSummaryLength = 400
    static let maxReaderBodyLength = 100_000
    static let maxMetadataImages = 16
    private static let publishedAtSkewSeconds: Int64 = 24 * 60 * 60

    private static let kindTextNote = 1
    private static let kindImage = 20
    private static let kindVideo = 21
    private static let kindShortVideo = 22
    private static let kindFileMetadata = 1_063
    private static let kindHighlight = 9_802
    private static let kindLongFormArticle = 30_023
    private static let kindVerticalVideo = 34_235
    private static let kindHorizontalVideo = 34_236
    private static let rasterImageMIMEs: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/gif",
    ]

    let cardKind: NostrPublicEventCardKind
    let eventIdHex: String
    let authorPubkeyHex: String
    let eventKind: Int
    let createdAt: Int64
    let publishedAt: Int64?
    let title: String?
    let summary: String?
    let readerBody: String
    let coverImageURL: URL?
    let metadataImageURLs: [URL]

    /// Single canonical timestamp displayed on cards and in the reader:
    /// an article's validated `published_at` when present, otherwise `created_at`.
    var displayEpochSeconds: Int64 { publishedAt ?? createdAt }

    var displayDate: Date { Date(timeIntervalSince1970: TimeInterval(displayEpochSeconds)) }

    static func from(
        event: NostrPublicEvent
    ) -> NostrPublicEventCardModel {
        let cardKind = resolveCardKind(for: event.kind)
        let rawTitle = resolveTitle(for: event, cardKind: cardKind)
        let title = ContentSanitizer.compactSingleLine(rawTitle, maxLength: maxTitleLength)
        let summary = resolveSummary(for: event)
        let readerBody = resolveReaderBody(for: event)
        let publishedAt = cardKind == .article ? resolvePublishedAt(for: event) : nil
        let coverImageURL = resolveCoverImageURL(for: event)
        let metadataImageURLs = resolveMetadataImageURLs(for: event)

        return NostrPublicEventCardModel(
            cardKind: cardKind,
            eventIdHex: event.id,
            authorPubkeyHex: event.pubkey,
            eventKind: event.kind,
            createdAt: event.createdAt,
            publishedAt: publishedAt,
            title: title,
            summary: summary,
            readerBody: readerBody,
            coverImageURL: coverImageURL,
            metadataImageURLs: metadataImageURLs
        )
    }

    static func state(from preview: PublicEventPreviewFfi) -> NostrPublicEventCardState {
        switch preview.state {
        case .present:
            guard let json = preview.eventJson,
                  let event = NostrPublicEvent.decode(from: json)
            else { return .invalid }
            return .loaded(Self.from(event: event))
        case .deleted:
            return .deleted
        case .missing:
            return .unavailable
        case .unsupported:
            return .invalid
        }
    }

    private static func resolveCardKind(for kind: Int) -> NostrPublicEventCardKind {
        switch kind {
        case kindTextNote: .note
        case kindLongFormArticle: .article
        case kindHighlight: .highlight
        case kindVideo, kindShortVideo, kindVerticalVideo, kindHorizontalVideo: .video
        case kindFileMetadata: .file
        default: .generic
        }
    }

    private static func resolveTitle(
        for event: NostrPublicEvent,
        cardKind: NostrPublicEventCardKind
    ) -> String? {
        switch cardKind {
        case .note, .highlight:
            return nil
        case .file:
            return event.firstTagValue("title") ?? event.firstTagValue("name") ?? event.firstTagValue("filename")
        case .article, .video, .generic:
            return event.firstTagValue("title") ?? event.firstTagValue("name")
        }
    }

    private static func resolveSummary(for event: NostrPublicEvent) -> String? {
        if let tagSummary = event.firstTagValue("summary") ?? event.firstTagValue("description"),
           let clean = ContentSanitizer.compactSingleLine(tagSummary, maxLength: maxSummaryLength) {
            return clean
        }
        let cleanedContent = stripMarkdownImageSyntax(event.content)
        return ContentSanitizer.compactSingleLine(cleanedContent, maxLength: maxSummaryLength)
    }

    private static func resolveReaderBody(for event: NostrPublicEvent) -> String {
        let primary = event.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (event.firstTagValue("description") ?? event.firstTagValue("summary") ?? "")
            : event.content
        return ContentSanitizer.multilineText(primary, maxLength: maxReaderBodyLength) ?? ""
    }

    private static func resolvePublishedAt(for event: NostrPublicEvent) -> Int64? {
        guard let raw = event.firstTagValue("published_at"),
              let parsed = Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        let maxAllowed: Int64
        if event.createdAt > Int64.max - publishedAtSkewSeconds {
            maxAllowed = Int64.max
        } else {
            maxAllowed = event.createdAt + publishedAtSkewSeconds
        }
        guard parsed >= 1, parsed <= maxAllowed else { return nil }
        return parsed
    }

    private static func resolveCoverImageURL(for event: NostrPublicEvent) -> URL? {
        if let imageTag = event.firstTagValue("image"),
           let url = ContentSanitizer.imageURL(imageTag) {
            return url
        }
        return nil
    }

    private static func resolveMetadataImageURLs(for event: NostrPublicEvent) -> [URL] {
        var urls: [URL] = []
        var seen: Set<String> = []
        func appendIfValid(_ raw: String?) {
            guard urls.count < maxMetadataImages,
                  let url = ContentSanitizer.imageURL(raw),
                  seen.insert(url.absoluteString).inserted
            else { return }
            urls.append(url)
        }

        for tag in event.tags where tag.first == "imeta" {
            guard urls.count < maxMetadataImages else { break }
            var foundURL: String?
            var foundMIME: String?
            for field in tag.dropFirst() {
                let parts = field.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2 else { continue }
                let key = String(parts[0])
                let value = String(parts[1])
                if key == "url", foundURL == nil {
                    foundURL = value
                } else if key == "m", foundMIME == nil {
                    foundMIME = value.split(separator: ";").first.map { $0.lowercased() }
                }
            }
            if let foundURL {
                let allowedMIME = foundMIME.map { rasterImageMIMEs.contains($0) } ?? (event.kind == kindImage)
                if allowedMIME {
                    appendIfValid(foundURL)
                }
            }
        }

        if event.kind == kindFileMetadata,
           let mime = event.firstTagValue("m")?.split(separator: ";").first?.lowercased(),
           rasterImageMIMEs.contains(mime) {
            appendIfValid(event.firstTagValue("url"))
        }

        appendIfValid(event.firstTagValue("image"))
        appendIfValid(event.firstTagValue("icon"))
        return urls
    }

    private static let maxSummaryScanScalars = 16_384
    private static let maxSummaryOutputScalars = maxSummaryLength * 4

    /// Single-pass bounded stripper that removes `![alt](url)` image syntax
    /// without regex backtracking or scanning unbounded event bodies on the
    /// main actor.
    private static func stripMarkdownImageSyntax(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
        var output = String.UnicodeScalarView()
        output.reserveCapacity(min(scalars.count, maxSummaryOutputScalars))

        var index = scalars.startIndex
        var visited = 0
        var lookaheadBudget = maxSummaryScanScalars

        while index < scalars.endIndex,
              visited < maxSummaryScanScalars,
              output.count < maxSummaryOutputScalars {
            let scalar = scalars[index]
            if scalar == "!" {
                let nextIndex = scalars.index(after: index)
                if nextIndex < scalars.endIndex, scalars[nextIndex] == "[" {
                    var cursor = scalars.index(after: nextIndex)
                    var matchedEnd: String.UnicodeScalarView.Index?
                    while cursor < scalars.endIndex, lookaheadBudget > 0 {
                        lookaheadBudget -= 1
                        if scalars[cursor] == "]" {
                            let afterBracket = scalars.index(after: cursor)
                            if afterBracket < scalars.endIndex, scalars[afterBracket] == "(" {
                                var parenCursor = scalars.index(after: afterBracket)
                                var sawDestChar = false
                                while parenCursor < scalars.endIndex, lookaheadBudget > 0 {
                                    lookaheadBudget -= 1
                                    if scalars[parenCursor] == ")" {
                                        if sawDestChar {
                                            matchedEnd = scalars.index(after: parenCursor)
                                        }
                                        break
                                    }
                                    sawDestChar = true
                                    parenCursor = scalars.index(after: parenCursor)
                                }
                            }
                            break
                        }
                        cursor = scalars.index(after: cursor)
                    }
                    if let matchedEnd {
                        output.append(" ")
                        index = matchedEnd
                        visited += 1
                        continue
                    }
                }
            }
            output.append(scalar)
            index = scalars.index(after: index)
            visited += 1
        }
        return String(output)
    }
}

nonisolated enum NostrPublicEventCardState: Equatable, Sendable {
    case loading
    case loaded(NostrPublicEventCardModel)
    case deleted
    case unavailable
    case invalid
    case failed
}

// MARK: - Inline Reader Document Model

nonisolated struct NostrReaderImageContainer: Equatable, Hashable, Sendable {
    var quoteDepth: Int = 0
    var listIndentDepth: Int = 0
    var listMarker: MarkdownDisplayListItem.Marker?

    static let none = NostrReaderImageContainer()
}

nonisolated struct NostrReaderImageItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let url: URL
    let altText: String?
    let isCover: Bool
    var container: NostrReaderImageContainer = .none
    var linkURL: URL?
}

enum NostrReaderTableCellSegment: Identifiable, Equatable {
    case markdown(id: String, blocks: [MarkdownDisplayBlock])
    case image(NostrReaderImageItem)

    var id: String {
        switch self {
        case .markdown(let id, _): id
        case .image(let item): item.id
        }
    }
}

struct NostrReaderTableCellItem: Identifiable, Equatable {
    let id: String
    let segments: [NostrReaderTableCellSegment]
}

struct NostrReaderTableRowItem: Identifiable, Equatable {
    let id: String
    let isHeader: Bool
    let cells: [NostrReaderTableCellItem]
    let quoteDepth: Int
    let listIndentDepth: Int
}

enum NostrEventReaderItem: Identifiable, Equatable {
    case markdown(id: String, blocks: [MarkdownDisplayBlock], quoteDepth: Int = 0, listIndentDepth: Int = 0)
    case image(NostrReaderImageItem)
    case tableRow(NostrReaderTableRowItem)
    case plainText(id: String, text: String)

    var id: String {
        switch self {
        case .markdown(let id, _, _, _): id
        case .image(let item): item.id
        case .tableRow(let row): row.id
        case .plainText(let id, _): id
        }
    }
}

/// Native reader document that preserves every inline image at its exact
/// authored position alongside prose (including inside links, emphasis,
/// headings, block quotes, lists, details, and tables), preserves list markers
/// and task states, displays a separate cover image once when present, and
/// tracks MDK link-safety verdicts and relative timestamps.
struct NostrEventReaderDocument: Equatable {
    static let maxReaderImages = 32
    static let maxReaderCharacters = 100_000
    static let maxReaderNodes = 10_000
    private static let imagePathExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]

    let items: [NostrEventReaderItem]
    let imageItems: [NostrReaderImageItem]
    let linkVerdicts: [URL: MarkdownLinkVerdictFfi]
    let timestamps: MarkdownTimestampUsage

    static func build(
        for card: NostrPublicEventCardModel,
        document: MarkdownDocumentFfi?,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        timestampContext: MarkdownTimestampRenderContext? = nil
    ) -> NostrEventReaderDocument {
        var builder = Builder(
            mentionDisplayName: mentionDisplayName,
            timestampContext: timestampContext,
            coverImageURL: card.coverImageURL
        )
        let verdicts = document.map(MarkdownMessageBuilder.linkVerdicts(in:)) ?? [:]

        if let document, !document.blocks.isEmpty {
            var noMarker: MarkdownDisplayListItem.Marker?
            builder.walkBlocks(
                document.blocks,
                depth: 0,
                quoteDepth: 0,
                listIndentDepth: 0,
                pendingListMarker: &noMarker
            )
            builder.flushPendingBlocks(quoteDepth: 0, listIndentDepth: 0)
        } else if !card.readerBody.isEmpty {
            builder.appendPlainText(card.readerBody)
        }

        // Prepend the event's separate cover image once if it is not already
        // present as an inline image in the body (counted within the 32-image cap).
        var finalItems = builder.items
        var finalImages = builder.images
        if let coverURL = card.coverImageURL,
           finalImages.count < maxReaderImages,
           !builder.emittedImageURLs.contains(coverURL.absoluteString) {
            let coverItem = NostrReaderImageItem(
                id: "cover:\(coverURL.absoluteString)",
                url: coverURL,
                altText: nil,
                isCover: true
            )
            finalItems.insert(.image(coverItem), at: 0)
            finalImages.insert(coverItem, at: 0)
            builder.emittedImageURLs.insert(coverURL.absoluteString)
        }

        // Append any remaining explicit metadata images (e.g. kind-1/imeta)
        // that were not already embedded inline or as the cover.
        for metadataURL in card.metadataImageURLs {
            guard finalImages.count < maxReaderImages,
                  builder.emittedImageURLs.insert(metadataURL.absoluteString).inserted
            else { continue }
            let item = NostrReaderImageItem(
                id: "meta-\(finalImages.count):\(metadataURL.absoluteString)",
                url: metadataURL,
                altText: nil,
                isCover: false
            )
            finalItems.append(.image(item))
            finalImages.append(item)
        }

        return NostrEventReaderDocument(
            items: finalItems,
            imageItems: finalImages,
            linkVerdicts: verdicts,
            timestamps: builder.timestamps
        )
    }

    private struct PromotedImage {
        let url: URL
        let altText: String?
        let linkURL: URL?
    }

    private enum InlineSegment {
        case inlines([MarkdownInlineFfi])
        case image(PromotedImage)
    }

    private struct Builder {
        let mentionDisplayName: MarkdownMentionResolver?
        let timestampContext: MarkdownTimestampRenderContext?
        let coverImageURL: URL?
        var items: [NostrEventReaderItem] = []
        var images: [NostrReaderImageItem] = []
        var emittedImageURLs: Set<String> = []
        var timestamps = MarkdownTimestampUsage()
        private var pendingBlocks: [MarkdownBlockFfi] = []
        private var nextMarkdownIndex = 0
        private var nextPlainIndex = 0
        private var nextTableRowIndex = 0

        /// Reserves 1 slot for a separate cover image unless that exact URL has
        /// already been emitted inline, so cover + body images never exceed 32.
        private var reservedCoverSlots: Int {
            guard let coverImageURL else { return 0 }
            return emittedImageURLs.contains(coverImageURL.absoluteString) ? 0 : 1
        }

        private var remainingImageSlots: Int {
            max(0, NostrEventReaderDocument.maxReaderImages - images.count - reservedCoverSlots)
        }

        private var canUseReservedCoverSlot: Bool {
            reservedCoverSlots > 0 && images.count < NostrEventReaderDocument.maxReaderImages
        }

        mutating func walkBlocks(
            _ blocks: [MarkdownBlockFfi],
            depth: Int,
            quoteDepth: Int,
            listIndentDepth: Int,
            pendingListMarker: inout MarkdownDisplayListItem.Marker?
        ) {
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
            for block in blocks {
                switch block {
                case .paragraph(let inlines):
                    if containsPromotableImage(in: inlines, depth: 0) {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        emitSplitInlines(
                            inlines,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth,
                            pendingListMarker: &pendingListMarker,
                            makeBlock: { .paragraph(inlines: $0) }
                        )
                    } else {
                        pendingBlocks.append(block)
                    }

                case .heading(let level, let inlines):
                    if containsPromotableImage(in: inlines, depth: 0) {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        emitSplitInlines(
                            inlines,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth,
                            pendingListMarker: &pendingListMarker,
                            makeBlock: { .heading(level: level, inlines: $0) }
                        )
                    } else {
                        pendingBlocks.append(block)
                    }

                case .blockQuote(let inner, _):
                    if containsPromotableImage(inBlocks: inner, depth: depth + 1) {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        walkBlocks(
                            inner,
                            depth: depth + 1,
                            quoteDepth: quoteDepth + 1,
                            listIndentDepth: listIndentDepth,
                            pendingListMarker: &pendingListMarker
                        )
                        flushPendingBlocks(quoteDepth: quoteDepth + 1, listIndentDepth: listIndentDepth)
                    } else {
                        pendingBlocks.append(block)
                    }

                case .listBlock(let kind, let tight, let listItems):
                    if listItems.contains(where: { containsPromotableImage(inBlocks: $0.blocks, depth: depth + 1) }) {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        emitSplitList(
                            kind: kind,
                            tight: tight,
                            listItems: listItems,
                            depth: depth,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth
                        )
                    } else {
                        pendingBlocks.append(block)
                    }

                case .details(let summary, _, let body, _):
                    if containsPromotableImage(in: summary, depth: 0)
                        || containsPromotableImage(inBlocks: body, depth: depth + 1) {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        emitSplitInlines(
                            summary,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth,
                            pendingListMarker: &pendingListMarker,
                            makeBlock: { .paragraph(inlines: [.strong(children: $0)]) }
                        )
                        walkBlocks(
                            body,
                            depth: depth + 1,
                            quoteDepth: quoteDepth + 1,
                            listIndentDepth: listIndentDepth,
                            pendingListMarker: &pendingListMarker
                        )
                        flushPendingBlocks(quoteDepth: quoteDepth + 1, listIndentDepth: listIndentDepth)
                    } else {
                        pendingBlocks.append(block)
                    }

                case .table(let alignments, let header, let rows):
                    let hasHeaderImage = remainingImageSlots > 0
                        && header.contains { containsPromotableImage(in: $0.inlines, depth: 0) }
                    let hasRowImage = remainingImageSlots > 0
                        && rows.contains { row in
                            row.contains { containsPromotableImage(in: $0.inlines, depth: 0) }
                        }
                    if hasHeaderImage || hasRowImage {
                        flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                        emitSplitTable(
                            alignments: alignments,
                            header: header,
                            rows: rows,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth
                        )
                    } else {
                        pendingBlocks.append(block)
                    }

                case .codeBlock, .mathBlock, .thematicBreak:
                    pendingBlocks.append(block)
                }
            }
        }

        private mutating func emitSplitList(
            kind: MarkdownListKindFfi,
            tight: Bool,
            listItems: [MarkdownListItemFfi],
            depth: Int,
            quoteDepth: Int,
            listIndentDepth: Int
        ) {
            var bufferedItems: [(index: Int, item: MarkdownListItemFfi)] = []

            func flushBufferedListItems() {
                guard !bufferedItems.isEmpty else { return }
                let runStart = bufferedItems[0].index
                let runKind = shiftedListKind(kind, offset: runStart)
                let slice = bufferedItems.map(\.item)
                bufferedItems.removeAll(keepingCapacity: true)
                emitMarkdownBlocks(
                    [.listBlock(kind: runKind, tight: tight, items: slice)],
                    quoteDepth: quoteDepth,
                    listIndentDepth: listIndentDepth
                )
            }

            for (index, item) in listItems.enumerated() {
                if !containsPromotableImage(inBlocks: item.blocks, depth: depth + 1) {
                    bufferedItems.append((index: index, item: item))
                    continue
                }

                flushBufferedListItems()
                emitListItemContainingImages(
                    item: item,
                    itemKind: shiftedListKind(kind, offset: index),
                    tight: tight,
                    depth: depth,
                    quoteDepth: quoteDepth,
                    listIndentDepth: listIndentDepth
                )
            }

            flushBufferedListItems()
        }

        private mutating func emitListItemContainingImages(
            item: MarkdownListItemFfi,
            itemKind: MarkdownListKindFfi,
            tight: Bool,
            depth: Int,
            quoteDepth: Int,
            listIndentDepth: Int
        ) {
            var emittedMarker = false
            var leadingBlocks: [MarkdownBlockFfi] = []
            let itemMarker = listMarker(kind: itemKind, checked: item.checked)

            func flushWithMarkerIfNeeded() {
                guard !leadingBlocks.isEmpty else { return }
                let blocks = leadingBlocks
                leadingBlocks.removeAll(keepingCapacity: true)
                if !emittedMarker {
                    emittedMarker = true
                    let markerItem = MarkdownListItemFfi(blocks: blocks, checked: item.checked)
                    emitMarkdownBlocks(
                        [.listBlock(kind: itemKind, tight: tight, items: [markerItem])],
                        quoteDepth: quoteDepth,
                        listIndentDepth: listIndentDepth
                    )
                } else {
                    emitMarkdownBlocks(blocks, quoteDepth: quoteDepth, listIndentDepth: listIndentDepth + 1)
                }
            }

            for block in item.blocks {
                if !containsPromotableImage(inBlocks: [block], depth: depth + 1) {
                    leadingBlocks.append(block)
                    continue
                }
                if case .paragraph(let inlines) = block {
                    var remaining = remainingImageSlots
                    var coverSlotAvailable = canUseReservedCoverSlot
                    let segments = splitInlineSegments(
                        inlines,
                        outerLink: nil,
                        depth: 0,
                        remainingImages: &remaining,
                        coverSlotAvailable: &coverSlotAvailable
                    )
                    for segment in segments {
                        switch segment {
                        case .inlines(let prose):
                            let trimmed = trimEdgeBreaks(prose)
                            guard !trimmed.isEmpty else { continue }
                            leadingBlocks.append(.paragraph(inlines: trimmed))
                            flushWithMarkerIfNeeded()
                        case .image(let promoted):
                            flushWithMarkerIfNeeded()
                            let markerForImage = emittedMarker ? nil : itemMarker
                            emittedMarker = true
                            emitImage(
                                promoted,
                                quoteDepth: quoteDepth,
                                listIndentDepth: markerForImage == nil ? listIndentDepth + 1 : listIndentDepth,
                                listMarker: markerForImage
                            )
                        }
                    }
                } else {
                    flushWithMarkerIfNeeded()
                    var nestedMarker: MarkdownDisplayListItem.Marker? = emittedMarker ? nil : itemMarker
                    let nestedIndent = nestedMarker == nil ? listIndentDepth + 1 : listIndentDepth
                    walkBlocks(
                        [block],
                        depth: depth + 1,
                        quoteDepth: quoteDepth,
                        listIndentDepth: nestedIndent,
                        pendingListMarker: &nestedMarker
                    )
                    flushPendingBlocks(quoteDepth: quoteDepth, listIndentDepth: nestedIndent)
                    if nestedMarker == nil {
                        emittedMarker = true
                    }
                }
            }
            flushWithMarkerIfNeeded()
        }

        private func listMarker(
            kind: MarkdownListKindFfi,
            checked: Bool?
        ) -> MarkdownDisplayListItem.Marker {
            if let checked {
                return .task(done: checked)
            }
            switch kind {
            case .bullet:
                return .bullet
            case .ordered(let start, let delimiter):
                let cleanDelimiter = delimiter == ")" ? ")" : "."
                return .ordered(label: "\(start)\(cleanDelimiter)")
            }
        }

        private mutating func emitSplitTable(
            alignments: [MarkdownAlignmentFfi],
            header: [MarkdownTableCellFfi],
            rows: [[MarkdownTableCellFfi]],
            quoteDepth: Int,
            listIndentDepth: Int
        ) {
            var bufferedHeader: [MarkdownTableCellFfi] = []
            var bufferedRows: [[MarkdownTableCellFfi]] = []

            func flushBufferedTable() {
                guard !bufferedHeader.isEmpty || !bufferedRows.isEmpty else { return }
                let headerSlice = bufferedHeader
                let rowsSlice = bufferedRows
                bufferedHeader.removeAll(keepingCapacity: true)
                bufferedRows.removeAll(keepingCapacity: true)
                emitMarkdownBlocks(
                    [.table(alignments: alignments, header: headerSlice, rows: rowsSlice)],
                    quoteDepth: quoteDepth,
                    listIndentDepth: listIndentDepth
                )
            }

            func emitImageTableRow(_ cells: [MarkdownTableCellFfi], bold: Bool) {
                let rowIndex = nextTableRowIndex
                var builtCells: [NostrReaderTableCellItem] = []
                var hasAnyContent = false

                for (cellIndex, cell) in cells.enumerated() {
                    var cellSegments: [NostrReaderTableCellSegment] = []
                    if !cell.inlines.isEmpty {
                        var remaining = remainingImageSlots
                        var coverSlotAvailable = canUseReservedCoverSlot
                        let segments = splitInlineSegments(
                            cell.inlines,
                            outerLink: nil,
                            depth: 0,
                            remainingImages: &remaining,
                            coverSlotAvailable: &coverSlotAvailable
                        )
                        for (segIndex, segment) in segments.enumerated() {
                            switch segment {
                            case .inlines(let prose):
                                let trimmed = trimEdgeBreaks(prose)
                                guard !trimmed.isEmpty else { continue }
                                let block: MarkdownBlockFfi = bold
                                    ? .paragraph(inlines: [.strong(children: trimmed)])
                                    : .paragraph(inlines: trimmed)
                                if let displayBlocks = buildDisplayBlocks([block]), !displayBlocks.isEmpty {
                                    cellSegments.append(
                                        .markdown(
                                            id: "table-row-\(rowIndex)-cell-\(cellIndex)-md-\(segIndex)",
                                            blocks: displayBlocks
                                        )
                                    )
                                }
                            case .image(let promoted):
                                if let imageItem = registerImage(
                                    promoted,
                                    quoteDepth: quoteDepth,
                                    listIndentDepth: listIndentDepth
                                ) {
                                    cellSegments.append(.image(imageItem))
                                }
                            }
                        }
                    }
                    if !cellSegments.isEmpty {
                        hasAnyContent = true
                    }
                    builtCells.append(
                        NostrReaderTableCellItem(
                            id: "table-row-\(rowIndex)-cell-\(cellIndex)",
                            segments: cellSegments
                        )
                    )
                }

                guard hasAnyContent else { return }
                items.append(
                    .tableRow(
                        NostrReaderTableRowItem(
                            id: "table-row-\(rowIndex)",
                            isHeader: bold,
                            cells: builtCells,
                            quoteDepth: quoteDepth,
                            listIndentDepth: listIndentDepth
                        )
                    )
                )
                nextTableRowIndex += 1
            }

            if !header.isEmpty {
                if remainingImageSlots > 0,
                   header.contains(where: { containsPromotableImage(in: $0.inlines, depth: 0) }) {
                    emitImageTableRow(header, bold: true)
                } else {
                    bufferedHeader = header
                }
            }

            for row in rows {
                if remainingImageSlots > 0,
                   row.contains(where: { containsPromotableImage(in: $0.inlines, depth: 0) }) {
                    flushBufferedTable()
                    emitImageTableRow(row, bold: false)
                } else {
                    bufferedRows.append(row)
                }
            }

            flushBufferedTable()
        }

        private func shiftedListKind(_ kind: MarkdownListKindFfi, offset: Int) -> MarkdownListKindFfi {
            switch kind {
            case .bullet(let marker):
                return .bullet(marker: marker)
            case .ordered(let start, let delimiter):
                let nextStart = UInt32(min(UInt64(UInt32.max), UInt64(start) + UInt64(offset)))
                return .ordered(start: nextStart, delimiter: delimiter)
            }
        }

        mutating func flushPendingBlocks(quoteDepth: Int, listIndentDepth: Int) {
            guard !pendingBlocks.isEmpty else { return }
            let blocks = pendingBlocks
            pendingBlocks.removeAll(keepingCapacity: true)
            emitMarkdownBlocks(blocks, quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
        }

        private mutating func buildDisplayBlocks(
            _ blocks: [MarkdownBlockFfi]
        ) -> [MarkdownDisplayBlock]? {
            let doc = MarkdownDocumentFfi(
                blocks: blocks,
                truncated: false,
                blankLinesBefore: Data()
            )
            let built = MarkdownMessageBuilder.build(
                for: doc,
                mentionDisplayName: mentionDisplayName,
                timestampContext: timestampContext,
                maxCharacters: NostrEventReaderDocument.maxReaderCharacters,
                maxNodes: NostrEventReaderDocument.maxReaderNodes
            )
            mergeTimestamps(built.timestamps)
            return built.blocks
        }

        private mutating func emitMarkdownBlocks(
            _ blocks: [MarkdownBlockFfi],
            quoteDepth: Int,
            listIndentDepth: Int
        ) {
            if let displayBlocks = buildDisplayBlocks(blocks), !displayBlocks.isEmpty {
                items.append(
                    .markdown(
                        id: "md-\(nextMarkdownIndex)",
                        blocks: displayBlocks,
                        quoteDepth: quoteDepth,
                        listIndentDepth: listIndentDepth
                    )
                )
                nextMarkdownIndex += 1
            }
        }

        private mutating func mergeTimestamps(_ usage: MarkdownTimestampUsage) {
            guard usage.containsTimestamps else { return }
            let referenceNow = timestampContext?.now ?? Date()
            if usage.relativeUnixSeconds.isEmpty {
                timestamps.record(unixSeconds: 0, style: .shortDate, now: referenceNow)
            } else {
                for seconds in usage.relativeUnixSeconds {
                    timestamps.record(unixSeconds: seconds, style: .relative, now: referenceNow)
                }
            }
        }

        mutating func appendPlainText(_ text: String) {
            flushPendingBlocks(quoteDepth: 0, listIndentDepth: 0)
            items.append(.plainText(id: "plain-\(nextPlainIndex)", text: text))
            nextPlainIndex += 1
        }

        private mutating func emitSplitInlines(
            _ inlines: [MarkdownInlineFfi],
            quoteDepth: Int,
            listIndentDepth: Int,
            pendingListMarker: inout MarkdownDisplayListItem.Marker?,
            makeBlock: ([MarkdownInlineFfi]) -> MarkdownBlockFfi
        ) {
            var remaining = remainingImageSlots
            var coverSlotAvailable = canUseReservedCoverSlot
            let segments = splitInlineSegments(
                inlines,
                outerLink: nil,
                depth: 0,
                remainingImages: &remaining,
                coverSlotAvailable: &coverSlotAvailable
            )
            for segment in segments {
                switch segment {
                case .inlines(let prose):
                    let trimmed = trimEdgeBreaks(prose)
                    guard !trimmed.isEmpty else { continue }
                    emitMarkdownBlocks([makeBlock(trimmed)], quoteDepth: quoteDepth, listIndentDepth: listIndentDepth)
                case .image(let promoted):
                    let markerForImage = pendingListMarker
                    pendingListMarker = nil
                    emitImage(
                        promoted,
                        quoteDepth: quoteDepth,
                        listIndentDepth: listIndentDepth,
                        listMarker: markerForImage
                    )
                }
            }
        }

        private mutating func registerImage(
            _ promoted: PromotedImage,
            quoteDepth: Int,
            listIndentDepth: Int,
            listMarker: MarkdownDisplayListItem.Marker? = nil
        ) -> NostrReaderImageItem? {
            let isCoverMatch = coverImageURL?.absoluteString == promoted.url.absoluteString
            guard remainingImageSlots > 0 || (isCoverMatch && images.count < NostrEventReaderDocument.maxReaderImages) else {
                return nil
            }
            let container = NostrReaderImageContainer(
                quoteDepth: quoteDepth,
                listIndentDepth: listIndentDepth,
                listMarker: listMarker
            )
            let imageItem = NostrReaderImageItem(
                id: "inline-\(images.count):\(promoted.url.absoluteString)",
                url: promoted.url,
                altText: promoted.altText,
                isCover: false,
                container: container,
                linkURL: promoted.linkURL
            )
            images.append(imageItem)
            emittedImageURLs.insert(promoted.url.absoluteString)
            return imageItem
        }

        private mutating func emitImage(
            _ promoted: PromotedImage,
            quoteDepth: Int,
            listIndentDepth: Int,
            listMarker: MarkdownDisplayListItem.Marker? = nil
        ) {
            guard let imageItem = registerImage(
                promoted,
                quoteDepth: quoteDepth,
                listIndentDepth: listIndentDepth,
                listMarker: listMarker
            ) else { return }
            items.append(.image(imageItem))
        }

        /// Recursively splits an inline sequence around any promotable image,
        /// preserving outer emphasis, strong, strikethrough, and link wrappers
        /// on surrounding prose runs. Images beyond `remainingImages` remain
        /// inline so their readable alt text and link destinations stay intact.
        private func splitInlineSegments(
            _ inlines: [MarkdownInlineFfi],
            outerLink: URL?,
            depth: Int,
            remainingImages: inout Int,
            coverSlotAvailable: inout Bool
        ) -> [InlineSegment] {
            guard depth < MarkdownMessageBuilder.maxRenderDepth,
                  remainingImages > 0 || coverSlotAvailable else {
                return [.inlines(inlines)]
            }
            var segments: [InlineSegment] = []
            var buffer: [MarkdownInlineFfi] = []

            func flushBuffer() {
                guard !buffer.isEmpty else { return }
                segments.append(.inlines(buffer))
                buffer.removeAll(keepingCapacity: true)
            }

            for inline in inlines {
                if let promoted = directPromotableImage(from: inline, outerLink: outerLink) {
                    if coverSlotAvailable,
                       coverImageURL?.absoluteString == promoted.url.absoluteString {
                        coverSlotAvailable = false
                        flushBuffer()
                        segments.append(.image(promoted))
                        continue
                    }
                    if remainingImages > 0 {
                        remainingImages -= 1
                        flushBuffer()
                        segments.append(.image(promoted))
                        continue
                    }
                }

                switch inline {
                case .emph(let children)
                    where containsPromotableImage(
                        in: children,
                        depth: depth + 1,
                        remainingRegularSlots: remainingImages,
                        coverSlotAvailable: coverSlotAvailable
                    ):
                    for child in splitInlineSegments(
                        children,
                        outerLink: outerLink,
                        depth: depth + 1,
                        remainingImages: &remainingImages,
                        coverSlotAvailable: &coverSlotAvailable
                    ) {
                        switch child {
                        case .inlines(let sub): buffer.append(.emph(children: sub))
                        case .image(let img):
                            flushBuffer()
                            segments.append(.image(img))
                        }
                    }

                case .strong(let children)
                    where containsPromotableImage(
                        in: children,
                        depth: depth + 1,
                        remainingRegularSlots: remainingImages,
                        coverSlotAvailable: coverSlotAvailable
                    ):
                    for child in splitInlineSegments(
                        children,
                        outerLink: outerLink,
                        depth: depth + 1,
                        remainingImages: &remainingImages,
                        coverSlotAvailable: &coverSlotAvailable
                    ) {
                        switch child {
                        case .inlines(let sub): buffer.append(.strong(children: sub))
                        case .image(let img):
                            flushBuffer()
                            segments.append(.image(img))
                        }
                    }

                case .strikethrough(let children)
                    where containsPromotableImage(
                        in: children,
                        depth: depth + 1,
                        remainingRegularSlots: remainingImages,
                        coverSlotAvailable: coverSlotAvailable
                    ):
                    for child in splitInlineSegments(
                        children,
                        outerLink: outerLink,
                        depth: depth + 1,
                        remainingImages: &remainingImages,
                        coverSlotAvailable: &coverSlotAvailable
                    ) {
                        switch child {
                        case .inlines(let sub): buffer.append(.strikethrough(children: sub))
                        case .image(let img):
                            flushBuffer()
                            segments.append(.image(img))
                        }
                    }

                case .link(let dest, let title, let children, let classification, let verdict)
                    where containsPromotableImage(
                        in: children,
                        depth: depth + 1,
                        remainingRegularSlots: remainingImages,
                        coverSlotAvailable: coverSlotAvailable
                    ):
                    let linkURL = outerLink ?? MarkdownMessageBuilder.allowedLinkURL(
                        verdict: verdict,
                        fallbackDest: dest,
                        classification: classification
                    )
                    for child in splitInlineSegments(
                        children,
                        outerLink: linkURL,
                        depth: depth + 1,
                        remainingImages: &remainingImages,
                        coverSlotAvailable: &coverSlotAvailable
                    ) {
                        switch child {
                        case .inlines(let sub):
                            buffer.append(
                                .link(
                                    dest: dest,
                                    title: title,
                                    children: sub,
                                    classification: classification,
                                    verdict: verdict
                                )
                            )
                        case .image(let img):
                            flushBuffer()
                            segments.append(.image(img))
                        }
                    }

                default:
                    buffer.append(inline)
                }
            }
            flushBuffer()
            return segments
        }

        private func trimEdgeBreaks(_ inlines: [MarkdownInlineFfi]) -> [MarkdownInlineFfi] {
            var slice = ArraySlice(inlines)
            while let first = slice.first, isWhitespaceOnlyInline(first) {
                slice.removeFirst()
            }
            while let last = slice.last, isWhitespaceOnlyInline(last) {
                slice.removeLast()
            }
            return Array(slice)
        }

        private func isWhitespaceOnlyInline(_ inline: MarkdownInlineFfi) -> Bool {
            switch inline {
            case .softBreak, .hardBreak:
                return true
            case .text(let content):
                return content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                return false
            }
        }

        private func containsPromotableImage(inBlocks blocks: [MarkdownBlockFfi], depth: Int) -> Bool {
            guard remainingImageSlots > 0 || canUseReservedCoverSlot,
                  depth < MarkdownMessageBuilder.maxRenderDepth else { return false }
            for block in blocks {
                switch block {
                case .paragraph(let inlines), .heading(_, let inlines):
                    if containsPromotableImage(in: inlines, depth: 0) { return true }
                case .blockQuote(let inner, _):
                    if containsPromotableImage(inBlocks: inner, depth: depth + 1) { return true }
                case .listBlock(_, _, let items):
                    if items.contains(where: { containsPromotableImage(inBlocks: $0.blocks, depth: depth + 1) }) {
                        return true
                    }
                case .details(let summary, _, let body, _):
                    if containsPromotableImage(in: summary, depth: 0)
                        || containsPromotableImage(inBlocks: body, depth: depth + 1) {
                        return true
                    }
                case .table(_, let header, let rows):
                    if header.contains(where: { containsPromotableImage(in: $0.inlines, depth: 0) })
                        || rows.contains(where: { row in row.contains { containsPromotableImage(in: $0.inlines, depth: 0) } }) {
                        return true
                    }
                case .codeBlock, .mathBlock, .thematicBreak:
                    break
                }
            }
            return false
        }

        private func containsPromotableImage(
            in inlines: [MarkdownInlineFfi],
            depth: Int
        ) -> Bool {
            containsPromotableImage(
                in: inlines,
                depth: depth,
                remainingRegularSlots: remainingImageSlots,
                coverSlotAvailable: canUseReservedCoverSlot
            )
        }

        private func containsPromotableImage(
            in inlines: [MarkdownInlineFfi],
            depth: Int,
            remainingRegularSlots: Int,
            coverSlotAvailable: Bool
        ) -> Bool {
            guard remainingRegularSlots > 0 || coverSlotAvailable,
                  depth < MarkdownMessageBuilder.maxRenderDepth else { return false }
            for inline in inlines {
                if let promoted = directPromotableImage(from: inline, outerLink: nil) {
                    if remainingRegularSlots > 0
                        || (coverSlotAvailable && coverImageURL?.absoluteString == promoted.url.absoluteString) {
                        return true
                    }
                }
                switch inline {
                case .emph(let children), .strong(let children), .strikethrough(let children),
                     .link(_, _, let children, _, _):
                    if containsPromotableImage(
                        in: children,
                        depth: depth + 1,
                        remainingRegularSlots: remainingRegularSlots,
                        coverSlotAvailable: coverSlotAvailable
                    ) {
                        return true
                    }
                default:
                    break
                }
            }
            return false
        }

        private func directPromotableImage(from inline: MarkdownInlineFfi, outerLink: URL?) -> PromotedImage? {
            switch inline {
            case .image(let dest, let title, let alt, let classification):
                guard classification == .web,
                      let safeURL = ContentSanitizer.imageURL(dest)
                else { return nil }
                let rawAlt = plainAltText(from: alt) ?? title
                let cleanAlt = ContentSanitizer.compactSingleLine(rawAlt, maxLength: 200)
                return PromotedImage(url: safeURL, altText: cleanAlt, linkURL: outerLink)

            case .autolink(let url, _, let classification, _):
                guard classification == .web,
                      let safeURL = ContentSanitizer.imageURL(url),
                      Self.hasImagePathExtension(safeURL)
                else { return nil }
                return PromotedImage(url: safeURL, altText: nil, linkURL: outerLink)

            default:
                return nil
            }
        }

        private static func hasImagePathExtension(_ url: URL) -> Bool {
            let ext = url.pathExtension.lowercased()
            return !ext.isEmpty && NostrEventReaderDocument.imagePathExtensions.contains(ext)
        }

        private func plainAltText(from inlines: [MarkdownInlineFfi]) -> String? {
            var parts: [String] = []
            func collect(_ nodes: [MarkdownInlineFfi], depth: Int) {
                guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
                for node in nodes {
                    switch node {
                    case .text(let content), .code(let content), .math(let content):
                        parts.append(content)
                    case .softBreak, .hardBreak:
                        parts.append(" ")
                    case .emph(let children), .strong(let children), .strikethrough(let children),
                         .link(_, _, let children, _, _):
                        collect(children, depth: depth + 1)
                    case .image(_, _, let alt, _):
                        collect(alt, depth: depth + 1)
                    default:
                        break
                    }
                }
            }
            collect(inlines, depth: 0)
            let joined = parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
    }
}
