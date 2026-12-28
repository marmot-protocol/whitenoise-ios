import Contacts
import MarmotKit
import PDFKit
import SwiftUI

/// Observable runtime identity for document previews and share leases.
/// `AppState.client` is `@ObservationIgnored`, so views observe this scope instead.
@MainActor
struct DocumentRuntimeScope: Equatable {
    let ownsLiveRuntime: Bool
    let isSuspended: Bool
    let generation: Int
    let accountRef: String?
    let clientID: ObjectIdentifier?

    init(_ appState: AppState) {
        ownsLiveRuntime = appState.phaseOwnsLiveRuntime
        isSuspended = appState.runtimeSuspendedForBackground
        generation = appState.runtimeGeneration
        accountRef = appState.activeAccountRef
        clientID = appState.client.map(ObjectIdentifier.init)
    }
}

nonisolated struct DocumentPreviewSource: Equatable {
    let id: String
    let reference: MediaAttachmentReferenceFfi?
    let source: AttachmentHandoffSource
    let format: DocumentPreviewFormat?

    init(_ item: MessageMediaAttachment) {
        id = item.id
        reference = item.reference
        source = AttachmentHandoffSource(item)
        format = DocumentPreviewFormat(for: item)
    }

    func continues(_ previous: Self, outgoing: Bool, openedDraftDigest: String? = nil) -> Bool {
        if outgoing, previous.reference == nil, previous.source == .none, let openedDraftDigest,
           let reference, format != nil, format == previous.format {
            return reference.plaintextSha256.lowercased() == openedDraftDigest
        }
        guard id == previous.id, reference == previous.reference else { return false }
        if source == previous.source { return true }
        if outgoing, reference != nil, previous.source == .none { return true }
        if case .hint = previous.source, case .target(let target) = source { return previous.source.matches(target) }
        return false
    }
}

/// The row is keyed by the outgoing attachment's original slot. Keep a tap on that
/// row alive while checking the picked bytes against the first confirmed reference.
@MainActor
final class OpeningDraftDocument {
    private let original: DocumentPreviewSource
    private let bytes: Data
    private(set) var current: MessageMediaAttachment
    private(set) var digest: String?

    init?(_ item: MessageMediaAttachment, outgoing: Bool) {
        let source = DocumentPreviewSource(item)
        guard outgoing, source.reference == nil, source.source == .none, let format = source.format,
              let data = item.localData, data.count <= format.byteLimit else { return nil }
        original = source
        current = item
        bytes = data
    }

    func update(to item: MessageMediaAttachment) -> Bool {
        let next = DocumentPreviewSource(item)
        let previous = DocumentPreviewSource(current)
        if !next.continues(previous, outgoing: true, openedDraftDigest: digest) {
            guard digest == nil, previous == original, next.reference != nil, next.format == original.format else { return false }
        }
        current = item
        return true
    }

    func verify() async -> Bool {
        digest = await MediaPlaintextHash.digest(bytes)
        return DocumentPreviewSource(current).continues(original, outgoing: true, openedDraftDigest: digest)
    }
}

nonisolated enum DocumentPreviewFormat: Equatable {
    case pdf, text, markdown, contact

    init?(for item: MessageMediaAttachment) {
        var type = MediaAttachmentPolicy.canonicalMediaType(item.mediaType)
        if type.isEmpty || type == "application/octet-stream",
           let ext = MediaAttachmentPolicy.safeFileExtension(from: item.fileName),
           MediaAttachmentPolicy.supportedDocumentExtensions.contains(ext) {
            type = MediaAttachmentPolicy.mediaType(forFileExtension: ext) ?? type
        }
        switch type {
        case "application/pdf": self = .pdf
        case "text/plain": self = .text
        case "text/markdown", "text/x-markdown": self = .markdown
        case "text/vcard", "text/x-vcard": self = .contact
        default: return nil
        }
    }

    // Beyond these display budgets the existing file handoff can handle the attachment.
    var byteLimit: Int {
        switch self {
        case .pdf: 16 * 1024 * 1024
        case .text, .markdown: 64 * 1024
        case .contact: 256 * 1024
        }
    }
}

