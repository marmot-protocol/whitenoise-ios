import SwiftUI
import MarmotKit

/// Resolves a nostr mention entity to a known display name, nil to keep the
/// truncated-bech32 fallback. Injected so the pure builder/flattener stay
/// testable without an AppState.
typealias MarkdownMentionResolver = (MarkdownNostrEntityFfi) -> String?

/// Display model for a chat message's markdown AST: each leaf block carries a
/// pre-built `AttributedString` so the view layer is a dumb recursive walk.
///
/// Built style-agnostic — no foreground colors are baked in. The bubble owns
/// `.foregroundStyle` and `.tint`; links carry underlines so they stay
/// distinguishable when tint matches the body color (sent gradient).
enum MarkdownDisplayBlock: Equatable {
    case paragraph(AttributedString)
    case heading(AttributedString)
    case codeBlock(AttributedString, language: String? = nil)
    case blockQuote([MarkdownDisplayBlock])
    case list(items: [MarkdownDisplayListItem], tight: Bool)
    case thematicBreak
}

extension MarkdownDisplayBlock {
    var inlineText: AttributedString? {
        switch self {
        case .paragraph(let text), .heading(let text): text
        default: nil
        }
    }

    /// The menu excerpt counts at least one character per leaf, including empty blocks.
    var menuExcerptLength: Int {
        switch self {
        case .paragraph(let text), .heading(let text), .codeBlock(let text, _): max(1, text.characters.count)
        case .blockQuote(let blocks): blocks.reduce(0) { $0 + $1.menuExcerptLength }
        case .list(let items, _): items.reduce(0) { sum, item in
            sum + item.blocks.reduce(0) { $0 + $1.menuExcerptLength }
        }
        case .thematicBreak: 1
        }
    }

    static func menuExcerptBudgets(for blocks: [Self]) -> [Int] {
        let length = blocks.reduce(0) { $0 + $1.menuExcerptLength }
        return [768, 512, 384, 320, 256, 208, 168, 132, 100, 72, 48, 28, 12, 4, 2, 1].filter { $0 < length }
    }

    /// Keep the original block and inline styling up to the visible excerpt's tail.
    static func excerpt(_ blocks: [Self], characterBudget: Int,
                        emoji: Set<CustomEmojiShortcode> = [], countingBlockSeparators: Bool = false) -> [Self] {
        guard characterBudget > 0 else { return [.paragraph(AttributedString("…"))] }
        var hasText = false
        var remaining = characterBudget

        func beginField() {
            if countingBlockSeparators && hasText { remaining -= 1 }
            hasText = true
        }

        func consume(_ count: Int, hasFollowingBlock: Bool) {
            remaining -= countingBlockSeparators ? count : max(1, count)
            // One remaining separator cannot show any text from the next block.
            if countingBlockSeparators, remaining == 1, hasFollowingBlock { remaining = 0 }
        }

        func textPrefix(_ text: AttributedString, hasFollowingBlock: Bool) -> AttributedString {
            beginField()
            let prefix = text.characters.prefix(remaining)
            consume(prefix.count, hasFollowingBlock: hasFollowingBlock)
            guard remaining <= 0 else { return text }
            var end = prefix.endIndex
            if !emoji.isEmpty, end < text.endIndex {
                // Only a token that straddles the cut can lose its closing colon.
                let cut = prefix.count
                let characters = text.characters.prefix(cut + CustomEmojiShortcode.maxLength + 2)
                let matches = CustomEmojiText.matches(in: Array(characters), resolvable: emoji)
                if let match = matches.first(where: { $0.range.lowerBound < cut && cut < $0.range.upperBound }) {
                    end = text.characters.index(text.startIndex, offsetBy: match.range.upperBound)
                }
            }
            return AttributedString(text[text.startIndex..<end]) + AttributedString("…")
        }

        func blockPrefix(_ blocks: [Self], hasFollowingBlock: Bool = false) -> [Self] {
            var result: [Self] = []
            for (index, block) in blocks.enumerated() {
                guard remaining > 0 else { break }
                let more = hasFollowingBlock || index + 1 < blocks.count
                switch block {
                case .paragraph(let text): result.append(.paragraph(textPrefix(text, hasFollowingBlock: more)))
                case .heading(let text): result.append(.heading(textPrefix(text, hasFollowingBlock: more)))
                case .codeBlock(let code, let language): result.append(.codeBlock(textPrefix(code, hasFollowingBlock: more), language: language))
                case .blockQuote(let nested): result.append(.blockQuote(blockPrefix(nested, hasFollowingBlock: more)))
                case .list(let items, let tight):
                    var prefix: [MarkdownDisplayListItem] = []
                    for (itemIndex, item) in items.enumerated() {
                        guard remaining > 0 else { break }
                        prefix.append(.init(marker: item.marker,
                            blocks: blockPrefix(item.blocks, hasFollowingBlock: more || itemIndex + 1 < items.count)))
                    }
                    result.append(.list(items: prefix, tight: tight))
                case .thematicBreak:
                    if countingBlockSeparators {
                        beginField()
                        consume(1, hasFollowingBlock: more)
                        result.append(block)
                    } else {
                        remaining -= 1
                        result.append(remaining == 0 ? .paragraph(AttributedString("…")) : block)
                    }
                }
            }
            return result
        }
        return blockPrefix(blocks)
    }

