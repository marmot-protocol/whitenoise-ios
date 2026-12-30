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
    let shareReference: String?

    /// Single canonical timestamp displayed on cards and in the reader:
    /// an article's validated `published_at` when present, otherwise `created_at`.
    var displayEpochSeconds: Int64 { publishedAt ?? createdAt }

    var displayDate: Date { Date(timeIntervalSince1970: TimeInterval(displayEpochSeconds)) }

    static func from(
        event: NostrPublicEvent,
        shareReference: String? = nil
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
            metadataImageURLs: metadataImageURLs,
            shareReference: shareReference
        )
    }

    static func state(from preview: PublicEventPreviewFfi) -> NostrPublicEventCardState {
        switch preview.state {
        case .present:
            guard let json = preview.eventJson,
                  let event = NostrPublicEvent.decode(from: json)
            else { return .invalid }
            return .loaded(Self.from(event: event, shareReference: preview.shareReference))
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

    private static let markdownImagePattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"!\[[^\]]*\]\([^)]+\)"#)
    }()

    private static func stripMarkdownImageSyntax(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..., in: raw)
        return markdownImagePattern.stringByReplacingMatches(in: raw, range: range, withTemplate: " ")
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

nonisolated struct NostrReaderImageItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let url: URL
    let altText: String?
    let isCover: Bool
}

enum NostrEventReaderItem: Identifiable, Equatable {
    case markdown(id: String, blocks: [MarkdownDisplayBlock])
    case image(NostrReaderImageItem)
    case plainText(id: String, text: String)

    var id: String {
        switch self {
        case .markdown(let id, _): id
        case .image(let item): item.id
        case .plainText(let id, _): id
        }
    }
}