/// Locally parsed, size-bounded Markdown document ready for selectable display.
/// Embedded HTML is never executed, remote image URLs are stripped so nothing
/// loads over the network, and disallowed link schemes are downgraded to text.
nonisolated struct MarkdownDocumentPreview: Equatable, Sendable {
    let source: String
    let attributed: AttributedString

    init?(data: Data) {
        guard data.count <= DocumentPreviewFormat.markdown.byteLimit,
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        let sanitized = ContentSanitizer.textRun(decoded)
        guard !sanitized.isEmpty else { return nil }
        source = sanitized
        attributed = Self.parseMarkdown(sanitized)
    }

    private static func parseMarkdown(_ sanitized: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var parsed = try? AttributedString(markdown: sanitized, options: options),
              !parsed.characters.isEmpty else {
            return AttributedString(sanitized)
        }
        // Strip every imageURL (so remote images are never fetched) and drop
        // links whose scheme fails MessageLinkPolicy.
        let ranges = Array(parsed.runs.map(\.range))
        for range in ranges {
            if parsed[range].imageURL != nil {
                parsed[range].imageURL = nil
            }
            if let url = parsed[range].link, MessageLinkPolicy.action(for: url) == .blocked {
                parsed[range].link = nil
            }
        }
        return parsed
    }
}

nonisolated struct SharedContactPreview: Equatable, Sendable {
    let name: String?
    let emails: [String]
    let phones: [String]

    var primaryPhone: String? { phones.first }
    var primaryEmail: String? { emails.first }

    /// Concise contact lines shown inside the inline bubble row (first phone, then first email).
    var summaryLines: [String] {
        [primaryPhone, primaryEmail].compactMap { $0 }
    }

    init(name: String?, emails: [String], phones: [String]) {
        self.name = name
        self.emails = emails
        self.phones = phones
    }

    init?(data: Data) {
        guard data.count <= DocumentPreviewFormat.contact.byteLimit,
              let contacts = try? CNContactVCardSerialization.contacts(with: data),
              contacts.count == 1, let contact = contacts.first else { return nil }
        name = ContentSanitizer.compactSingleLine(CNContactFormatter.string(from: contact, style: .fullName), maxLength: 128)
            ?? ContentSanitizer.compactSingleLine(contact.organizationName, maxLength: 128)
        emails = contact.emailAddresses.compactMap { ContentSanitizer.compactSingleLine($0.value as String, maxLength: 320) }
        phones = contact.phoneNumbers.compactMap { ContentSanitizer.compactSingleLine($0.value.stringValue, maxLength: 64) }
        guard name != nil || !emails.isEmpty || !phones.isEmpty else { return nil }
    }

    /// Fallback parser matching Android's `parseSharedContactFromText` heuristic for
    /// contact-share captions when vCard bytes are unavailable or malformed.
    /// Requires at least one phone or email so an external `.vcf` with an ordinary
    /// text caption keeps its plain file-row rendering.
    init?(caption: String) {
        guard let parsed = Self.parseCaption(caption) else { return nil }
        self = parsed.preview
    }

    /// Returns true when `caption` consists solely of parsed contact-share lines
    /// (at most one name line plus phone/email lines) so Android contact shares do
    /// not render the same fields both inside the contact card and again underneath.
    static func isPureContactShareCaption(_ caption: String) -> Bool {
        parseCaption(caption)?.isPureContactCaption == true
    }

    private static func parseCaption(_ caption: String) -> (preview: SharedContactPreview, isPureContactCaption: Bool)? {
        guard caption.count <= 4_096 else { return nil }
        let sanitizedLines = caption
            .split(whereSeparator: \.isNewline)
            .compactMap { ContentSanitizer.compactSingleLine(String($0), maxLength: 320) }
        guard !sanitizedLines.isEmpty, sanitizedLines.count <= 12 else { return nil }

        var parsedName: String?
        var parsedPhones: [String] = []
        var parsedEmails: [String] = []
        var hasExtraLines = false

        for line in sanitizedLines {
            if looksLikeEmail(line) {
                if parsedEmails.count < 5 {
                    parsedEmails.append(line)
                } else {
                    hasExtraLines = true
                }
            } else if looksLikePhoneNumber(line) {
                if parsedPhones.count < 5,
                   let clean = ContentSanitizer.compactSingleLine(line, maxLength: 64) {
                    parsedPhones.append(clean)
                } else {
                    hasExtraLines = true
                }
            } else if parsedName == nil {
                parsedName = ContentSanitizer.compactSingleLine(line, maxLength: 128)
            } else {
                hasExtraLines = true
            }
        }

        guard !parsedPhones.isEmpty || !parsedEmails.isEmpty else { return nil }
        let preview = SharedContactPreview(name: parsedName, emails: parsedEmails, phones: parsedPhones)
        return (preview, !hasExtraLines)
    }

    private static func looksLikeEmail(_ line: String) -> Bool {
        guard !line.isEmpty,
              !line.contains(where: \.isWhitespace),
              !line.contains("://"),
              !line.contains("/")
        else { return false }
        let parts = line.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty,
              !domain.isEmpty,
              domain.contains("."),
              !domain.hasPrefix("."),
              !domain.hasSuffix(".")
        else { return false }
        return true
    }

    private static func looksLikePhoneNumber(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 64 else { return false }
        var digits = 0
        for scalar in line.unicodeScalars {
            if scalar.value >= 0x30 && scalar.value <= 0x39 {
                digits += 1
            } else if scalar == "+" || scalar == "-" || scalar == " " || scalar == "(" || scalar == ")" || scalar == "." {
                continue
            } else {
                return false
            }
        }
        if line.hasPrefix("+") {
            return digits >= 3
        }
        return digits >= 6
    }
}

