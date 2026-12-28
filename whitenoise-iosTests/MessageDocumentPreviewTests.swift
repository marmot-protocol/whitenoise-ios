import Contacts
import Foundation
import MarmotKit
import Observation
import PDFKit
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct MessageDocumentPreviewTests {
    @Test func anOpenDocumentSurvivesSendConfirmationAndClosesWhenTheKnownSourceIsReplaced() throws {
        let reference = MediaAttachmentReferenceFfi(locators: [], ciphertextSha256: "", plaintextSha256: "report",
            nonceHex: "", fileName: "Report.pdf", mediaType: "application/pdf", version: .v1, sourceEpoch: 1, dim: nil, thumbhash: nil)
        var item = try #require(MessageMediaAttachment.displayItems(from: [reference], ownerId: "outgoing").first)
        let pending = DocumentPreviewSource(item)
        item.localTarget = .init(messageIdHex: "message", sourceMessageIdHex: "first", attachmentIndex: 0)
        let confirmed = DocumentPreviewSource(item)
        #expect(confirmed.continues(pending, outgoing: true))
        #expect(!confirmed.continues(pending, outgoing: false))
        item.localTarget?.sourceMessageIdHex = "replacement"
        #expect(!DocumentPreviewSource(item).continues(confirmed, outgoing: true))
    }

    @Test func pdfPreviewShowsReadablePagesAndHandsOffFilesThatNeedAnOpeningPassword() async throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 120, height: 120))
        let pdf = renderer.pdfData { context in context.beginPage() }
        #expect(await MessageDocumentPreview.parse(data: pdf, format: .pdf) != nil)
        let document = try #require(PDFDocument(data: pdf))
        let readable = try #require(document.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "", PDFDocumentWriteOption.ownerPasswordOption: "owner"
        ]))
        let ownerProtected = try #require(PDFDocument(data: readable))
        #expect(ownerProtected.isEncrypted && !ownerProtected.isLocked)
        #expect(await MessageDocumentPreview.parse(data: readable, format: .pdf) != nil)
        let protected = try #require(document.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "viewer", PDFDocumentWriteOption.ownerPasswordOption: "owner"
        ]))
        #expect(await MessageDocumentPreview.parse(data: protected, format: .pdf) == nil)
    }

    @Test func textPreviewStripsDirectionalOverridesAndPreservesLayout() async throws {
        let bytes = Data("line one\n\tline\u{202e} two".utf8)
        let preview = try #require(await MessageDocumentPreview.parse(data: bytes, format: .text))
        guard case .text(let text) = preview.content else {
            Issue.record("Expected a text preview")
            return
        }
        #expect(text == "line one\n\tline two")
    }

    @Test func textPreviewRejectsInvalidUTF8AndOversizedInput() async {
        #expect(await MessageDocumentPreview.parse(data: Data([0xff, 0xc0]), format: .text) == nil)
        let oversized = Data(repeating: 65, count: DocumentPreviewFormat.text.byteLimit + 1)
        #expect(await MessageDocumentPreview.parse(data: oversized, format: .text) == nil)
    }

    @Test func aMultiContactCardDoesNotPresentOnlyTheFirstPerson() throws {
        let card = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Avery Stone\r\nN:Stone;Avery;;;\r\nEMAIL:avery@example.invalid\r\nEND:VCARD\r\n"
        let preview = try #require(SharedContactPreview(data: Data(card.utf8)))
        #expect(preview.name?.contains("Avery") == true)
        #expect(preview.emails == ["avery@example.invalid"])
        let second = card.replacingOccurrences(of: "Avery", with: "Robin")
        #expect(SharedContactPreview(data: Data((card + second).utf8)) == nil)
    }

    @Test func sharedContactPreviewParsesVCardVariantsRoundTripsContactCardExportAndRejectsMalformedOrOversized() throws {
        let fullCard = """
            BEGIN:VCARD\r
            VERSION:3.0\r
            FN:Ada Lovelace\r
            N:Lovelace;Ada;;;\r
            TEL:+1-555-010-9999\r
            EMAIL:ada@example.invalid\r
            END:VCARD\r
            """
        let full = try #require(SharedContactPreview(data: Data(fullCard.utf8)))
        #expect(full.name == "Ada Lovelace")
        #expect(full.primaryPhone == "+1-555-010-9999")
        #expect(full.primaryEmail == "ada@example.invalid")
        #expect(full.summaryLines == ["+1-555-010-9999", "ada@example.invalid"])

        let phoneOnlyCard = "BEGIN:VCARD\r\nVERSION:3.0\r\nTEL:+44 20 7946 0958\r\nEND:VCARD\r\n"
        let phoneOnly = try #require(SharedContactPreview(data: Data(phoneOnlyCard.utf8)))
        #expect(phoneOnly.primaryPhone == "+44 20 7946 0958")
        #expect(phoneOnly.emails.isEmpty)

        let emailOnlyCard = "BEGIN:VCARD\r\nVERSION:3.0\r\nEMAIL:only@example.invalid\r\nEND:VCARD\r\n"
        let emailOnly = try #require(SharedContactPreview(data: Data(emailOnlyCard.utf8)))
        #expect(emailOnly.primaryEmail == "only@example.invalid")
        #expect(emailOnly.phones.isEmpty)

        #expect(SharedContactPreview(data: Data("not a vcard".utf8)) == nil)
        #expect(SharedContactPreview(data: Data(repeating: 0x41, count: DocumentPreviewFormat.contact.byteLimit + 1)) == nil)

        // Round-trip ContactCardExport -> SharedContactPreview
        let exported = CNMutableContact()
        exported.givenName = "Grace"
        exported.familyName = "Hopper"
        exported.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: "+1 202-555-0142"))]
        exported.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "grace@example.invalid" as NSString)]
        let vcardData = try ContactCardExport.data(for: exported)
        let roundTripped = try #require(SharedContactPreview(data: vcardData))
        #expect(roundTripped.name?.contains("Grace") == true)
        #expect(roundTripped.primaryPhone == "+1 202-555-0142")
        #expect(roundTripped.primaryEmail == "grace@example.invalid")
        #expect(roundTripped.summaryLines == ["+1 202-555-0142", "grace@example.invalid"])
    }

    @Test func sharedContactCaptionFallbackMatchesAndroidHeuristicAndSanitizesPeerText() throws {
        let androidCaption = "Satoshi\u{202E} Nakamoto\n+1 (555) 123-4567\nsatoshi@example.invalid"
        let parsed = try #require(SharedContactPreview(caption: androidCaption))
        #expect(parsed.name == "Satoshi Nakamoto")
        #expect(parsed.primaryPhone == "+1 (555) 123-4567")
        #expect(parsed.primaryEmail == "satoshi@example.invalid")
        #expect(parsed.summaryLines == ["+1 (555) 123-4567", "satoshi@example.invalid"])

        let phoneOnly = try #require(SharedContactPreview(caption: "555-0199"))
        #expect(phoneOnly.name == nil)
        #expect(phoneOnly.primaryPhone == "555-0199")

        let emailOnly = try #require(SharedContactPreview(caption: "bob@example.invalid"))
        #expect(emailOnly.name == nil)
        #expect(emailOnly.primaryEmail == "bob@example.invalid")

        // Name-only or ordinary prose captions without phone/email must NOT trigger card rendering.
        #expect(SharedContactPreview(caption: "Alice Smith") == nil)
        #expect(SharedContactPreview(caption: "Here is the file you asked for yesterday") == nil)
        #expect(SharedContactPreview(caption: "Call me at 12345") == nil)

        // Overly long name truncates to the sanitized limit.
        let longName = String(repeating: "A", count: 300)
        let truncated = try #require(SharedContactPreview(caption: "\(longName)\nlong@example.invalid"))
        #expect((truncated.name?.count ?? 0) <= 128)

        // Real-world Contacts phone formatting (NBSP, narrow NBSP, bidi marks) is sanitized before classification.
        let formattedPhone = try #require(
            SharedContactPreview(caption: "\u{200E}+33\u{00A0}6\u{202F}12\u{00A0}34\u{00A0}56\u{00A0}78\u{202C}")
        )
        #expect(formattedPhone.name == nil)
        #expect(formattedPhone.primaryPhone == "+33 6 12 34 56 78")
        #expect(SharedContactPreview.isPureContactShareCaption(androidCaption))
        #expect(!SharedContactPreview.isPureContactShareCaption(
            "Check out this contact\nMore notes here\nbob@example.invalid"
        ))

        // Mentions, bare '@', malformed addresses, and URLs with '@' must NOT classify as emails.
        #expect(SharedContactPreview(caption: "@") == nil)
        #expect(SharedContactPreview(caption: "@alice") == nil)
        #expect(SharedContactPreview(caption: "foo@") == nil)
        #expect(SharedContactPreview(caption: "Alice\n@alice") == nil)
        #expect(SharedContactPreview(caption: "https://user@example.com/path") == nil)
        #expect(SharedContactPreview(caption: "a@b@example.com") == nil)
    }

    @Test func prefetchDocumentReturnsFullContactMetadataAndSearchRegistersSummaryLines() async throws {
        let card = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Ada Lovelace\r\nN:Lovelace;Ada;;;\r\nTEL:+1-555-010-9999\r\nEMAIL:ada@example.invalid\r\nEND:VCARD\r\n"
        let cardData = Data(card.utf8)
        let contactItem = MessageMediaAttachment(
            id: "vcard-1",
            reference: nil,
            fileName: "ada.vcf",
            mediaType: "text/vcard",
            dim: nil,
            localData: cardData
        )
        let loader = ConversationMediaLoader { _ in cardData }
        let metadata = try #require(await loader.prefetchDocument(contactItem, isVisible: true, allowed: false))
        #expect(metadata.size == cardData.count)
        #expect(metadata.contactName == "Ada Lovelace")
        #expect(metadata.contact?.phones == ["+1-555-010-9999"])
        #expect(metadata.contact?.emails == ["ada@example.invalid"])

        let search = ConversationSearchModel()
        search.containsContact = { messageID, attachmentID in
            messageID == "msg-1" && attachmentID == "vcard-1"
        }
        let preview = try #require(metadata.contact)
        search.registerContactPreview(preview, for: "vcard-1", in: "msg-1")
        #expect(search.displayedContactName(for: "vcard-1") == "Ada Lovelace")
        #expect(search.displayedContactLabels(for: "vcard-1") == [
            "Ada Lovelace",
            "+1-555-010-9999",
            "ada@example.invalid",
        ])
    }

    @Test func documentRuntimeScopeNotifiesObserversWhenRuntimeSuspendsOrChangesAccountOrPhase() async throws {
        let appState = AppState.test()
        appState.setPhase(.ready)
        appState.activeAccountRef = "account-a"

        func expectObservedChange(_ mutation: () async throws -> Void) async rethrows {
            let before = DocumentRuntimeScope(appState)
            let notified = Mutex(false)
            withObservationTracking {
                _ = DocumentRuntimeScope(appState)
            } onChange: {
                notified.withLock { $0 = true }
            }
            try await mutation()
            #expect(notified.withLock { $0 })
            #expect(DocumentRuntimeScope(appState) != before)
        }

        await expectObservedChange {
            appState.activeAccountRef = "account-b"
        }
        await expectObservedChange {
            appState.setPhase(.bootstrapping)
        }
        try await expectObservedChange {
            try await appState.runtimeLifecycle.closeForAppErasure()
        }
    }

    @Test func markdownFormatDispatchMatchesMediaTypesAndFallbackExtensions() {
        let canonical = MessageMediaAttachment(
            id: "1", reference: nil, fileName: "notes.md", mediaType: "text/markdown", dim: nil, localData: nil
        )
        let xMarkdown = MessageMediaAttachment(
            id: "2", reference: nil, fileName: "guide.markdown", mediaType: "text/x-markdown", dim: nil, localData: nil
        )
        let octetStreamMD = MessageMediaAttachment(
            id: "3", reference: nil, fileName: "README.MD", mediaType: "application/octet-stream", dim: nil, localData: nil
        )
        let emptyTypeMarkdown = MessageMediaAttachment(
            id: "4", reference: nil, fileName: "spec.markdown", mediaType: "", dim: nil, localData: nil
        )
        let plainText = MessageMediaAttachment(
            id: "5", reference: nil, fileName: "notes.md", mediaType: "text/plain", dim: nil, localData: nil
        )

        #expect(DocumentPreviewFormat(for: canonical) == .markdown)
        #expect(DocumentPreviewFormat(for: xMarkdown) == .markdown)
        #expect(DocumentPreviewFormat(for: octetStreamMD) == .markdown)
        #expect(DocumentPreviewFormat(for: emptyTypeMarkdown) == .markdown)
        #expect(DocumentPreviewFormat(for: plainText) == .text)
        #expect(DocumentPreviewFormat.markdown.byteLimit == DocumentPreviewFormat.text.byteLimit)
    }

    @Test func markdownPreviewSanitizesUnsafeLinksImagesHtmlAndRejectsMalformedOrOversizedInput() async throws {
        let source = """
        # Release\u{202e} Notes

        - [Safe](https://example.com/docs)
        - [Blocked](javascript:alert(1))
        - ![Diagram](https://evil.example/tracker.png)

        <script>alert("xss")</script>

        > Quoted line

        ```swift
        let x = 1
        ```
        """
        let preview = try #require(await MessageDocumentPreview.parse(data: Data(source.utf8), format: .markdown))
        guard case .markdown(let markdown) = preview.content else {
            Issue.record("Expected a markdown preview")
            return
        }
        #expect(!markdown.source.contains("\u{202e}"))

        // Never retain imageURLs or disallowed link schemes.
        let imageURLs = markdown.attributed.runs.compactMap(\.imageURL)
        #expect(imageURLs.isEmpty)
        let links = markdown.attributed.runs.compactMap(\.link)
        #expect(links == [URL(string: "https://example.com/docs")!])

        // Formatter scales headings and separates blocks cleanly across Dynamic Type sizes.
        let normalTraits = UITraitCollection(preferredContentSizeCategory: .large)
        let largeTraits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let renderedNormal = DocumentAttributedFormatter.markdown(markdown, traitCollection: normalTraits)
        let renderedLarge = DocumentAttributedFormatter.markdown(markdown, traitCollection: largeTraits)
        #expect(renderedNormal.string.contains("Release Notes"))
        #expect(renderedNormal.string.contains("• Safe"))
        #expect(renderedNormal.string.contains("• Blocked"))
        #expect(renderedNormal.string.contains("Quoted line"))
        #expect(renderedNormal.string.contains("let x = 1"))

        let normalHeadingFont = try #require(renderedNormal.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        let largeHeadingFont = try #require(renderedLarge.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        #expect(largeHeadingFont.pointSize > normalHeadingFont.pointSize)

        // Malformed UTF-8, empty, and oversized files return nil so openDocument falls back to handoff.
        #expect(await MessageDocumentPreview.parse(data: Data([0xff, 0xc0]), format: .markdown) == nil)
        #expect(await MessageDocumentPreview.parse(data: Data(), format: .markdown) == nil)
        let oversized = Data(repeating: 65, count: DocumentPreviewFormat.markdown.byteLimit + 1)
        #expect(await MessageDocumentPreview.parse(data: oversized, format: .markdown) == nil)
    }

    @Test func markdownFormatterResolvesMixedNestedListMarkersFromOwningList() async throws {
        let markdown = """
        1. Outer ordered
           - Nested bullet A
           - Nested bullet B
        2. Second ordered

        - Outer bullet
          1. Nested ordered 1
          2. Nested ordered 2
        """
        let preview = try #require(await MessageDocumentPreview.parse(data: Data(markdown.utf8), format: .markdown))
        guard case .markdown(let doc) = preview.content else {
            Issue.record("Expected markdown preview")
            return
        }
        let attributed = DocumentAttributedFormatter.markdown(
            doc,
            traitCollection: UITraitCollection()
        )
        let formatted = attributed.string
        let lines = formatted.components(separatedBy: "\n").filter { !$0.isEmpty }

        #expect(lines.contains("1. Outer ordered"))
        #expect(lines.contains("• Nested bullet A"))
        #expect(lines.contains("• Nested bullet B"))
        #expect(lines.contains("2. Second ordered"))
        #expect(lines.contains("• Outer bullet"))
        #expect(lines.contains("1. Nested ordered 1"))
        #expect(lines.contains("2. Nested ordered 2"))

        // Nested list items indent further than top-level list items while keeping a hanging indent.
        let nsText = formatted as NSString
        let outerRange = nsText.range(of: "Outer ordered")
        let nestedRange = nsText.range(of: "Nested bullet A")
        let outerStyle = try #require(attributed.attribute(.paragraphStyle, at: outerRange.location, effectiveRange: nil) as? NSParagraphStyle)
        let nestedStyle = try #require(attributed.attribute(.paragraphStyle, at: nestedRange.location, effectiveRange: nil) as? NSParagraphStyle)
        #expect(nestedStyle.firstLineHeadIndent > outerStyle.firstLineHeadIndent)
        #expect(nestedStyle.headIndent > nestedStyle.firstLineHeadIndent)

        // Numeric HTML character references that decode to bidi overrides after Markdown parsing are stripped.
        let entitySource = "Safe &#x202E;reversed&#x202C; text"
        let entityPreview = try #require(await MessageDocumentPreview.parse(data: Data(entitySource.utf8), format: .markdown))
        guard case .markdown(let entityDoc) = entityPreview.content else {
            Issue.record("Expected markdown preview")
            return
        }
        let entityFormatted = DocumentAttributedFormatter.markdown(entityDoc, traitCollection: UITraitCollection()).string
        #expect(!entityFormatted.contains("\u{202E}"))
        #expect(!entityFormatted.contains("\u{202C}"))
        #expect(entityFormatted.contains("Safe reversed text"))
    }

    @Test func markdownPreviewSheetRendersSelectableTextAndKeepsLinkNavigationExplicit() async throws {
        let appState = AppState.test()
        let bytes = Data("# Heading\n\nSelectable passage with [link](https://example.com).".utf8)
        let preview = try #require(await MessageDocumentPreview.parse(data: bytes, format: .markdown))
        let item = MessageMediaAttachment(
            id: "md-1", reference: nil, fileName: "notes.md", mediaType: "text/markdown", dim: nil, localData: bytes
        )
        let loader = ConversationMediaLoader { _ in bytes }

        let host = UIHostingController(
            rootView: MessageDocumentPreviewSheet(preview: preview, item: item, loader: loader)
                .environment(appState)
        )
        try await withHostedWindow(host) { window in
            try await eventually {
                window.layoutIfNeeded()
                return findFirst(UITextView.self, in: window) != nil
            }
            let textView = try #require(findFirst(UITextView.self, in: window))
            #expect(!textView.isEditable)
            #expect(textView.isSelectable)
            #expect(textView.dataDetectorTypes.isEmpty)
            #expect(textView.attributedText.string.contains("Selectable passage"))

            let range = (textView.attributedText.string as NSString).range(of: "Selectable passage")
            #expect(range.location != NSNotFound)
            textView.selectedRange = range
            #expect(textView.selectedRange == range)
        }
    }

    @Test func openDocumentFallsBackOnOversizedOrMalformedMarkdownAndDropsStaleCompletionAfterAccountSwitch() async throws {
        let item = MessageMediaAttachment(
            id: "md-open", reference: nil, fileName: "notes.md", mediaType: "text/markdown", dim: nil, localData: nil
        )
        let shareURL = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString).md")
        try Data("# Full file".utf8).write(to: shareURL)
        defer { try? FileManager.default.removeItem(at: shareURL) }

        let releaser = RecordingHandoffReleaser()
        let lease = AttachmentHandoffLease(
            lease: String(repeating: "a", count: 32),
            path: shareURL.path,
            releaser: releaser
        )

        // 1. Oversized markdown triggers original-file handoff instead of opening a preview.
        let presentation = DocumentSharePresentation()
        var handoffCalls = 0
        var reportedSize: Int?
        let oversizedLoader = ConversationMediaLoader(
            { _ in throw AttachmentReadError.previewLimitExceeded(byteCount: 128 * 1024) },
            openHandoff: { _, _ in
                handoffCalls += 1
                return lease
            },
            canShareDocument: { _, _ in true }
        )
        let oversizedPreview = try await presentation.openDocument(
            item,
            using: oversizedLoader,
            demand: .explicit,
            isCurrent: { true },
            handoffItem: { item },
            didReadSize: { reportedSize = $0 }
        )
        #expect(oversizedPreview == nil)
        #expect(handoffCalls == 1)
        #expect(reportedSize == 128 * 1024)
        #expect(presentation.file?.url == shareURL)
        presentation.close()

        // 2. Late fetch completing after closing or switching accounts throws CancellationError
        //    and neither returns a preview nor opens a share sheet.
        var stillCurrent = true
        var staleHandoffCalls = 0
        let staleLoader = ConversationMediaLoader(
            { _ in
                stillCurrent = false
                return Data("# Late markdown".utf8)
            },
            openHandoff: { _, _ in
                staleHandoffCalls += 1
                return lease
            },
            canShareDocument: { _, _ in true }
        )
        await #expect(throws: CancellationError.self) {
            _ = try await presentation.openDocument(
                item,
                using: staleLoader,
                demand: .explicit,
                isCurrent: { stillCurrent },
                handoffItem: { item },
                didReadSize: { _ in }
            )
        }
        #expect(staleHandoffCalls == 0)
        #expect(presentation.file == nil)
    }

    // MARK: - #1603 Lockdown Mode PDF Preview Gate

    private static func makePDF() -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 120, height: 120))
        return renderer.pdfData { context in context.beginPage() }
    }

    @Test func parseSkipsPDFKitWhenPDFPreviewIsDisallowedButKeepsNormalModeAndNonPDFPreviews() async throws {
        let pdf = Self.makePDF()
        // Normal mode parses valid PDFs inline.
        #expect(await MessageDocumentPreview.parse(data: pdf, format: .pdf, allowsPDFPreview: { true }) != nil)
        // Lockdown Mode skips PDFDocument(data:) completely.
        #expect(await MessageDocumentPreview.parse(data: pdf, format: .pdf, allowsPDFPreview: { false }) == nil)
        // Live policy closure is evaluated inside @concurrent parse right before PDFDocument(data:).
        let liveAllowed = Mutex<Bool>(true)
        let policyEvaluatedInsideParse = await MessageDocumentPreview.parse(
            data: pdf,
            format: .pdf,
            allowsPDFPreview: {
                liveAllowed.withLock { current -> Bool in
                    current = false
                    return false
                }
            }
        )
        #expect(policyEvaluatedInsideParse == nil)
        #expect(liveAllowed.withLock { !$0 })
        // Non-PDF formats remain unaffected when PDF preview is disabled.
        #expect(await MessageDocumentPreview.parse(data: Data("Plain text".utf8), format: .text, allowsPDFPreview: { false }) != nil)
        #expect(await MessageDocumentPreview.parse(data: Data("# Heading".utf8), format: .markdown, allowsPDFPreview: { false }) != nil)
    }

    @Test func openDocumentUnderLockdownModeSkipsPDFReadAndHandsOffWithWarningWhileKeepingNonPDFInline() async throws {
        let pdfURL = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString).pdf")
        try Self.makePDF().write(to: pdfURL)
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pdfItem = MessageMediaAttachment(
            id: "pdf-lockdown", reference: nil, fileName: "report.pdf", mediaType: "application/pdf", dim: nil, localData: nil
        )
        let releaser = RecordingHandoffReleaser()
        let lease = AttachmentHandoffLease(
            lease: String(repeating: "b", count: 32),
            path: pdfURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )

        // 1. Under Lockdown Mode, tapping a PDF never reads preview bytes into memory or calls PDFDocument(data:),
        //    preserves the original `.retry` demand, and hands off with `.lockdownModePDF`.
        let presentation = DocumentSharePresentation()
        var previewDataReads = 0
        var handoffDemands: [AttachmentDemand] = []
        let lockdownLoader = ConversationMediaLoader(
            { _ in
                previewDataReads += 1
                return Self.makePDF()
            },
            openHandoff: { requested, _ in
                handoffDemands.append(requested.demand)
                return lease
            },
            canShareDocument: { _, _ in true }
        )
        let pdfPreview = try await presentation.openDocument(
            pdfItem,
            using: lockdownLoader,
            demand: .retry,
            allowsInAppPDFPreview: { false },
            isCurrent: { true },
            handoffItem: { pdfItem },
            didReadSize: { _ in }
        )
        #expect(pdfPreview == nil)
        #expect(previewDataReads == 0)
        #expect(handoffDemands == [.retry])
        #expect(presentation.file?.url == pdfURL)
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        // 2. If Lockdown Mode enables mid-load during async data fetch, PDFKit parsing is skipped
        //    and the handoff warning path runs instead.
        let allowsPDF = Mutex<Bool>(true)
        var midLoadHandoffs = 0
        let midLoadLease = AttachmentHandoffLease(
            lease: String(repeating: "c", count: 32),
            path: pdfURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )
        let midLoadLoader = ConversationMediaLoader(
            { _ in
                allowsPDF.withLock { $0 = false }
                return Self.makePDF()
            },
            openHandoff: { _, _ in
                midLoadHandoffs += 1
                return midLoadLease
            },
            canShareDocument: { _, _ in true }
        )
        let midLoadPreview = try await presentation.openDocument(
            pdfItem,
            using: midLoadLoader,
            demand: .explicit,
            allowsInAppPDFPreview: { allowsPDF.withLock { $0 } },
            isCurrent: { true },
            handoffItem: { pdfItem },
            didReadSize: { _ in }
        )
        #expect(midLoadPreview == nil)
        #expect(midLoadHandoffs == 1)
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        // 2b. If Lockdown Mode enables AFTER the pre-parse check (across the @concurrent hop
        //     right before PDFDocument(data:)), parse re-evaluates the live closure, skips PDFKit,
        //     and falls through to handoff with the .lockdownModePDF confirmation warning.
        let hopChecks = Mutex<Int>(0)
        var hopHandoffs = 0
        let hopLease = AttachmentHandoffLease(
            lease: String(repeating: "f", count: 32),
            path: pdfURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )
        let hopLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in
                hopHandoffs += 1
                return hopLease
            },
            canShareDocument: { _, _ in true }
        )
        let hopPreview = try await presentation.openDocument(
            pdfItem,
            using: hopLoader,
            demand: .explicit,
            allowsInAppPDFPreview: {
                // Checks 1 (pre-read) and 2 (pre-parse) return true; check 3 (inside @concurrent parse)
                // and subsequent handoff check return false.
                hopChecks.withLock { count in
                    count += 1
                    return count <= 2
                }
            },
            isCurrent: { true },
            handoffItem: { pdfItem },
            didReadSize: { _ in }
        )
        #expect(hopPreview == nil)
        #expect(hopHandoffs == 1)
        #expect(hopChecks.withLock { $0 } >= 4)
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        // 2c. If a PDF falls back to handoff (e.g. preview limit exceeded) while Lockdown Mode is off,
        //     and Lockdown Mode enables during the final async retention check (canShareDocument),
        //     present(...) re-evaluates the live policy before assigning `file` and attaches .lockdownModePDF.
        let retentionAllowed = Mutex<Bool>(true)
        let retentionLease = AttachmentHandoffLease(
            lease: String(repeating: "g", count: 32),
            path: pdfURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )
        let retentionLoader = ConversationMediaLoader(
            { _ in throw AttachmentReadError.previewLimitExceeded(byteCount: 20 * 1024 * 1024) },
            openHandoff: { _, _ in retentionLease },
            canShareDocument: { _, _ in
                retentionAllowed.withLock { $0 = false }
                return true
            }
        )
        let retentionPreview = try await presentation.openDocument(
            pdfItem,
            using: retentionLoader,
            demand: .explicit,
            allowsInAppPDFPreview: { retentionAllowed.withLock { $0 } },
            isCurrent: { true },
            handoffItem: { pdfItem },
            didReadSize: { _ in }
        )
        #expect(retentionPreview == nil)
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        // 3. A higher-severity file mismatch warning is preserved rather than replaced by .lockdownModePDF.
        let mismatchURL = FileManager.default.temporaryDirectory.appendingPathComponent("trap-\(UUID().uuidString).mobileconfig")
        try Data("fake".utf8).write(to: mismatchURL)
        defer { try? FileManager.default.removeItem(at: mismatchURL) }
        let mismatchLease = AttachmentHandoffLease(
            lease: String(repeating: "d", count: 32),
            path: mismatchURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )
        let mismatchLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in mismatchLease },
            canShareDocument: { _, _ in true }
        )
        _ = try await presentation.openDocument(
            pdfItem,
            using: mismatchLoader,
            demand: .explicit,
            allowsInAppPDFPreview: { false },
            isCurrent: { true },
            handoffItem: { pdfItem },
            didReadSize: { _ in }
        )
        #expect(presentation.file?.warning == .riskyType(fileExtension: "mobileconfig"))
        presentation.close()

        // 4. Cancellation during Lockdown Mode PDF handoff drops the result and releases the lease cleanly.
        var stillCurrent = true
        let cancelledLeaseID = String(repeating: "e", count: 32)
        let cancelledLease = AttachmentHandoffLease(
            lease: cancelledLeaseID,
            path: pdfURL.path,
            declaredMediaType: "application/pdf",
            releaser: releaser
        )
        let cancelledLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in
                stillCurrent = false
                return cancelledLease
            },
            canShareDocument: { _, _ in true }
        )
        await #expect(throws: CancellationError.self) {
            _ = try await presentation.openDocument(
                pdfItem,
                using: cancelledLoader,
                demand: .explicit,
                allowsInAppPDFPreview: { false },
                isCurrent: { stillCurrent },
                handoffItem: { pdfItem },
                didReadSize: { _ in }
            )
        }
        #expect(presentation.file == nil)
        try await eventually { await releaser.releasedLeases.contains(cancelledLeaseID) }

        // 4b. Non-standard PDF MIME (`application/x-pdf`) with `.pdf` extension and
        //     extensionless `application/octet-stream` verified by MDK as `.pdf` both
        //     receive `.lockdownModePDF` through the centralized policy across all handoff surfaces.
        let nonStandardItem = MessageMediaAttachment(
            id: "xpdf-lockdown", reference: nil, fileName: "invoice.pdf", mediaType: "application/x-pdf", dim: nil, localData: nil
        )
        let nonStandardLease = AttachmentHandoffLease(
            lease: String(repeating: "h", count: 32),
            path: pdfURL.path,
            declaredMediaType: "application/x-pdf",
            verification: AttachmentVerificationFfi(
                kind: .pdf,
                declaredMediaType: "application/x-pdf",
                declaredMatch: .unrecognized,
                openClass: .document,
                fileName: "invoice.pdf"
            ),
            releaser: releaser
        )
        let nonStandardShare = AttachmentShareFile(lease: nonStandardLease)
        #expect(nonStandardShare.warning == nil)
        #expect(nonStandardShare.applyingLockdownModePolicy(isLockdownModeEnabled: true).warning == .lockdownModePDF)
        #expect(nonStandardShare.applyingLockdownModePolicy(isLockdownModeEnabled: false).warning == nil)
        let nonStandardLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in nonStandardLease },
            canShareDocument: { _, _ in true }
        )
        _ = try await presentation.openDocument(
            nonStandardItem,
            using: nonStandardLoader,
            demand: .explicit,
            allowsInAppPDFPreview: { false },
            isCurrent: { true },
            handoffItem: { nonStandardItem },
            didReadSize: { _ in }
        )
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        let extensionlessURL = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString)")
        try Self.makePDF().write(to: extensionlessURL)
        defer { try? FileManager.default.removeItem(at: extensionlessURL) }
        let verifiedPDFItem = MessageMediaAttachment(
            id: "verified-pdf-lockdown", reference: nil, fileName: "report", mediaType: "application/octet-stream", dim: nil, localData: nil
        )
        let verifiedPDFLease = AttachmentHandoffLease(
            lease: String(repeating: "i", count: 32),
            path: extensionlessURL.path,
            declaredMediaType: "application/octet-stream",
            verification: AttachmentVerificationFfi(
                kind: .pdf,
                declaredMediaType: "application/octet-stream",
                declaredMatch: .unrecognized,
                openClass: .document,
                fileName: "report"
            ),
            releaser: releaser
        )
        let verifiedPDFShare = AttachmentShareFile(lease: verifiedPDFLease)
        #expect(verifiedPDFShare.warning == nil)
        #expect(verifiedPDFShare.applyingLockdownModePolicy(isLockdownModeEnabled: true).warning == .lockdownModePDF)
        let verifiedPDFLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in verifiedPDFLease },
            canShareDocument: { _, _ in true }
        )
        _ = try await presentation.openDocument(
            verifiedPDFItem,
            using: verifiedPDFLoader,
            demand: .explicit,
            allowsInAppPDFPreview: { false },
            isCurrent: { true },
            handoffItem: { verifiedPDFItem },
            didReadSize: { _ in }
        )
        #expect(presentation.file?.warning == .lockdownModePDF)
        presentation.close()

        // Host-only exports (unsent drafts without a lease) never receive a received-file warning.
        #expect(AttachmentShareFile(hostURL: pdfURL).applyingLockdownModePolicy(isLockdownModeEnabled: true).warning == nil)

        // 5. Non-PDF previews (text, Markdown, contact cards) continue opening inline under Lockdown Mode.
        let markdownItem = MessageMediaAttachment(
            id: "md-lockdown", reference: nil, fileName: "guide.md", mediaType: "text/markdown", dim: nil, localData: nil
        )
        let textItem = MessageMediaAttachment(
            id: "txt-lockdown", reference: nil, fileName: "notes.txt", mediaType: "text/plain", dim: nil, localData: nil
        )
        let vcardItem = MessageMediaAttachment(
            id: "vcf-lockdown", reference: nil, fileName: "alice.vcf", mediaType: "text/vcard", dim: nil, localData: nil
        )
        let vcardData = Data("BEGIN:VCARD\nVERSION:3.0\nFN:Alice\nTEL:+15551234567\nEND:VCARD\n".utf8)
        let nonPDFLoader = ConversationMediaLoader(
            { media in
                switch media.id {
                case "md-lockdown": return Data("# Hello".utf8)
                case "txt-lockdown": return Data("Notes".utf8)
                default: return vcardData
                }
            },
            openHandoff: { _, _ in nil },
            canShareDocument: { _, _ in true }
        )
        let mdPreview = try await presentation.openDocument(
            markdownItem, using: nonPDFLoader, demand: .explicit,
            allowsInAppPDFPreview: { false }, isCurrent: { true }, handoffItem: { markdownItem }, didReadSize: { _ in }
        )
        let txtPreview = try await presentation.openDocument(
            textItem, using: nonPDFLoader, demand: .explicit,
            allowsInAppPDFPreview: { false }, isCurrent: { true }, handoffItem: { textItem }, didReadSize: { _ in }
        )
        let vcfPreview = try await presentation.openDocument(
            vcardItem, using: nonPDFLoader, demand: .explicit,
            allowsInAppPDFPreview: { false }, isCurrent: { true }, handoffItem: { vcardItem }, didReadSize: { _ in }
        )
        #expect(mdPreview != nil)
        #expect(txtPreview != nil)
        #expect(vcfPreview != nil)

        // 6. Normal mode continues to preview valid PDFs inline.
        let normalPDFLoader = ConversationMediaLoader(
            { _ in Self.makePDF() },
            openHandoff: { _, _ in nil },
            canShareDocument: { _, _ in true }
        )
        let normalPDFPreview = try await presentation.openDocument(
            pdfItem, using: normalPDFLoader, demand: .explicit,
            allowsInAppPDFPreview: { true }, isCurrent: { true }, handoffItem: { pdfItem }, didReadSize: { _ in }
        )
        if case .pdf(let doc) = normalPDFPreview?.content {
            #expect(doc.pageCount == 1)
        } else {
            Issue.record("Expected inline PDF preview in normal mode")
        }
    }

    private func findFirst<V: UIView>(_ type: V.Type, in root: UIView) -> V? {
        if let match = root as? V { return match }
        for subview in root.subviews {
            if let match = findFirst(type, in: subview) { return match }
        }
        return nil
    }
}

private actor RecordingHandoffReleaser: AttachmentHandoffReleasing {
    private(set) var releasedLeases: [String] = []

    func releaseAttachmentHandoff(lease: String) async throws {
        releasedLeases.append(lease)
    }
}