    /// Plain labels from the budgeted display projection, retaining block and line breaks.
    enum TextPurpose { case search, body, excerpt }

    var textFields: [String] { textFields(for: .search) }

    func textFields(for purpose: TextPurpose) -> [String] {
        switch self {
        case .paragraph(let text), .heading(let text): [String(text.characters)]
        case .codeBlock(let code, let language): [purpose == .search ? language : nil, String(code.characters)].compactMap { $0 }
        case .blockQuote(let blocks): blocks.flatMap { $0.textFields(for: purpose) }
        case .list(let items, _): items.flatMap { $0.blocks.flatMap { $0.textFields(for: purpose) } }
        // A divider occupies its own line in the layout and has no searchable or spoken text.
        case .thematicBreak: purpose == .excerpt ? ["\u{fffc}"] : []
        }
    }
}

struct MarkdownDisplayListItem: Equatable {
    enum Marker: Equatable {
        case bullet
        case ordered(label: String)
        case task(done: Bool)
    }

    let marker: Marker
    let blocks: [MarkdownDisplayBlock]
}

/// Which instants a built message renders and how, so caches can tell which
/// rows depend on the locale and clock without re-walking the AST.
struct MarkdownTimestampUsage: Equatable {
    /// Bounds the per-row refresh bookkeeping, not the rendering.
    static let maxTrackedRelative = 16

    private(set) var count = 0
    private(set) var relativeUnixSeconds: [Int64] = []

    var containsTimestamps: Bool { count > 0 }
    var containsRelative: Bool { !relativeUnixSeconds.isEmpty }

    /// Past the bound, keeps the instants closest to the render time: they
    /// change soonest and most often, so a far-off instant never crowds out
    /// one that needs the next refresh.
    mutating func record(unixSeconds: Int64, style: MarkdownTimestampStyleFfi, now: Date) {
        count += 1
        guard MarkdownTimestampFormatter.isRelative(style),
              MarkdownTimestampFormatter.isRenderable(unixSeconds),
              !relativeUnixSeconds.contains(unixSeconds) else { return }
        guard relativeUnixSeconds.count >= Self.maxTrackedRelative else {
            relativeUnixSeconds.append(unixSeconds)
            return
        }
        let reference = Int64(now.timeIntervalSince1970)
        func distance(_ seconds: Int64) -> UInt64 { (seconds &- reference).magnitude }
        guard let farthest = relativeUnixSeconds.indices.max(by: {
            distance(relativeUnixSeconds[$0]) < distance(relativeUnixSeconds[$1])
        }), distance(unixSeconds) < distance(relativeUnixSeconds[farthest]) else { return }
        relativeUnixSeconds[farthest] = unixSeconds
    }
}

/// The clock, locale and time zone one build renders every timestamp with.
struct MarkdownTimestampRenderContext {
    var now: Date
    var locale: Locale
    var timeZone: TimeZone

    static func current() -> MarkdownTimestampRenderContext {
        MarkdownTimestampRenderContext(
            now: Date(),
            locale: MarkdownTimestampFormatter.currentLocale,
            timeZone: .autoupdatingCurrent
        )
    }
}

struct MessageMarkdownDisplayProjection: Equatable {
    let blocks: [MarkdownDisplayBlock]?
    var isTruncated = false
    let mentionedAccountIds: Set<String>
    var timestamps = MarkdownTimestampUsage()

    static func build(
        for record: AppMessageRecordFfi,
        mentionDisplayName: MarkdownMentionResolver?,
        timestampContext: MarkdownTimestampRenderContext? = nil
    ) -> MessageMarkdownDisplayProjection {
        var mentionedAccountIds = Set<String>()
        let trackingResolver: MarkdownMentionResolver = { entity in
            if let accountIdHex = NostrProfileReference.pubkeyHex(fromBech32: entity.bech32) {
                mentionedAccountIds.insert(accountIdHex)
            }
            return mentionDisplayName?(entity)
        }
        let built = MarkdownMessageBuilder.build(
            for: record.contentTokens,
            mentionDisplayName: trackingResolver,
            timestampContext: timestampContext
        )
        return MessageMarkdownDisplayProjection(
            blocks: built.blocks,
            isTruncated: built.isTruncated,
            mentionedAccountIds: mentionedAccountIds,
            timestamps: built.timestamps
        )
    }
}

nonisolated enum MarkdownMentionAttribute: AttributedStringKey {
    typealias Value = Bool
    static let name = "WhiteNoise.markdownMention"
}