nonisolated struct MessageDocumentPreview: Identifiable {
    enum Content {
        case pdf(PDFDocument)
        case text(String)
        case markdown(MarkdownDocumentPreview)
        case contact(SharedContactPreview)
    }

    let id = UUID()
    let content: Content

    @concurrent
    static func parse(
        data: Data,
        format: DocumentPreviewFormat,
        allowsPDFPreview: @Sendable () -> Bool = { true }
    ) async -> sending Self? {
        guard !Task.isCancelled, data.count <= format.byteLimit else { return nil }
        switch format {
        case .pdf:
            guard !Task.isCancelled, allowsPDFPreview() else { return nil }
            guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else { return nil }
            return Self(content: .pdf(document))
        case .text:
            guard let decoded = String(data: data, encoding: .utf8) else { return nil }
            let text = ContentSanitizer.textRun(decoded)
            guard !text.isEmpty else { return nil }
            return Self(content: .text(text))
        case .markdown:
            guard let markdown = MarkdownDocumentPreview(data: data) else { return nil }
            return Self(content: .markdown(markdown))
        case .contact:
            guard let card = SharedContactPreview(data: data) else { return nil }
            return Self(content: .contact(card))
        }
    }
}

@MainActor @Observable
final class DocumentSharePresentation {
    var file: AttachmentShareFile?
    private(set) var control: MediaFileTransferControlFfi?