/// Native reader document that preserves every inline image at its exact
/// authored position alongside prose, shows a separate cover image once when
/// present, and preserves MDK link-safety verdicts for ordinary web links.
struct NostrEventReaderDocument: Equatable {
    static let maxReaderImages = 32
    static let maxReaderCharacters = 100_000
    static let maxReaderNodes = 10_000
    private static let imagePathExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]

    let items: [NostrEventReaderItem]
    let imageItems: [NostrReaderImageItem]
    let linkVerdicts: [URL: MarkdownLinkVerdictFfi]

    static func build(
        for card: NostrPublicEventCardModel,
        document: MarkdownDocumentFfi?,
        mentionDisplayName: MarkdownMentionResolver? = nil
    ) -> NostrEventReaderDocument {
        var builder = Builder(mentionDisplayName: mentionDisplayName)
        let verdicts = document.map(MarkdownMessageBuilder.linkVerdicts(in:)) ?? [:]

        if let document, !document.blocks.isEmpty {
            builder.walkBlocks(document.blocks, depth: 0)
            builder.flushPendingBlocks()
        } else if !card.readerBody.isEmpty {
            builder.appendPlainText(card.readerBody)
        }

        // Prepend the event's separate cover image once if it is not already
        // present as an inline image in the body.
        var finalItems = builder.items
        var finalImages = builder.images
        if let coverURL = card.coverImageURL,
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
            linkVerdicts: verdicts
        )
    }

    private struct Builder {
        let mentionDisplayName: MarkdownMentionResolver?
        var items: [NostrEventReaderItem] = []
        var images: [NostrReaderImageItem] = []
        var emittedImageURLs: Set<String> = []
        private var pendingBlocks: [MarkdownBlockFfi] = []
        private var nextMarkdownIndex = 0
        private var nextPlainIndex = 0

        mutating func walkBlocks(_ blocks: [MarkdownBlockFfi], depth: Int) {
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return }
            for block in blocks {
                switch block {
                case .paragraph(let inlines):
                    if containsPromotableImage(in: inlines) {
                        flushPendingBlocks()
                        splitParagraph(inlines)
                    } else {
                        pendingBlocks.append(block)
                    }
                case .blockQuote(let inner, _):
                    if containsPromotableImage(inBlocks: inner, depth: depth + 1) {
                        flushPendingBlocks()
                        walkBlocks(inner, depth: depth + 1)
                    } else {
                        pendingBlocks.append(block)
                    }
                case .listBlock(_, _, let listItems):
                    let hasImage = listItems.contains { containsPromotableImage(inBlocks: $0.blocks, depth: depth + 1) }
                    if hasImage {
                        flushPendingBlocks()
                        for listItem in listItems {
                            walkBlocks(listItem.blocks, depth: depth + 1)
                        }
                    } else {
                        pendingBlocks.append(block)
                    }
                case .heading, .codeBlock, .mathBlock, .table, .details, .thematicBreak:
                    pendingBlocks.append(block)
                }
            }
        }

        mutating func flushPendingBlocks() {
            guard !pendingBlocks.isEmpty else { return }
            let doc = MarkdownDocumentFfi(
                blocks: pendingBlocks,
                truncated: false,
                blankLinesBefore: Data()
            )
            pendingBlocks.removeAll(keepingCapacity: true)
            let built = MarkdownMessageBuilder.build(
                for: doc,
                mentionDisplayName: mentionDisplayName,
                maxCharacters: NostrEventReaderDocument.maxReaderCharacters,
                maxNodes: NostrEventReaderDocument.maxReaderNodes
            )
            if let displayBlocks = built.blocks, !displayBlocks.isEmpty {
                items.append(.markdown(id: "md-\(nextMarkdownIndex)", blocks: displayBlocks))
                nextMarkdownIndex += 1
            }
        }

        mutating func appendPlainText(_ text: String) {
            flushPendingBlocks()
            items.append(.plainText(id: "plain-\(nextPlainIndex)", text: text))
            nextPlainIndex += 1
        }

        private mutating func splitParagraph(_ inlines: [MarkdownInlineFfi]) {
            var proseBuffer: [MarkdownInlineFfi] = []

            func flushProse() {
                guard !proseBuffer.isEmpty else { return }
                let trimmed = trimEdgeBreaks(proseBuffer)
                proseBuffer.removeAll(keepingCapacity: true)
                guard !trimmed.isEmpty else { return }
                let doc = MarkdownDocumentFfi(
                    blocks: [.paragraph(inlines: trimmed)],
                    truncated: false,
                    blankLinesBefore: Data()
                )
                let built = MarkdownMessageBuilder.build(
                    for: doc,
                    mentionDisplayName: mentionDisplayName,
                    maxCharacters: NostrEventReaderDocument.maxReaderCharacters,
                    maxNodes: NostrEventReaderDocument.maxReaderNodes
                )
                if let displayBlocks = built.blocks, !displayBlocks.isEmpty {
                    items.append(.markdown(id: "md-\(nextMarkdownIndex)", blocks: displayBlocks))
                    nextMarkdownIndex += 1
                }
            }

            for inline in inlines {
                if let promoted = promotableImage(from: inline),
                   images.count < NostrEventReaderDocument.maxReaderImages {
                    flushProse()
                    let imageItem = NostrReaderImageItem(
                        id: "inline-\(images.count):\(promoted.url.absoluteString)",
                        url: promoted.url,
                        altText: promoted.altText,
                        isCover: false
                    )
                    items.append(.image(imageItem))
                    images.append(imageItem)
                    emittedImageURLs.insert(promoted.url.absoluteString)
                } else {
                    proseBuffer.append(inline)
                }
            }
            flushProse()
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
            guard depth < MarkdownMessageBuilder.maxRenderDepth else { return false }
            for block in blocks {
                switch block {
                case .paragraph(let inlines):
                    if containsPromotableImage(in: inlines) { return true }
                case .blockQuote(let inner, _):
                    if containsPromotableImage(inBlocks: inner, depth: depth + 1) { return true }
                case .listBlock(_, _, let items):
                    if items.contains(where: { containsPromotableImage(inBlocks: $0.blocks, depth: depth + 1) }) {
                        return true
                    }
                default:
                    break
                }
            }
            return false
        }

        private func containsPromotableImage(in inlines: [MarkdownInlineFfi]) -> Bool {
            inlines.contains { promotableImage(from: $0) != nil }
        }

        private func promotableImage(from inline: MarkdownInlineFfi) -> (url: URL, altText: String?)? {
            switch inline {
            case .image(let dest, let title, let alt, let classification):
                guard classification == .web,
                      let safeURL = ContentSanitizer.imageURL(dest)
                else { return nil }
                let rawAlt = plainAltText(from: alt) ?? title
                let cleanAlt = ContentSanitizer.compactSingleLine(rawAlt, maxLength: 200)
                return (safeURL, cleanAlt)

            case .autolink(let url, _, let classification, _):
                guard classification == .web,
                      let safeURL = ContentSanitizer.imageURL(url),
                      Self.hasImagePathExtension(safeURL)
                else { return nil }
                return (safeURL, nil)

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