/// Marks link runs synthesized from markdown images (`![alt](url)`). Those runs
/// remain tappable and copyable as links, but `LinkPreviewMetadata.previewURL`
/// excludes them so an embedded image can never trigger a link-preview fetch.
nonisolated enum MarkdownImageLinkAttribute: AttributedStringKey {
    typealias Value = Bool
    static let name = "WhiteNoise.markdownImageLink"
}

/// The absolute, unambiguous description of a rendered timestamp run.
nonisolated enum MarkdownTimestampDescriptionAttribute: AttributedStringKey {
    typealias Value = String
    static let name = "WhiteNoise.markdownTimestampDescription"

    /// Distinct descriptions in reading order, for VoiceOver custom content.
    static func descriptions(in text: AttributedString, limit: Int = 8) -> [String] {
        var out: [String] = []
        for (description, _) in text.runs[MarkdownTimestampDescriptionAttribute.self] {
            guard let description, !out.contains(description) else { continue }
            out.append(description)
            if out.count >= limit { break }
        }
        return out
    }
}

/// Walks the Rust-parsed markdown AST (`MarkdownDocumentFfi`) into the display
/// model. Pure and synchronous; testable without a Marmot runtime.
///
/// The AST arrives from untrusted relays via plaintext Rust never sanitized
/// for display, so every text run is stripped here (Trojan-Source/bidi/zero
/// width) and the whole walk is budgeted: total characters, total nodes, and
/// recursion depth — independent of Rust's own FFI depth cap.
enum MarkdownMessageBuilder {

    static let maxCharacters = ContentSanitizer.maxMessageLength
    static let maxNodes = 2000
    nonisolated static let maxRenderDepth = 24
    /// Visual indentation stops deepening past this; rendering depth continues
    /// up to `maxRenderDepth` so content isn't lost, it just stops marching
    /// rightward in narrow bubbles.
    static let maxIndentDepth = 6

    /// Schemes a message link may carry. Upstream only filters *autolink*
    /// schemes; explicit `[label](dest)` destinations arrive unfiltered, so
    /// this allowlist is the render-side gate against javascript:/data:/file:.
    private static let allowedLinkSchemes: Set<String> = [
        "http", "https", "ws", "wss", "mailto", "tel",
        "marmot", "marmot-staging",
        "whitenoise", "whitenoise-staging",
        "nostr",
    ]

    struct Budget {
        var usesStaticTimestamps = false
        var remainingCharacters = MarkdownMessageBuilder.maxCharacters
        var remainingNodes = MarkdownMessageBuilder.maxNodes
        var truncated = false
        var timestamps = MarkdownTimestampUsage()
        /// Resolved on the first timestamp so timestamp-free messages never
        /// read the locale or clock.
        var timestampContext: MarkdownTimestampRenderContext?

        mutating func resolvedTimestampContext() -> MarkdownTimestampRenderContext {
            if let timestampContext { return timestampContext }
            let context = MarkdownTimestampRenderContext.current()
            timestampContext = context
            return context
        }

        mutating func consumeNode() -> Bool {
            guard remainingNodes > 0 else {
                truncated = true
                return false
            }
            remainingNodes -= 1
            return true
        }

        mutating func take(_ text: String) -> Substring {
            guard remainingCharacters > 0 else {
                if !text.isEmpty { truncated = true }
                return Substring()
            }
            let bounded = text.prefix(remainingCharacters + 1)
            if bounded.count <= remainingCharacters, bounded.endIndex == text.endIndex {
                remainingCharacters -= bounded.count
                return bounded
            }
            truncated = true
            let cut = bounded.prefix(remainingCharacters)
            remainingCharacters = 0
            return cut
        }

        mutating func takeSanitizedTextRun(_ raw: String) -> String {
            guard remainingCharacters > 0 else {
                if !raw.isEmpty { truncated = true }
                return ""
            }
            let run = MarkdownMessageBuilder.boundedTextRun(raw, maxCharacters: remainingCharacters)
            if run.isTruncated { truncated = true }
            if run.text.utf8.count <= remainingCharacters {
                remainingCharacters -= run.text.count
                return run.text
            }
            return String(take(run.text))
        }
    }

    /// nil when the document has no blocks or nothing renderable survives
    /// sanitization — callers fall back to the plain-text bubble path.
    static func displayBlocks(
        for document: MarkdownDocumentFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        timestampContext: MarkdownTimestampRenderContext? = nil
    ) -> [MarkdownDisplayBlock]? {
        build(for: document, mentionDisplayName: mentionDisplayName, timestampContext: timestampContext).blocks
    }