    /// Prefer an in-app preview and hand off the original slot when it cannot be displayed.
    /// When `allowsInAppPDFPreview` returns `false` (such as under iOS Lockdown Mode),
    /// in-process `PDFDocument(data:)` parsing is skipped and tapped PDFs route through
    /// the confirmation warning and external file handoff instead.
    func openDocument(
        _ item: MessageMediaAttachment,
        using loader: ConversationMediaLoader,
        demand: AttachmentDemand,
        allowsInAppPDFPreview: (@Sendable () -> Bool)? = nil,
        isCurrent: () -> Bool,
        handoffItem: () -> MessageMediaAttachment,
        didReadSize: (Int?) -> Void
    ) async throws -> MessageDocumentPreview? {
        // Defer `LockdownModeStore.shared` to the default branch so callers and
        // tests injecting `allowsInAppPDFPreview` never initialize WebKit state.
        let allowsPDF: @Sendable () -> Bool
        if let allowsInAppPDFPreview {
            allowsPDF = allowsInAppPDFPreview
        } else {
            let lockdownStore = LockdownModeStore.shared
            allowsPDF = { !lockdownStore.isEnabledSnapshot }
        }
        let format = DocumentPreviewFormat(for: item)
        let skippedPDFForLockdown = format == .pdf && !allowsPDF()
        var attemptedBoundedRead = false
        if let format, !skippedPDFForLockdown {
            attemptedBoundedRead = true
            var requested = try await loader.documentSource(for: item)
            guard isCurrent() else { throw CancellationError() }
            requested.previewByteLimit = format.byteLimit
            do {
                let data = try await loader.data(for: requested, demand: demand)
                guard isCurrent() else { throw CancellationError() }
                didReadSize(data.count)
                // Re-check Lockdown Mode right before and inside `@concurrent parse`
                // so a toggle mid-read or across the executor hop skips `PDFDocument(data:)`.
                if format != .pdf || allowsPDF(),
                   let preview = await MessageDocumentPreview.parse(
                       data: data,
                       format: format,
                       allowsPDFPreview: allowsPDF
                   ) {
                    guard isCurrent() else { throw CancellationError() }
                    if format != .pdf || allowsPDF() {
                        return preview
                    }
                }
            } catch AttachmentReadError.previewLimitExceeded(let size) {
                guard isCurrent() else { throw CancellationError() }
                didReadSize(size)
            }
        }
        guard isCurrent() else { throw CancellationError() }
        // The bounded read already used this tap’s retry for a missing original slot.
        // A skipped Lockdown Mode PDF or non-previewable file keeps the tap's original demand.
        try await present(
            handoffItem(),
            using: loader,
            demand: attemptedBoundedRead ? .explicit : demand,
            additionalHintIsPDF: format == .pdf,
            isLockdownModeEnabled: { !allowsPDF() },
            isCurrent: isCurrent
        )
        return nil
    }

    func present(
        _ item: MessageMediaAttachment,
        using loader: ConversationMediaLoader,
        demand: AttachmentDemand,
        additionalHintIsPDF: Bool = false,
        isLockdownModeEnabled: @MainActor () -> Bool = { LockdownModeStore.shared.isEnabled },
        isCurrent: () -> Bool = { true }
    ) async throws {
        guard control == nil else { return }
        let request = MediaFileTransferControlFfi()
        control = request
        defer { if control === request { control = nil } }
        let original = try await loader.documentSource(for: item)
        guard control === request, !request.isCancelled(), isCurrent() else { throw CancellationError() }
        let opened = try await loader.shareFile(for: original, demand: demand, control: request)
        do {
            guard control === request, !request.isCancelled(), isCurrent() else { throw CancellationError() }
            guard try await loader.canShareDocument(item, opened.lease?.target) else { throw AttachmentReadError.unavailable }
            guard control === request, !request.isCancelled(), !Task.isCancelled, isCurrent() else { throw CancellationError() }
            // Re-evaluate Lockdown Mode PDF handoff policy after the final async
            // retention check so a toggle during handoff or any PDF shape still
            // requires confirmation.
            file = opened.applyingLockdownModePolicy(
                isLockdownModeEnabled: isLockdownModeEnabled(),
                additionalHintIsPDF: additionalHintIsPDF || DocumentPreviewFormat(for: item) == .pdf
            )
        } catch {
            opened.finish()
            throw error
        }
    }

    func close() {
        control?.cancel()
        control = nil
        file?.finish()
        file = nil
    }
}

private final class ConversationPDFView: PDFView, PDFViewDelegate {
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}

    // The attachment viewer handles navigation within the displayed document.
    override func perform(_ action: PDFAction) {
        if action is PDFActionGoTo { super.perform(action) }
    }
}

private struct DocumentPDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = ConversationPDFView()
        view.delegate = view
        view.autoScales = true
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct DocumentExternalLink: Identifiable, Equatable {
    let url: URL
    let allowsExternalOpen: Bool
    var id: String { url.absoluteString }
}

