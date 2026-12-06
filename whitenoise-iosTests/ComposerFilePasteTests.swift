import Foundation
import MarmotKit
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

    @Test func fileBackedPlainTextClassifiesAsDocumentAndMultiUTIDoesNotDuplicate() {
        let plainTextFile = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.fileURL.identifier, UTType.plainText.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(plainTextFile)
                == .supportedFile(typeIdentifier: UTType.plainText.identifier, kind: .document)
        )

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
            ) == .fileURLFallback
        )
    }

    @Test func routesMixedTextAndFilesWhileSuppressingFileURLAndFileNameEcho() {
        let pdfWithCaption = ComposerPasteFilePolicy.route(
            descriptors: [
                ComposerPasteItemDescriptor(
                    registeredTypeIdentifiers: [UTType.pdf.identifier],
                    suggestedName: "quarterly.pdf"
                )
            ],
            pasteboardString: "Please review Q4 numbers",
            pasteboardURL: nil
        )
        #expect(pdfWithCaption == .fileAttachments(indices: [0], accompanyingText: "Please review Q4 numbers"))

        let pdfWithFileNameEcho = ComposerPasteFilePolicy.route(
            descriptors: [
                ComposerPasteItemDescriptor(
                    registeredTypeIdentifiers: [UTType.pdf.identifier],
                    suggestedName: "quarterly.pdf"
                )
            ],
            pasteboardString: "quarterly.pdf",
            pasteboardURL: nil
        )
        #expect(pdfWithFileNameEcho == .fileAttachments(indices: [0], accompanyingText: nil))

        let pdfWithFileURLEcho = ComposerPasteFilePolicy.route(
            descriptors: [
                ComposerPasteItemDescriptor(
                    registeredTypeIdentifiers: [UTType.pdf.identifier],
                    suggestedName: "quarterly.pdf"
                )
            ],
            pasteboardString: "file:///private/var/mobile/Documents/quarterly.pdf",
            pasteboardURL: nil
        )
        #expect(pdfWithFileURLEcho == .fileAttachments(indices: [0], accompanyingText: nil))

        let imageOnly = ComposerPasteFilePolicy.route(
            descriptors: [
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier])
            ],
            pasteboardString: "Sunset",
            pasteboardURL: nil
        )
        #expect(imageOnly == .defaultPaste)

        let mixedImageAndPdf = ComposerPasteFilePolicy.route(
            descriptors: [
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier]),
                ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.pdf.identifier]),
            ],
            pasteboardString: nil,
            pasteboardURL: nil
        )
        #expect(mixedImageAndPdf == .fileAttachments(indices: [0, 1], accompanyingText: nil))
    }

    @Test func sanitizesStagingFileNameAndStripsTraversalComponents() {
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

    @Test func stagesSupportedPDFAndPlainTextFilesAndCleansUpStagingDirectory() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfBytes = Data("%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n".utf8)
        let pdfURL = workDir.appendingPathComponent("report.pdf")
        try pdfBytes.write(to: pdfURL)

        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "report.pdf"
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
        #expect(pdfAttachment.fileName == "report.pdf")
        #expect(pdfAttachment.data == pdfBytes)
        #expect(try remainingItems(in: stagingDir).isEmpty)

        let txtBytes = Data("Hello from a text file.\n".utf8)
        let txtURL = workDir.appendingPathComponent("notes.txt")
        try txtBytes.write(to: txtURL)

        let txtProvider = try #require(NSItemProvider(contentsOf: txtURL))
        txtProvider.suggestedName = "notes.txt"
        let txtDescriptor = ComposerPasteItemDescriptor(provider: txtProvider)
        let txtItem = ComposerPastedFileItem(
            provider: txtProvider,
            classification: ComposerPasteFilePolicy.classify(txtDescriptor),
            suggestedName: txtDescriptor.suggestedName
        )

        let txtAttachment = try await ComposerPasteFileImporter.prepare(
            txtItem,
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(txtAttachment.mediaType == "text/plain")
        #expect(txtAttachment.fileName == "notes.txt")
        #expect(txtAttachment.data == txtBytes)
        #expect(try remainingItems(in: stagingDir).isEmpty)
    }

    @Test func stagesFileURLFallbackAndRejectsUnsupportedFileURLWithZeroTempLeaks() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let csvBytes = Data("name,score\nalice,42\n".utf8)
        let csvURL = workDir.appendingPathComponent("scores.csv")
        try csvBytes.write(to: csvURL)

        let csvProvider = NSItemProvider()
        csvProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(csvURL.absoluteString.utf8), nil)
            return nil
        }
        let csvItem = ComposerPastedFileItem(
            provider: csvProvider,
            classification: .fileURLFallback,
            suggestedName: "scores.csv"
        )
        let csvAttachment = try await ComposerPasteFileImporter.prepare(
            csvItem,
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(csvAttachment.mediaType == "text/csv")
        #expect(csvAttachment.fileName == "scores.csv")
        #expect(csvAttachment.data == csvBytes)
        #expect(try remainingItems(in: stagingDir).isEmpty)

        let dmgURL = workDir.appendingPathComponent("installer.dmg")
        try Data("not-a-supported-attachment".utf8).write(to: dmgURL)
        let dmgProvider = NSItemProvider()
        dmgProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(dmgURL.absoluteString.utf8), nil)
            return nil
        }
        let dmgItem = ComposerPastedFileItem(
            provider: dmgProvider,
            classification: .fileURLFallback,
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
    }

    @Test func rejectsBatchOverflowBeforeStagingAndCleansUp() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfURL = workDir.appendingPathComponent("report.pdf")
        try Data(repeating: 0x25, count: 256).write(to: pdfURL)

        let provider = try #require(NSItemProvider(contentsOf: pdfURL))
        let item = ComposerPastedFileItem(
            provider: provider,
            classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
            suggestedName: "report.pdf"
        )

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
    @Test func imagePasteTextViewRoutesTextImagesAndFilesCleanly() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }

        let textView = ImagePasteTextView()
        var pastedImages: [UIImage] = []
        var pastedFiles: [ComposerPastedFileItem] = []
        var fallbackCount = 0

        textView.onPasteImage = { pastedImages.append($0) }
        textView.onPasteFiles = { pastedFiles.append(contentsOf: $0) }

        // 1. Ordinary plain text falls through to system paste.
        pasteboard.items = [[UTType.utf8PlainText.identifier: "Hello world"]]
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(pastedImages.isEmpty)
        #expect(pastedFiles.isEmpty)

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
        #expect(pastedFiles.isEmpty)
        #expect(textView.text == "Blue square")

        // 3. Pasted PDF + caption routes to onPasteFiles and inserts caption.
        let pdfBytes = Data("%PDF-1.4\n%%EOF\n".utf8)
        pasteboard.items = [[
            UTType.pdf.identifier: pdfBytes,
            UTType.utf8PlainText.identifier: "Quarterly PDF",
        ]]
        textView.text = ""
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(pastedFiles.count == 1)
        #expect(textView.text == "Quarterly PDF")

        // 4. The pasted PDF provider actually stages into a MediaDraftAttachment.
        let workDir = try makeTemporaryDirectory()
        let stagingDir = workDir.appendingPathComponent("staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let prepared = try await ComposerPasteFileImporter.prepare(
            try #require(pastedFiles.first),
            alongsideByteCounts: [],
            stagingDirectory: stagingDir
        )
        #expect(prepared.mediaType == "application/pdf")
        #expect(prepared.fileName.hasSuffix(".pdf"))
        #expect(prepared.data == pdfBytes)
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