    static func build(
        for document: MarkdownDocumentFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        timestampContext: MarkdownTimestampRenderContext? = nil,
        usesStaticTimestamps: Bool = false
    ) -> (blocks: [MarkdownDisplayBlock]?, timestamps: MarkdownTimestampUsage, isTruncated: Bool) {
        guard !document.blocks.isEmpty else { return (nil, MarkdownTimestampUsage(), document.truncated) }
        var budget = Budget()
        budget.usesStaticTimestamps = usesStaticTimestamps
        budget.timestampContext = timestampContext
        var blocks = walkBlocks(
            document.blocks,
            budget: &budget,
            depth: 0,
            mentionDisplayName: mentionDisplayName
        )
        guard !blocks.isEmpty else { return (nil, budget.timestamps, budget.truncated || document.truncated) }
        if budget.truncated {
            blocks.append(.paragraph(AttributedString("…")))
        }
        return (blocks, budget.timestamps, budget.truncated || document.truncated)
    }

    /// Inline flattening, exposed for tests.
    static func attributedString(
        for inlines: [MarkdownInlineFfi],
        baseFont: Font = .body,
        budget: inout Budget,
        mentionDisplayName: MarkdownMentionResolver? = nil
    ) -> AttributedString {
        if inlines.count == 1, case .text(let raw) = inlines[0] {
            guard budget.consumeNode() else { return AttributedString() }
            let piece = budget.takeSanitizedTextRun(raw)
            guard !piece.isEmpty else { return AttributedString() }
            var attributes = AttributeContainer()
            attributes.font = baseFont
            return AttributedString(piece, attributes: attributes)
        }
        var out = AttributedString()
        var context = InlineContext(baseFont: baseFont)
        context.mentionDisplayName = mentionDisplayName
        _ = walkInlines(inlines, into: &out, context: context, budget: &budget, depth: 0)
        return out
    }

    nonisolated static func truncatedBech32(_ bech32: String) -> String {
        let clean = boundedTextRun(bech32, maxCharacters: 64).text
        guard clean.count > 16 else { return clean }
        return "\(clean.prefix(8))…\(clean.suffix(4))"
    }

    /// Resolves MDK's single link-safety verdict (`MarkdownLinkVerdictFfi`) into
    /// a tappable URL, or `nil` when MDK judged the link inert. Preserves the
    /// app's own staging interop scheme (`marmot-staging:`) and valid WebSocket
    /// relay URLs (`ws://`, `wss://`) classified as `.web` while MDK returns
    /// `.inert` for them.
    static func allowedLinkURL(
        verdict: MarkdownLinkVerdictFfi,
        fallbackDest: String? = nil,
        classification: MarkdownLinkDestinationKindFfi? = nil
    ) -> URL? {
        switch verdict {
        case .inert:
            guard let fallbackDest, let url = allowedLinkURL(fallbackDest) else { return nil }
            if DeepLink.isKnownInteropScheme(url.scheme) {
                if let classification,
                   classification == .dangerous || classification == .sensitive || classification == .relative {
                    return nil
                }
                return url
            }
            if classification == .web, MessageLinkPolicy.isWebSocketScheme(url.scheme) {
                return url
            }
            return nil
        case .inApp(let url), .external(let url, _, _):
            guard let parsed = URL(string: url) else { return nil }
            if MessageLinkPolicy.isWebSocketScheme(parsed.scheme) {
                return MessageLinkPolicy.isValidWebSocketURL(parsed) ? parsed : nil
            }
            return parsed
        }
    }

    /// Collects MDK's link-safety verdicts keyed by destination URL for a parsed
    /// document. When the same URL appears multiple times, confirmation reasons
    /// are unioned so a benign autolink never suppresses a warning on a labeled link.
    static func linkVerdicts(in document: MarkdownDocumentFfi) -> [URL: MarkdownLinkVerdictFfi] {
        var verdicts: [URL: MarkdownLinkVerdictFfi] = [:]
        func walkBlocks(_ blocks: [MarkdownBlockFfi], depth: Int) {
            guard depth < maxRenderDepth else { return }
            for block in blocks {
                switch block {
                case .paragraph(let inlines), .heading(_, let inlines):
                    walkInlines(inlines, depth: depth + 1)
                case .blockQuote(let inner, _):
                    walkBlocks(inner, depth: depth + 1)
                case .listBlock(_, _, let items):
                    for item in items { walkBlocks(item.blocks, depth: depth + 1) }
                case .table(_, let header, let rows):
                    for cell in header { walkInlines(cell.inlines, depth: depth + 1) }
                    for row in rows {
                        for cell in row { walkInlines(cell.inlines, depth: depth + 1) }
                    }
                case .details(let summary, _, let inner, _):
                    walkInlines(summary, depth: depth + 1)
                    walkBlocks(inner, depth: depth + 1)
                case .codeBlock, .thematicBreak, .mathBlock:
                    break
                }
            }
        }
        func walkInlines(_ inlines: [MarkdownInlineFfi], depth: Int) {
            guard depth < maxRenderDepth else { return }
            for inline in inlines {
                switch inline {
                case .link(_, _, let children, _, let verdict):
                    record(verdict)
                    walkInlines(children, depth: depth + 1)
                case .autolink(_, _, _, let verdict):
                    record(verdict)
                case .emph(let children), .strong(let children), .strikethrough(let children):
                    walkInlines(children, depth: depth + 1)
                case .image(_, _, let alt, _):
                    walkInlines(alt, depth: depth + 1)
                case .text, .code, .math, .softBreak, .hardBreak, .nostrMention, .nostrUri, .timestamp:
                    break
                }
            }
        }
        func record(_ verdict: MarkdownLinkVerdictFfi) {
            guard let url = allowedLinkURL(verdict: verdict) else { return }
            if case .external(let raw, let host, let reasons) = verdict,
               case .external(_, let existingHost, let existingReasons) = verdicts[url] {
                var merged = existingReasons
                for reason in reasons where !merged.contains(reason) {
                    merged.append(reason)
                }
                verdicts[url] = .external(url: raw, displayHost: existingHost ?? host, confirmationReasons: merged)
            } else if verdicts[url] == nil {
                verdicts[url] = verdict
            }
        }
        walkBlocks(document.blocks, depth: 0)
        return verdicts
    }