/// Renders plain text or locally parsed Markdown into a styled, Dynamic Type
/// `NSAttributedString` suitable for a read-only selectable `UITextView`.
enum DocumentAttributedFormatter {
    static func plainText(_ text: String, traitCollection: UITraitCollection) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection),
                .foregroundColor: UIColor.label,
            ]
        )
    }

    static func markdown(_ preview: MarkdownDocumentPreview, traitCollection: UITraitCollection) -> NSAttributedString {
        let attributed = preview.attributed
        let result = NSMutableAttributedString()
        let baseBodyFont = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let baseCodeFont = UIFontMetrics(forTextStyle: .callout).scaledFont(
            for: .monospacedSystemFont(ofSize: 14, weight: .regular),
            compatibleWith: traitCollection
        )

        var previousBlockID: Int?
        var emittedListItemIDs: Set<Int> = []
        var emittedThematicBreakIDs: Set<Int> = []

        for run in attributed.runs {
            let intentComponents = run.presentationIntent?.components ?? []
            let blockComponent = intentComponents.first
            let blockID = blockComponent?.identity

            if let previousBlockID, previousBlockID != blockID {
                result.append(NSAttributedString(string: "\n"))
            }

            let isNewBlock = blockID != previousBlockID
            previousBlockID = blockID

            let headerLevel = intentComponents.compactMap { component -> Int? in
                if case .header(let level) = component.kind { return level }
                return nil
            }.first
            let isCodeBlock = intentComponents.contains {
                if case .codeBlock = $0.kind { return true }
                return false
            }
            let quoteDepth = intentComponents.reduce(into: 0) { count, component in
                if case .blockQuote = component.kind { count += 1 }
            }
            let listDepth = intentComponents.reduce(into: 0) { count, component in
                switch component.kind {
                case .orderedList, .unorderedList: count += 1
                default: break
                }
            }
            let listItemIndex = intentComponents.firstIndex {
                if case .listItem = $0.kind { return true }
                return false
            }
            let listItemComponent = listItemIndex.map { intentComponents[$0] }
            let isThematicBreak = intentComponents.contains {
                if case .thematicBreak = $0.kind { return true }
                return false
            }

            let paragraphStyle = paragraphStyle(
                headerLevel: headerLevel,
                isCodeBlock: isCodeBlock,
                quoteDepth: quoteDepth,
                listDepth: listDepth
            )

            if isThematicBreak, let breakID = blockID, emittedThematicBreakIDs.insert(breakID).inserted {
                result.append(NSAttributedString(
                    string: "───",
                    attributes: [
                        .font: baseBodyFont,
                        .foregroundColor: UIColor.tertiaryLabel,
                        .paragraphStyle: paragraphStyle,
                    ]
                ))
                continue
            }

            if isNewBlock,
               let listItemIndex,
               let listItemComponent,
               emittedListItemIDs.insert(listItemComponent.identity).inserted,
               case .listItem(let ordinal) = listItemComponent.kind {
                let owningList = intentComponents.dropFirst(listItemIndex + 1).first { component in
                    switch component.kind {
                    case .orderedList, .unorderedList: return true
                    default: return false
                    }
                }
                let isOrdered: Bool = if case .orderedList = owningList?.kind { true } else { false }
                let marker = isOrdered ? "\(ordinal). " : "• "
                result.append(NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: baseBodyFont,
                        .foregroundColor: quoteDepth > 0 ? UIColor.secondaryLabel : UIColor.label,
                        .paragraphStyle: paragraphStyle,
                    ]
                ))
            }

            let rawSegment = ContentSanitizer.textRun(String(attributed[run.range].characters))
            let segment = isCodeBlock && rawSegment.hasSuffix("\n")
                ? String(rawSegment.dropLast())
                : rawSegment
            guard !segment.isEmpty else { continue }

            let inlineIntent = run.inlinePresentationIntent ?? []
            let font = resolvedFont(
                headerLevel: headerLevel,
                isCodeBlock: isCodeBlock,
                inlineIntent: inlineIntent,
                baseBodyFont: baseBodyFont,
                baseCodeFont: baseCodeFont,
                traitCollection: traitCollection
            )

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: quoteDepth > 0 ? UIColor.secondaryLabel : UIColor.label,
                .paragraphStyle: paragraphStyle,
            ]
            if inlineIntent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if isCodeBlock || inlineIntent.contains(.code) {
                attributes[.backgroundColor] = UIColor.secondarySystemBackground
            }
            if let url = run.link, MessageLinkPolicy.action(for: url) != .blocked {
                attributes[.link] = url
                attributes[.foregroundColor] = UIColor.tintColor
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            result.append(NSAttributedString(string: segment, attributes: attributes))
        }

        return result.length > 0 ? result : plainText(preview.source, traitCollection: traitCollection)
    }

    private static func paragraphStyle(
        headerLevel: Int?,
        isCodeBlock: Bool,
        quoteDepth: Int,
        listDepth: Int
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.paragraphSpacing = headerLevel != nil ? 8 : 10
        if let headerLevel {
            style.paragraphSpacingBefore = headerLevel <= 2 ? 12 : 8
        }
        let quoteIndent = CGFloat(min(quoteDepth, 6)) * 14
        let codeIndent: CGFloat = isCodeBlock ? 8 : 0
        let nestedListIndent = CGFloat(min(max(0, listDepth - 1), 6)) * 16
        let listHangingIndent: CGFloat = listDepth > 0 ? 18 : 0
        style.firstLineHeadIndent = quoteIndent + codeIndent + nestedListIndent
        style.headIndent = quoteIndent + codeIndent + nestedListIndent + listHangingIndent
        return style
    }

    private static func resolvedFont(
        headerLevel: Int?,
        isCodeBlock: Bool,
        inlineIntent: InlinePresentationIntent,
        baseBodyFont: UIFont,
        baseCodeFont: UIFont,
        traitCollection: UITraitCollection
    ) -> UIFont {
        if isCodeBlock || inlineIntent.contains(.code) {
            return baseCodeFont
        }
        let base: UIFont
        if let headerLevel {
            let style: UIFont.TextStyle = switch headerLevel {
            case 1: .title1
            case 2: .title2
            case 3: .title3
            default: .headline
            }
            base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traitCollection)
        } else {
            base = baseBodyFont
        }
        var traits = base.fontDescriptor.symbolicTraits
        if headerLevel != nil || inlineIntent.contains(.stronglyEmphasized) {
            traits.insert(.traitBold)
        }
        if inlineIntent.contains(.emphasized) {
            traits.insert(.traitItalic)
        }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: 0)
    }
}

