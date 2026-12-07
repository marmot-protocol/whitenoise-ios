import Foundation
import MarmotKit
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import whitenoise_ios

@Suite
struct ComposerFilePasteTests {
    @Test func classifiesSupportedDocumentsAudioAndVideo() {
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.pdf.identifier])
            ) == .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.zip.identifier])
            ) == .supportedFile(typeIdentifier: UTType.zip.identifier, kind: .document)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.commaSeparatedText.identifier])
            ) == .supportedFile(typeIdentifier: UTType.commaSeparatedText.identifier, kind: .document)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.json.identifier])
            ) == .supportedFile(typeIdentifier: UTType.json.identifier, kind: .document)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.mp3.identifier])
            ) == .supportedFile(typeIdentifier: UTType.mp3.identifier, kind: .audio)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.mpeg4Audio.identifier])
            ) == .supportedFile(typeIdentifier: UTType.mpeg4Audio.identifier, kind: .audio)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.mpeg4Movie.identifier])
            ) == .supportedFile(typeIdentifier: UTType.mpeg4Movie.identifier, kind: .video)
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.quickTimeMovie.identifier])
            ) == .supportedFile(typeIdentifier: UTType.quickTimeMovie.identifier, kind: .video)
        )
    }

    @Test func ordinaryTextURLAndRichTextStayInlineText() {
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.utf8PlainText.identifier])
            ) == .inlineText
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.plainText.identifier])
            ) == .inlineText
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.url.identifier, UTType.utf8PlainText.identifier])
            ) == .inlineText
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.html.identifier, UTType.utf8PlainText.identifier])
            ) == .inlineText
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(
                    registeredTypeIdentifiers: ["com.apple.uikit.attributedstring", UTType.rtf.identifier, UTType.utf8PlainText.identifier],
                    suggestedName: "note"
                )
            ) == .inlineText
        )
    }

    @Test func prefersFileURLOverInlineTextSurrogatesAndDeduplicatesMultiUTIProviders() {
        // When a text document provider advertises both public.file-url and a
        // plain-text representation (which may be a filename/URL surrogate),
        // prefer resolving the real file URL instead of the surrogate string.
        let notesWithFileURL = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.utf8PlainText.identifier, UTType.fileURL.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(notesWithFileURL)
                == .fileURL(fallbackTextTypeIdentifier: UTType.utf8PlainText.identifier)
        )

        // Standalone plain-text file provider without public.file-url (e.g.
        // NSItemProvider(contentsOf:) with suggestedName) still classifies as a
        // text document.
        let standaloneNotes = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.plainText.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(standaloneNotes)
                == .supportedFile(typeIdentifier: UTType.plainText.identifier, kind: .document)
        )

        // Multi-UTI binary file classifies once under the concrete file UTI.
        let multiUTIPdf = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.pdf.identifier, UTType.fileURL.identifier, UTType.utf8PlainText.identifier],
            suggestedName: "report.pdf"
        )
        #expect(
            ComposerPasteFilePolicy.classify(multiUTIPdf)
                == .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document)
        )
    }

    @Test func rejectsSVGAndUnsupportedMediaAsUnsupportedFile() {
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.svg.identifier])
            ) == .unsupportedFile
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.diskImage.identifier])
            ) == .unsupportedFile
        )
        #expect(
            ComposerPasteFilePolicy.classify(
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.fileURL.identifier])
            ) == .fileURL(fallbackTextTypeIdentifier: nil)
        )
    }

    @Test func routesOnlySeparateIntentionalCaptionsAndNeverFileRepresentations() {
        // A text file item advertising UTF-8 text produces NO caption index so
        // its body is never read synchronously or duplicated into the draft.
        let textFileOnly = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.utf8PlainText.identifier],
                suggestedName: "notes.txt"
            ),
        ])
        #expect(textFileOnly == .fileAttachments(fileIndices: [0], captionIndices: []))

        // A PDF item that also exposes a UTF-8 representation (filename/URL
        // surrogate) produces NO caption index.
        let pdfWithSurrogate = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.pdf.identifier, UTType.utf8PlainText.identifier],
                suggestedName: "quarterly.pdf"
            ),
        ])
        #expect(pdfWithSurrogate == .fileAttachments(fileIndices: [0], captionIndices: []))

        // A separate inline-text provider alongside a PDF routes as an
        // intentional caption item.
        let pdfAndSeparateCaption = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.pdf.identifier],
                suggestedName: "quarterly.pdf"
            ),
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.utf8PlainText.identifier]
            ),
        ])
        #expect(pdfAndSeparateCaption == .fileAttachments(fileIndices: [0], captionIndices: [1]))

        // Image-only stays on the existing #861 path.
        let imageOnly = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier]),
        ])
        #expect(imageOnly == .defaultPaste)

        // Mixed image + PDF routes both as file attachments.
        let mixedImageAndPdf = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier]),
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.pdf.identifier]),
        ])
        #expect(mixedImageAndPdf == .fileAttachments(fileIndices: [0, 1], captionIndices: []))
    }

    @Test func validatesStagingExtensionAgainstResolvedMediaType() {
        // Misleading suffix (.v2) must NOT be accepted as a PDF extension.
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: "Report.v2",
                sourceFileName: "original.pdf",
                mediaType: "application/pdf"
            ) == "Report.v2.pdf"
        )
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: "Draft.final.v3",
                sourceFileName: "tmp123",
                mediaType: "text/csv"
            ) == "Draft.final.v3.csv"
        )
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: "../../private/quarterly report.pdf",
                sourceFileName: "tmp123",
                mediaType: "application/pdf"
            ) == "quarterly-report.pdf"
        )
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: "notes",
                sourceFileName: "notes.txt",
                mediaType: "text/plain"
            ) == "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: "readme.markdown",
                sourceFileName: "readme.md",
                mediaType: "text/markdown"
            ) == "readme.markdown"
        )
        #expect(
            ComposerPasteFilePolicy.sanitizedStagingFileName(
                suggestedName: nil,
                sourceFileName: nil,
                mediaType: "application/pdf"
            ) == "attachment.pdf"
        )
    }

    @Test func sanitizedErrorNeverLeaksPrivateFilePaths() {
        let rawError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [
                NSLocalizedDescriptionKey: "The file “secret.pdf” couldn’t be opened in /var/mobile/Containers/Data/secret.pdf",
                NSFilePathErrorKey: "/var/mobile/Containers/Data/secret.pdf",
            ]
        )
        let safe = ComposerPasteFileImporter.sanitizedError(rawError)
        let presentation = UserFacingError.present(title: "Couldn't add attachment", error: safe)
        #expect(!presentation.message.contains("/var/mobile"))
        #expect(!presentation.message.contains("secret.pdf"))
        #expect(!presentation.diagnostic.contains("/var/mobile"))
    }

    @Test func sessionContextRejectsStaleAccountConversationRuntimeOrEditState() {
        final class Token {}
        let vm1 = Token()
        let vm2 = Token()
        let baseline = ComposerPasteSessionContext(
            accountRef: "acct-1",
            groupIdHex: "group-1",
            runtimeGeneration: 3,
            viewModelID: ObjectIdentifier(vm1)
        )

        #expect(baseline.isValid(
            current: baseline,
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: ComposerPasteSessionContext(accountRef: "acct-2", groupIdHex: "group-1", runtimeGeneration: 3, viewModelID: ObjectIdentifier(vm1)),
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: ComposerPasteSessionContext(accountRef: "acct-1", groupIdHex: "group-2", runtimeGeneration: 3, viewModelID: ObjectIdentifier(vm1)),
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: ComposerPasteSessionContext(accountRef: "acct-1", groupIdHex: "group-1", runtimeGeneration: 4, viewModelID: ObjectIdentifier(vm1)),
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: ComposerPasteSessionContext(accountRef: "acct-1", groupIdHex: "group-1", runtimeGeneration: 3, viewModelID: ObjectIdentifier(vm2)),
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: baseline,
            isOnScreen: false,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: baseline,
            isOnScreen: true,
            isEditing: true,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: baseline,
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: false,
            admitsNewAttachments: true,
            canAddMediaAttachments: true
        ))
        #expect(!baseline.isValid(
            current: baseline,
            isOnScreen: true,
            isEditing: false,
            hasSavedDraft: true,
            admitsNewAttachments: true,
            canAddMediaAttachments: false
        ))
    }

    @Test func stagesMisleadingSuffixPDFAndNotesFileURLOverSurrogateWithZeroTempLeaks() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1. PDF whose suggestedName has misleading ".v2" suffix must stage as
        // "Report.v2.pdf" so MediaDraftProcessor accepts it as application/pdf.
        let pdfBytes = Data("%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n".utf8)
        let pdfURL = workDir.appendingPathComponent("original.pdf")
        try pdfBytes.write(to: pdfURL)

        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "Report.v2"
        let pdfDescriptor = ComposerPasteItemDescriptor(provider: pdfProvider)
        let pdfItem = ComposerPastedFileItem(
            provider: pdfProvider,
            classification: ComposerPasteFilePolicy.classify(pdfDescriptor),
            suggestedName: pdfDescriptor.suggestedName
        )

        let pdfAttachment = try await ComposerPasteFileImporter.prepare(
            pdfItem,
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(pdfAttachment.mediaType == "application/pdf")
        #expect(pdfAttachment.fileName == "Report.v2.pdf")
        #expect(pdfAttachment.data == pdfBytes)
        #expect(try remainingItems(in: stagingDir).isEmpty)

        // 2. notes.txt advertising BOTH public.utf8-plain-text (filename surrogate)
        // AND public.file-url must import the real file contents, NOT "notes.txt".
        let realNotesBody = Data("Real notes file contents — line 1\nline 2\n".utf8)
        let notesURL = workDir.appendingPathComponent("notes.txt")
        try realNotesBody.write(to: notesURL)

        let notesProvider = NSItemProvider()
        notesProvider.suggestedName = "notes.txt"
        notesProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            completion(Data("notes.txt".utf8), nil)
            return nil
        }
        notesProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(notesURL.absoluteString.utf8), nil)
            return nil
        }

        let notesDescriptor = ComposerPasteItemDescriptor(provider: notesProvider)
        let notesClassification = ComposerPasteFilePolicy.classify(notesDescriptor)
        #expect(notesClassification == .fileURL(fallbackTextTypeIdentifier: UTType.utf8PlainText.identifier))

        let notesAttachment = try await ComposerPasteFileImporter.prepare(
            ComposerPastedFileItem(
                provider: notesProvider,
                classification: notesClassification,
                suggestedName: notesDescriptor.suggestedName
            ),
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(notesAttachment.mediaType == "text/plain")
        #expect(notesAttachment.fileName == "notes.txt")
        #expect(notesAttachment.data == realNotesBody)
        #expect(try remainingItems(in: stagingDir).isEmpty)
    }

    @Test func rejectsUnsupportedAndOversizedFileURLRepresentationsBeforeAllocation() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let dmgURL = workDir.appendingPathComponent("installer.dmg")
        try Data("not-a-supported-attachment".utf8).write(to: dmgURL)
        let dmgProvider = NSItemProvider()
        dmgProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(dmgURL.absoluteString.utf8), nil)
            return nil
        }
        let dmgItem = ComposerPastedFileItem(
            provider: dmgProvider,
            classification: .fileURL(fallbackTextTypeIdentifier: nil),
            suggestedName: "installer.dmg"
        )
        do {
            _ = try await ComposerPasteFileImporter.prepare(
                dmgItem,
                alongsideByteCounts: [],
                stagingDirectory: stagingDir
            )
            Issue.record("Expected unsupported file URL to throw")
        } catch let failure as MediaDraftProcessor.Failure {
            guard case .unsupportedAttachment = failure else {
                Issue.record("Unexpected failure: \(failure)")
                return
            }
        }
        #expect(try remainingItems(in: stagingDir).isEmpty)

        // Oversized public.file-url payload (> 8 KiB) must be rejected by file size.
        let oversizedURLFile = workDir.appendingPathComponent("huge-url.txt")
        try Data(repeating: 0x41, count: ComposerPasteFileImporter.maxFileURLRepresentationBytes + 128)
            .write(to: oversizedURLFile)
        let oversizedURLProvider = NSItemProvider()
        oversizedURLProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.fileURL.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(oversizedURLFile, false, nil)
            return nil
        }
        do {
            _ = try await ComposerPasteFileImporter.prepare(
                ComposerPastedFileItem(
                    provider: oversizedURLProvider,
                    classification: .fileURL(fallbackTextTypeIdentifier: nil),
                    suggestedName: "notes.txt"
                ),
                alongsideByteCounts: [],
                stagingDirectory: stagingDir
            )
            Issue.record("Expected oversized file-url representation to throw")
        } catch let failure as MediaDraftProcessor.Failure {
            guard case .unsupportedAttachment = failure else {
                Issue.record("Unexpected failure: \(failure)")
                return
            }
        }
        #expect(try remainingItems(in: stagingDir).isEmpty)
    }

    @Test func rejectsBatchOverflowAndStagingFailuresWithoutDataFallback() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfURL = workDir.appendingPathComponent("report.pdf")
        try Data(repeating: 0x25, count: 256).write(to: pdfURL)

        let fileCalls = Mutex(0)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            fileCalls.withLock { $0 += 1 }
            completion(pdfURL, false, nil)
            return nil
        }

        let item = ComposerPastedFileItem(
            provider: provider,
            classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
            suggestedName: "report.pdf"
        )

        // 1. Batch overflow rejects before copying.
        let limit = Int(maxFileMediaCiphertextBytes())
        do {
            _ = try await ComposerPasteFileImporter.prepare(
                item,
                alongsideByteCounts: [limit - 64],
                stagingDirectory: stagingDir
            )
            Issue.record("Expected batch transfer limit error")
        } catch let failure as MediaFileUploadFailure {
            guard case .exceedsTransferLimit = failure else {
                Issue.record("Unexpected failure: \(failure)")
                return
            }
        }
        #expect(try remainingItems(in: stagingDir).isEmpty)

        // 2. Staging I/O failure (staging path is a regular file, not a directory)
        // must fail cleanly with .sourceUnavailable and never retry via a
        // whole-payload fallback (exactly 1 provider load per prepare call).
        let blockingFile = workDir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        do {
            _ = try await ComposerPasteFileImporter.prepare(
                item,
                alongsideByteCounts: [],
                stagingDirectory: blockingFile
            )
            Issue.record("Expected staging IO failure")
        } catch let failure as MediaFileUploadFailure {
            #expect(failure == .sourceUnavailable)
        }
        #expect(fileCalls.withLock { $0 } == 2)
    }

    @Test func cancelsItemProviderProgressAndLeavesNoStagedFiles() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let started = TestLatch()
        let cancelled = TestLatch()

        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let progress = Progress(totalUnitCount: 100)
            progress.cancellationHandler = {
                cancelled.signal()
                completion(nil, false, CocoaError(.userCancelled))
            }
            started.signal()
            return progress
        }

        let item = ComposerPastedFileItem(
            provider: provider,
            classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
            suggestedName: "slow.pdf"
        )

        let importTask = Task {
            try await ComposerPasteFileImporter.prepare(
                item,
                alongsideByteCounts: [],
                stagingDirectory: stagingDir
            )
        }

        try await started.wait()
        importTask.cancel()
        try await cancelled.wait()

        do {
            _ = try await importTask.value
            Issue.record("Expected cancelled import to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        #expect(try remainingItems(in: stagingDir).isEmpty)
    }

    @MainActor
    @Test func imagePasteTextViewRoutesTextImagesNotesFileAndMixedSeparateCaptionCleanly() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }

        let textView = ImagePasteTextView()
        var pastedImages: [UIImage] = []
        var pastedBatches: [ComposerPastedFileBatch] = []
        var fallbackCount = 0

        textView.onPasteImage = { pastedImages.append($0) }
        textView.onPasteFiles = { pastedBatches.append($0) }

        // 1. Ordinary plain text falls through to system paste.
        pasteboard.items = [[UTType.utf8PlainText.identifier: "Hello world"]]
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(pastedImages.isEmpty)
        #expect(pastedBatches.isEmpty)

        // 2. Mixed image + caption preserves #861 behavior.
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let pngData = try #require(image.pngData())
        pasteboard.items = [[
            UTType.png.identifier: pngData,
            UTType.utf8PlainText.identifier: "Blue square",
        ]]
        textView.text = ""
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(pastedImages.count == 1)
        #expect(pastedBatches.isEmpty)
        #expect(textView.text == "Blue square")

        // 3. Pasted notes.txt file does NOT insert its body synchronously into textView.text
        // and produces zero caption items.
        let notesURL = workDir.appendingPathComponent("notes.txt")
        let notesBody = Data("Secret body inside notes.txt\n".utf8)
        try notesBody.write(to: notesURL)
        let notesProvider = try #require(NSItemProvider(contentsOf: notesURL))
        notesProvider.suggestedName = "notes.txt"
        pasteboard.itemProviders = [notesProvider]

        textView.text = ""
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(textView.text.isEmpty)
        let notesBatch = try #require(pastedBatches.last)
        #expect(notesBatch.files.count == 1)
        #expect(notesBatch.captions.isEmpty)

        // Stage the file-backed notes.txt provider and verify its exact bytes & name.
        let notesDescriptor = ComposerPasteItemDescriptor(provider: notesProvider)
        let preparedNotes = try await ComposerPasteFileImporter.prepare(
            ComposerPastedFileItem(
                provider: notesProvider,
                classification: ComposerPasteFilePolicy.classify(notesDescriptor),
                suggestedName: notesDescriptor.suggestedName
            ),
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(preparedNotes.mediaType == "text/plain")
        #expect(preparedNotes.fileName == "notes.txt")
        #expect(preparedNotes.data == notesBody)

        // 4. Separate intentional caption item + file-backed PDF routes both cleanly.
        let pdfURL = workDir.appendingPathComponent("quarterly.pdf")
        let pdfBytes = Data("%PDF-1.4\n%%EOF\n".utf8)
        try pdfBytes.write(to: pdfURL)
        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "quarterly.pdf"
        let captionProvider = NSItemProvider(object: "Please review Q4" as NSString)
        pasteboard.itemProviders = [pdfProvider, captionProvider]

        textView.text = ""
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(textView.text.isEmpty)
        let mixedBatch = try #require(pastedBatches.last)
        #expect(mixedBatch.files.count == 1)
        #expect(mixedBatch.captions.count == 1)

        let pdfDescriptor = ComposerPasteItemDescriptor(provider: pdfProvider)
        let preparedPdf = try await ComposerPasteFileImporter.prepare(
            ComposerPastedFileItem(
                provider: pdfProvider,
                classification: ComposerPasteFilePolicy.classify(pdfDescriptor),
                suggestedName: pdfDescriptor.suggestedName
            ),
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(preparedPdf.mediaType == "application/pdf")
        #expect(preparedPdf.fileName == "quarterly.pdf")
        #expect(preparedPdf.data == pdfBytes)

        let captionType = try #require(
            ComposerPasteFilePolicy.preferredCaptionTypeIdentifier(in: captionProvider.registeredTypeIdentifiers)
        )
        let loadedCaption = try await ComposerPasteFileImporter.loadCaption(
            ComposerPastedCaptionItem(provider: captionProvider, typeIdentifier: captionType)
        )
        #expect(loadedCaption == "Please review Q4")
        #expect(try remainingItems(in: stagingDir).isEmpty)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComposerFilePasteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func remainingItems(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }
}