    /// MDK's classification of a link destination is advice the renderer must
    /// enforce, ahead of the scheme allowlist. Dangerous (javascript:, data:,
    /// file:…), sensitive (nsec, ncryptsec) and relative destinations never
    /// become links. An unknown one does only for the app's own deep-link
    /// schemes MDK doesn't list (marmot-staging). Returns nil (no link,
    /// children render as plain text) for anything refused or unparseable.
    static func allowedLinkURL(_ raw: String, classification: MarkdownLinkDestinationKindFfi) -> URL? {
        guard let url = allowedLinkURL(raw) else { return nil }
        if MessageLinkPolicy.isWebSocketScheme(url.scheme) {
            return classification == .web ? url : nil
        }
        switch classification {
        case .web, .contact, .app, .nostr:
            return url
        case .unknown:
            return DeepLink.isKnownInteropScheme(url.scheme) ? url : nil
        case .relative, .dangerous, .sensitive:
            return nil
        }
    }

    /// Render-side scheme gate for link destinations. Returns nil (no link,
    /// children render as plain text) for disallowed or unparseable URLs.
    static func allowedLinkURL(_ raw: String) -> URL? {
        let run = boundedTextRun(raw, maxCharacters: ContentSanitizer.maxImageURLLength)
        let trimmed = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              allowedLinkSchemes.contains(scheme),
              let url = components.url
        else { return nil }
        if MessageLinkPolicy.isWebSocketScheme(scheme) {
            guard !run.isTruncated, MessageLinkPolicy.isValidWebSocketURL(url) else { return nil }
        }
        return url
    }

    // MARK: - Block walk

    private static func walkBlocks(
        _ blocks: [MarkdownBlockFfi],
        budget: inout Budget,
        depth: Int,
        mentionDisplayName: MarkdownMentionResolver?
    ) -> [MarkdownDisplayBlock] {
        guard depth < maxRenderDepth else {
            budget.truncated = true
            return []
        }
        var out: [MarkdownDisplayBlock] = []
        for block in blocks {
            guard budget.consumeNode() else { break }
            switch block {
            case .paragraph(let inlines):
                let attributed = attributedString(
                    for: inlines,
                    baseFont: .body,
                    budget: &budget,
                    mentionDisplayName: mentionDisplayName
                )
                if hasVisibleContent(attributed) {
                    out.append(.paragraph(attributed))
                }

            case .heading(let level, let inlines):
                let attributed = attributedString(
                    for: inlines,
                    baseFont: headingFont(level: level),
                    budget: &budget,
                    mentionDisplayName: mentionDisplayName
                )
                if hasVisibleContent(attributed) {
                    out.append(.heading(attributed))
                }

            case .thematicBreak:
                out.append(.thematicBreak)

            case .codeBlock(let kind, let info, let content):
                let language = kind == .fenced ? boundedTextRun(info, maxCharacters: 40).text.split(whereSeparator: \.isWhitespace).first.map { String($0.prefix(40)) } : nil
                appendCodeBlock(content, language: language, to: &out, budget: &budget)

            case .blockQuote(let children, _):
                let nested = walkBlocks(
                    children,
                    budget: &budget,
                    depth: depth + 1,
                    mentionDisplayName: mentionDisplayName
                )
                if !nested.isEmpty {
                    out.append(.blockQuote(nested))
                }

            case .listBlock(let kind, let tight, let items):
                let displayItems = listItems(
                    kind: kind,
                    items: items,
                    budget: &budget,
                    depth: depth,
                    mentionDisplayName: mentionDisplayName
                )
                if !displayItems.isEmpty {
                    out.append(.list(items: displayItems, tight: tight))
                }

            case .table(_, let header, let rows):
                appendTable(
                    header: header,
                    rows: rows,
                    to: &out,
                    budget: &budget,
                    mentionDisplayName: mentionDisplayName
                )

            case .mathBlock(let content):
                appendCodeBlock(content, to: &out, budget: &budget)

            case .details(let summary, _, let body, _):
                appendDetails(
                    summary: summary,
                    body: body,
                    to: &out,
                    budget: &budget,
                    depth: depth,
                    mentionDisplayName: mentionDisplayName
                )
            }
        }
        return out
    }