/// Selectable, read-only TextKit 2 viewer for plain text and Markdown previews.
/// Never auto-detects links or fetches external link previews on long-press.
private struct DocumentTextView: UIViewRepresentable {
    enum Content {
        case text(String)
        case markdown(MarkdownDocumentPreview)
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let content: Content
    let onLinkTap: (URL) -> Void
    let onCopyLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap, onCopyLink: onCopyLink)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        context.coordinator.apply(content, dynamicTypeSize: dynamicTypeSize, to: view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onLinkTap = onLinkTap
        context.coordinator.onCopyLink = onCopyLink
        context.coordinator.apply(content, dynamicTypeSize: dynamicTypeSize, to: view)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onLinkTap: (URL) -> Void
        var onCopyLink: (URL) -> Void
        private var lastSource: String?
        private var lastIsMarkdown = false
        private var lastDynamicTypeSize: DynamicTypeSize?

        init(onLinkTap: @escaping (URL) -> Void, onCopyLink: @escaping (URL) -> Void) {
            self.onLinkTap = onLinkTap
            self.onCopyLink = onCopyLink
        }

        func apply(_ content: Content, dynamicTypeSize: DynamicTypeSize, to view: UITextView) {
            let source: String
            let isMarkdown: Bool
            switch content {
            case .text(let text):
                source = text
                isMarkdown = false
            case .markdown(let preview):
                source = preview.source
                isMarkdown = true
            }
            guard lastSource != source || lastIsMarkdown != isMarkdown || lastDynamicTypeSize != dynamicTypeSize else {
                return
            }
            lastSource = source
            lastIsMarkdown = isMarkdown
            lastDynamicTypeSize = dynamicTypeSize
            switch content {
            case .text(let text):
                view.attributedText = DocumentAttributedFormatter.plainText(text, traitCollection: view.traitCollection)
            case .markdown(let preview):
                view.attributedText = DocumentAttributedFormatter.markdown(preview, traitCollection: view.traitCollection)
            }
        }

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [weak self] _ in
                self?.onLinkTap(url)
            }
        }

        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UITextItem.MenuConfiguration? {
            guard case .link(let url) = textItem.content else { return nil }
            let action = MessageLinkPolicy.action(for: url)
            guard action != .blocked else { return nil }
            var actions: [UIAction] = []
            if action != .copyOnly(url) {
                actions.append(
                    UIAction(title: L10n.string("Open"), image: UIImage(systemName: "arrow.up.right.square")) { [weak self] _ in
                        self?.onLinkTap(url)
                    }
                )
            }
            if MessageLinkPolicy.copyText(for: url) != nil {
                actions.append(
                    UIAction(title: L10n.string("Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                        self?.onCopyLink(url)
                    }
                )
            }
            // Explicit preview: nil prevents UIKit from fetching the external URL on long-press.
            return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(children: actions))
        }
    }
}

struct MessageDocumentPreviewSheet: View {
    let preview: MessageDocumentPreview
    let item: MessageMediaAttachment
    let loader: ConversationMediaLoader
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var share = DocumentSharePresentation()
    @State private var shareFailed = false
    @State private var pendingExternalLink: DocumentExternalLink?

    var body: some View {
        NavigationStack {
            Group {
                switch preview.content {
                case .pdf(let document):
                    if !LockdownModeStore.shared.isEnabled {
                        DocumentPDFView(document: document)
                    }
                case .text(let text):
                    DocumentTextView(
                        content: .text(text),
                        onLinkTap: handleLinkTap,
                        onCopyLink: copyLink
                    )
                case .markdown(let markdown):
                    DocumentTextView(
                        content: .markdown(markdown),
                        onLinkTap: handleLinkTap,
                        onCopyLink: copyLink
                    )
                case .contact(let contact):
                    List {
                        if let name = contact.name { Text(verbatim: name).font(.headline) }
                        ForEach(Array(contact.phones.enumerated()), id: \.offset) { _, value in
                            Label { Text(verbatim: value) } icon: { Image(systemName: "phone") }
                        }
                        ForEach(Array(contact.emails.enumerated()), id: \.offset) { _, value in
                            Label { Text(verbatim: value) } icon: { Image(systemName: "envelope") }
                        }
                    }
                }
            }
            .navigationTitle(item.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        let scope = DocumentRuntimeScope(appState)
                        Task {
                            do {
                                try await share.present(
                                    item,
                                    using: loader,
                                    demand: .userTap(afterFailure: shareFailed),
                                    isCurrent: { DocumentRuntimeScope(appState) == scope }
                                )
                                shareFailed = false
                            } catch is CancellationError {
                            } catch AttachmentHandoffFailure.storageFull {
                                // The existing handoff path presents storage guidance.
                            } catch { shareFailed = true }
                        }
                    } label: {
                        if share.control != nil { ProgressView() }
                        else { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                    .disabled(share.control != nil)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if shareFailed { Text("Attachment couldn’t be read").font(.footnote).padding() }
            }
            .sheet(item: $share.file) { file in
                AttachmentShareSheet(file: file)
            }
            .onChange(of: LockdownModeStore.shared.isEnabled, initial: true) { _, isEnabled in
                if isEnabled, case .pdf = preview.content {
                    dismiss()
                }
            }
            .sheet(item: $pendingExternalLink) { link in
                MessageLinkActionSheet(
                    url: link.url,
                    onOpen: link.allowsExternalOpen ? {
                        pendingExternalLink = nil
                        openURL(link.url)
                    } : nil,
                    onCopy: {
                        pendingExternalLink = nil
                        copyLink(link.url)
                    },
                    onCancel: { pendingExternalLink = nil }
                )
                .appAppearance()
            }
        }
        .onChange(of: DocumentRuntimeScope(appState)) { _, _ in
            pendingExternalLink = nil
            share.close()
            dismiss()
        }
        .onDisappear {
            pendingExternalLink = nil
            share.close()
        }
    }

    private func handleLinkTap(_ url: URL) {
        switch MessageLinkPolicy.action(for: url) {
        case .openProfile(let npub):
            dismiss()
            appState.presentProfile(npub: npub)
        case .openChat(let groupIdHex):
            dismiss()
            appState.presentChat(groupIdHex: groupIdHex)
        case .confirmExternal(let external):
            pendingExternalLink = DocumentExternalLink(url: external, allowsExternalOpen: true)
        case .copyOnly(let copyable):
            pendingExternalLink = DocumentExternalLink(url: copyable, allowsExternalOpen: false)
        case .blocked:
            break
        }
    }

    private func copyLink(_ url: URL) {
        if let target = MessageLinkTarget(url: url) {
            MessageLinkCopyAction.copy(target, presenting: appState)
        }
    }
}