    private static func appendCodeBlock(
        _ content: String,
        language: String? = nil,
        to out: inout [MarkdownDisplayBlock],
        budget: inout Budget
    ) {
        var clean = budget.takeSanitizedTextRun(content)
        while clean.hasSuffix("\n") { clean.removeLast() }
        let piece = clean
        guard !piece.isEmpty, piece.contains(where: { !$0.isWhitespace }) else { return }
        var attributes = AttributeContainer()
        attributes.font = Font.body.monospaced()
        out.append(.codeBlock(AttributedString(piece, attributes: attributes), language: language))
    }

    /// Tables degrade to one bold paragraph for the header and a plain
    /// paragraph per row — chat bubbles are too narrow for real grids.
    private static func appendTable(
        header: [MarkdownTableCellFfi],
        rows: [[MarkdownTableCellFfi]],
        to out: inout [MarkdownDisplayBlock],
        budget: inout Budget,
        mentionDisplayName: MarkdownMentionResolver?
    ) {
        guard budget.consumeNode() else { return }
        if let headerLine = tableRowString(
            cells: header, bold: true, budget: &budget, mentionDisplayName: mentionDisplayName
        ) {
            out.append(.paragraph(headerLine))
        }
        for row in rows {
            guard budget.consumeNode() else { break }
            if let rowLine = tableRowString(
                cells: row, bold: false, budget: &budget, mentionDisplayName: mentionDisplayName
            ) {
                out.append(.paragraph(rowLine))
            }
        }
    }

    private static func appendDetails(
        summary: [MarkdownInlineFfi],
        body: [MarkdownBlockFfi],
        to out: inout [MarkdownDisplayBlock],
        budget: inout Budget,
        depth: Int,
        mentionDisplayName: MarkdownMentionResolver?
    ) {
        var line = AttributedString()
        var context = InlineContext(baseFont: .body)
        context.bold = true
        context.mentionDisplayName = mentionDisplayName
        _ = walkInlines(summary, into: &line, context: context, budget: &budget, depth: depth)
        if hasVisibleContent(line) {
            out.append(.paragraph(line))
        }
        let nested = walkBlocks(
            body,
            budget: &budget,
            depth: depth + 1,
            mentionDisplayName: mentionDisplayName
        )
        if !nested.isEmpty {
            out.append(.blockQuote(nested))
        }
    }

    private static func tableRowString(
        cells: [MarkdownTableCellFfi],
        bold: Bool,
        budget: inout Budget,
        mentionDisplayName: MarkdownMentionResolver?
    ) -> AttributedString? {
        var line = AttributedString()
        var context = InlineContext(baseFont: .body)
        context.bold = bold
        context.mentionDisplayName = mentionDisplayName
        for (index, cell) in cells.enumerated() {
            guard budget.consumeNode() else { break }
            if index > 0, !line.characters.isEmpty {
                line += AttributedString(String(budget.take("  ")))
            }
            _ = walkInlines(cell.inlines, into: &line, context: context, budget: &budget, depth: 0)
        }
        return hasVisibleContent(line) ? line : nil
    }

    private static func listItems(
        kind: MarkdownListKindFfi,
        items: [MarkdownListItemFfi],
        budget: inout Budget,
        depth: Int,
        mentionDisplayName: MarkdownMentionResolver?
    ) -> [MarkdownDisplayListItem] {
        var out: [MarkdownDisplayListItem] = []
        for (index, item) in items.enumerated() {
            guard budget.consumeNode() else { break }
            let blocks = walkBlocks(
                item.blocks,
                budget: &budget,
                depth: depth + 1,
                mentionDisplayName: mentionDisplayName
            )
            guard !blocks.isEmpty else { continue }
            out.append(MarkdownDisplayListItem(
                marker: marker(kind: kind, index: index, checked: item.checked),
                blocks: blocks
            ))
        }
        return out
    }

    private static func marker(
        kind: MarkdownListKindFfi,
        index: Int,
        checked: Bool?
    ) -> MarkdownDisplayListItem.Marker {
        if let checked {
            return .task(done: checked)
        }
        switch kind {
        case .bullet:
            return .bullet
        case .ordered(let start, let delimiter):
            let number = UInt64(start) + UInt64(index)
            let cleanDelimiter = delimiter == ")" ? ")" : "."
            return .ordered(label: "\(number)\(cleanDelimiter)")
        }
    }

    private static func headingFont(level: UInt8) -> Font {
        switch max(1, min(level, 6)) {
        case 1: return .title3.bold()
        case 2: return .headline
        default: return .subheadline.bold()
        }
    }

    private static func hasVisibleContent(_ attributed: AttributedString) -> Bool {
        attributed.characters.contains { !$0.isWhitespace }
    }

    // MARK: - Inline walk

    private struct InlineContext {
        var baseFont: Font
        var bold = false
        var italic = false
        var strikethrough = false
        var monospaced = false
        var isMention = false
        var isImageLink = false
        var link: URL?
        var mentionDisplayName: MarkdownMentionResolver?

        var font: Font {
            var font = baseFont
            if monospaced { font = font.monospaced() }
            if bold { font = font.bold() }
            if italic { font = font.italic() }
            return font
        }
    }

    @discardableResult
    private static func walkInlines(
        _ inlines: [MarkdownInlineFfi],
        into out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget,
        depth: Int
    ) -> Bool {
        guard depth < maxRenderDepth else {
            budget.truncated = true
            return false
        }
        var emitted = false
        for inline in inlines {
            guard budget.consumeNode() else { return emitted }
            switch inline {
            case .text(let content):
                emitted = append(content, to: &out, context: context, budget: &budget) || emitted

            case .softBreak:
                emitted = appendBreak(" ", to: &out, budget: &budget) || emitted

            case .hardBreak:
                emitted = appendBreak("\n", to: &out, budget: &budget) || emitted

            case .code(let content):
                var code = context
                code.monospaced = true
                emitted = append(content, to: &out, context: code, budget: &budget, codeBackground: true) || emitted

            case .math(let content):
                var math = context
                math.monospaced = true
                emitted = append(content, to: &out, context: math, budget: &budget, codeBackground: true) || emitted

            case .emph(let children):
                var nested = context
                nested.italic = true
                emitted = walkInlines(children, into: &out, context: nested, budget: &budget, depth: depth + 1) || emitted

            case .strong(let children):
                var nested = context
                nested.bold = true
                emitted = walkInlines(children, into: &out, context: nested, budget: &budget, depth: depth + 1) || emitted

            case .strikethrough(let children):
                var nested = context
                nested.strikethrough = true
                emitted = walkInlines(children, into: &out, context: nested, budget: &budget, depth: depth + 1) || emitted

            case .link(let dest, _, let children, let classification, let verdict):
                var nested = context
                if context.link == nil,
                   let url = allowedLinkURL(verdict: verdict, fallbackDest: dest, classification: classification) {
                    nested.link = url
                }
                emitted = walkInlines(children, into: &out, context: nested, budget: &budget, depth: depth + 1) || emitted

            case .image(let dest, _, let alt, let classification):
                emitted = appendImage(dest: dest, classification: classification, alt: alt, to: &out, context: context,
                                      budget: &budget, depth: depth) || emitted

            case .autolink(let url, _, let classification, let verdict):
                emitted = appendAutolink(
                    url,
                    classification: classification,
                    verdict: verdict,
                    to: &out,
                    context: context,
                    budget: &budget
                ) || emitted

            case .nostrMention(let entity):
                emitted = appendNostrEntity(entity, prefix: "@", to: &out, context: context, budget: &budget) || emitted

            case .nostrUri(let entity):
                emitted = appendNostrEntity(entity, prefix: "", to: &out, context: context, budget: &budget) || emitted

            case .timestamp(let unixSeconds, let style):
                emitted = appendTimestamp(unixSeconds, style: style, to: &out, context: context, budget: &budget) || emitted
            }
        }
        return emitted
    }

    /// Images are never fetched — arbitrary-host loads leak the reader's IP in
    /// an E2EE chat. The alt text renders as a link to the destination; inside
    /// an outer link the outer destination wins.
    @discardableResult
    private static func appendImage(
        dest: String,
        classification: MarkdownLinkDestinationKindFfi,
        alt: [MarkdownInlineFfi],
        to out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget,
        depth: Int
    ) -> Bool {
        var nested = context
        if context.link == nil, let url = allowedLinkURL(dest, classification: classification) {
            nested.link = url
            nested.isImageLink = true
        }
        let emittedAlt = walkInlines(alt, into: &out, context: nested, budget: &budget, depth: depth + 1)
        if emittedAlt {
            return true
        }
        return append(L10n.string("Image"), to: &out, context: nested, budget: &budget)
    }

    @discardableResult
    private static func appendAutolink(
        _ url: String,
        classification: MarkdownLinkDestinationKindFfi,
        verdict: MarkdownLinkVerdictFfi,
        to out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget
    ) -> Bool {
        var nested = context
        if context.link == nil {
            nested.link = allowedLinkURL(verdict: verdict, fallbackDest: url, classification: classification)
        }
        return append(url, to: &out, context: nested, budget: &budget)
    }

    /// npub/nprofile entities deep-link to the profile screen via a synthetic
    /// `nostr:` URL; other entity kinds render styled but inert. When the
    /// profile is known, mention tokens read `@Display Name` (bold, body font)
    /// while inline `nostr:` URLs render the resolved name without fabricating
    /// mention styling.
    @discardableResult
    private static func appendNostrEntity(
        _ entity: MarkdownNostrEntityFfi,
        prefix: String,
        to out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget
    ) -> Bool {
        var nested = context
        if context.link == nil {
            switch entity.hrp {
            case .npub, .nprofile:
                nested.link = allowedLinkURL("nostr:\(boundedTextRun(entity.bech32, maxCharacters: 512).text)")
            case .note, .nevent, .naddr, .nrelay:
                break
            }
        }
        if let name = context.mentionDisplayName?(entity) {
            nested.isMention = !prefix.isEmpty && (entity.hrp == .npub || entity.hrp == .nprofile)
            nested.bold = !nested.isMention && !prefix.isEmpty
            return append(prefix + name, to: &out, context: nested, budget: &budget)
        }
        nested.monospaced = true
        return append(prefix + truncatedBech32(entity.bech32), to: &out, context: nested, budget: &budget)
    }

    /// A renderable instant reads as a subtle chip (the inline-code tint,
    /// without the monospaced face) carrying its absolute description for
    /// VoiceOver; an unrenderable one stays literal source text.
    @discardableResult
    private static func appendTimestamp(
        _ unixSeconds: Int64,
        style: MarkdownTimestampStyleFfi,
        to out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget
    ) -> Bool {
        let render = budget.resolvedTimestampContext()
        if budget.usesStaticTimestamps {
            let text = MarkdownTimestampFormatter.staticText(unixSeconds: unixSeconds, style: style, locale: render.locale, timeZone: render.timeZone)
            return append(text, to: &out, context: context, budget: &budget, trusted: true)
        }
        budget.timestamps.record(unixSeconds: unixSeconds, style: style, now: render.now)
        let text = MarkdownTimestampFormatter.text(
            unixSeconds: unixSeconds,
            style: style,
            now: render.now,
            locale: render.locale,
            timeZone: render.timeZone
        )
        // Host-formatted, not peer text: skip the bidi strip so right-to-left
        // locales keep their date-order marks.
        guard MarkdownTimestampFormatter.isRenderable(unixSeconds) else {
            return append(text, to: &out, context: context, budget: &budget, trusted: true)
        }
        let description = MarkdownTimestampFormatter.accessibilityText(
            unixSeconds: unixSeconds,
            locale: render.locale,
            timeZone: render.timeZone
        )
        return append(
            text,
            to: &out,
            context: context,
            budget: &budget,
            trusted: true,
            timestampDescription: description
        )
    }

    @discardableResult
    private static func append(
        _ raw: String,
        to out: inout AttributedString,
        context: InlineContext,
        budget: inout Budget,
        codeBackground: Bool = false,
        trusted: Bool = false,
        timestampDescription: String? = nil
    ) -> Bool {
        let piece = trusted ? String(budget.take(raw)) : budget.takeSanitizedTextRun(raw)
        guard !piece.isEmpty else { return false }
        var attributes = AttributeContainer()
        attributes.font = context.isMention ? context.font.weight(.semibold) : context.font
        if context.isMention { attributes[MarkdownMentionAttribute.self] = true }
        if context.strikethrough {
            attributes.strikethroughStyle = .single
        }
        if let link = context.link {
            attributes.link = link
            if context.isImageLink { attributes[MarkdownImageLinkAttribute.self] = true }
            if !context.isMention { attributes.underlineStyle = .single }
        }
        if codeBackground {
            attributes.backgroundColor = Color.primary.opacity(0.08)
        }
        if let timestampDescription {
            attributes.font = context.font.monospacedDigit()
            attributes.backgroundColor = Color.primary.opacity(0.08)
            attributes[MarkdownTimestampDescriptionAttribute.self] = timestampDescription
        }
        out += AttributedString(piece, attributes: attributes)
        return true
    }

    nonisolated private static func boundedTextRun(_ raw: String, maxCharacters: Int) -> (text: String, isTruncated: Bool) {
        // Every Unicode scalar occupies at least one UTF-8 byte.
        if raw.utf8.count <= maxCharacters * 8 {
            return (ContentSanitizer.textRun(raw), false)
        }
        let scalars = raw.unicodeScalars
        let prefix = scalars.prefix(maxCharacters * 8)
        return (ContentSanitizer.textRun(String(prefix)), prefix.endIndex != scalars.endIndex)
    }

    /// Breaks are structural, not attacker text: soft → space, hard → newline,
    /// and runs never exceed one blank line (mirrors `clampBlankLineRuns`).
    @discardableResult
    private static func appendBreak(
        _ piece: String,
        to out: inout AttributedString,
        budget: inout Budget
    ) -> Bool {
        guard !out.characters.isEmpty else { return false }
        if piece == "\n" {
            let trailing = out.characters.suffix(2)
            if trailing.count == 2, trailing.allSatisfy({ $0 == "\n" }) { return false }
        } else if out.characters.last == " " || out.characters.last == "\n" {
            return false
        }
        guard !budget.take(piece).isEmpty else { return false }
        out += AttributedString(piece)
        return true
    }
}
