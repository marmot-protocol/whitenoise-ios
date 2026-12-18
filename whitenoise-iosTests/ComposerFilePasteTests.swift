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

    @Test func ordinaryTextRichTextPDFAndSpreadsheetRangesStayInlineText() {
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

        // Rich-text copy (e.g. Pages/Keynote over Universal Clipboard) carrying
        // UTF-8 + RTF + PDF with no file signal stays inline text.
        let richTextWithPDF = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.utf8PlainText.identifier, UTType.rtf.identifier, UTType.pdf.identifier]
        )
        #expect(ComposerPasteFilePolicy.classify(richTextWithPDF) == .inlineText)
        #expect(ComposerPasteFilePolicy.route(descriptors: [richTextWithPDF]) == .defaultPaste)

        // Copied spreadsheet range carrying an unsupported spreadsheet type
        // alongside UTF-8 text and no file signal stays inline text.
        let spreadsheetRange = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.spreadsheet.identifier, UTType.utf8PlainText.identifier]
        )
        #expect(ComposerPasteFilePolicy.classify(spreadsheetRange) == .inlineText)
        #expect(ComposerPasteFilePolicy.route(descriptors: [spreadsheetRange]) == .defaultPaste)
    }

    @Test func prefersFileURLOverInlineTextSurrogatesAndDeduplicatesMultiUTIProviders() {
        let notesWithFileURL = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.utf8PlainText.identifier, UTType.fileURL.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(notesWithFileURL)
                == .fileURL(fallbackTextTypeIdentifier: nil)
        )

        let notesWithOpenInPlaceFallback = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.utf8PlainText.identifier, UTType.fileURL.identifier],
            openInPlaceTypeIdentifiers: [UTType.utf8PlainText.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(notesWithOpenInPlaceFallback)
                == .fileURL(fallbackTextTypeIdentifier: UTType.utf8PlainText.identifier)
        )

        let standaloneNotes = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.plainText.identifier],
            suggestedName: "notes.txt"
        )
        #expect(
            ComposerPasteFilePolicy.classify(standaloneNotes)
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
            ) == .fileURL(fallbackTextTypeIdentifier: nil)
        )
    }

    @Test func routesOnlySeparateIntentionalCaptionsAndNeverFileRepresentations() {
        let textFileOnly = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.utf8PlainText.identifier],
                suggestedName: "notes.txt"
            ),
        ])
        #expect(textFileOnly == .fileAttachments(fileIndices: [0], captionIndices: []))

        let pdfWithSurrogate = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(
                registeredTypeIdentifiers: [UTType.pdf.identifier, UTType.utf8PlainText.identifier],
                suggestedName: "quarterly.pdf"
            ),
        ])
        #expect(pdfWithSurrogate == .fileAttachments(fileIndices: [0], captionIndices: []))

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

        let imageOnly = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier]),
        ])
        #expect(imageOnly == .defaultPaste)

        let mixedImageAndPdf = ComposerPasteFilePolicy.route(descriptors: [
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.png.identifier]),
            ComposerPasteItemDescriptor(registeredTypeIdentifiers: [UTType.pdf.identifier]),
        ])
        #expect(mixedImageAndPdf == .fileAttachments(fileIndices: [0, 1], captionIndices: []))
    }

    @Test func validatesStagingExtensionAgainstResolvedMediaType() {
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

    @Test func stagesMisleadingSuffixPDFAndNotesFileURLOverSurrogateForFilesPickerPath() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1. PDF with misleading ".v2" suffix stages as "Report.v2.pdf" and
        // flows cleanly through MediaDraftProcessor.preparedAttachment(fromFileURL:).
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

        // 2. notes.txt advertising BOTH public.utf8-plain-text (filename surrogate)
        // AND public.file-url stages the real file bytes, NOT "notes.txt".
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
        #expect(notesClassification == .fileURL(fallbackTextTypeIdentifier: nil))

        let notesItem = ComposerPastedFileItem(
            provider: notesProvider,
            classification: notesClassification,
            suggestedName: notesDescriptor.suggestedName
        )

        let staging = await ComposerPasteFileImporter.stageFiles(
            [pdfItem, notesItem],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        let stagingDir = try #require(staging.stagingDirectory)
        defer { ComposerPasteFileImporter.removeStagingDirectory(stagingDir) }
        #expect(!staging.hadOverflow)
        #expect(staging.firstFailure == nil)
        try #require(staging.stagedURLs.count == 2)

        let pdfAttachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[0])
        #expect(pdfAttachment.mediaType == "application/pdf")
        #expect(pdfAttachment.fileName == "Report.v2.pdf")
        #expect(pdfAttachment.data == pdfBytes)

        let notesAttachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[1])
        #expect(notesAttachment.mediaType == "text/plain")
        #expect(notesAttachment.fileName == "notes.txt")
        #expect(notesAttachment.data == realNotesBody)

        ComposerPasteFileImporter.removeStagingDirectory(stagingDir)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @Test func unsupportedItemsReportFailureWithoutConsumingMaxFileSlots() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfURL = workDir.appendingPathComponent("quarterly.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfURL)
        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "quarterly.pdf"

        let unsupportedItem = ComposerPastedFileItem(
            provider: NSItemProvider(),
            classification: .unsupportedFile,
            suggestedName: "vector.svg"
        )
        let supportedItem = ComposerPastedFileItem(
            provider: pdfProvider,
            classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
            suggestedName: "quarterly.pdf"
        )

        let staging = await ComposerPasteFileImporter.stageFiles(
            [unsupportedItem, supportedItem],
            maxFiles: 1,
            stagingRoot: stagingRoot
        )
        defer {
            if let dir = staging.stagingDirectory {
                ComposerPasteFileImporter.removeStagingDirectory(dir)
            }
        }

        #expect(staging.stagedURLs.count == 1)
        #expect(!staging.hadOverflow)
        let failure = try #require(staging.firstFailure as? MediaDraftProcessor.Failure)
        guard case .unsupportedAttachment = failure else {
            Issue.record("Expected unsupportedAttachment, got \(failure)")
            return
        }
    }

    @Test func rejectsUnsupportedAndOversizedFileURLRepresentationsBeforeAllocation() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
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
        let dmgResult = await ComposerPasteFileImporter.stageFiles(
            [dmgItem],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        #expect(dmgResult.stagingDirectory == nil)
        #expect(dmgResult.stagedURLs.isEmpty)
        let dmgFailure = try #require(dmgResult.firstFailure as? MediaDraftProcessor.Failure)
        guard case .unsupportedAttachment = dmgFailure else {
            Issue.record("Unexpected failure: \(dmgFailure)")
            return
        }
        #expect(try remainingItems(in: stagingRoot).isEmpty)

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
        let oversizedResult = await ComposerPasteFileImporter.stageFiles(
            [
                ComposerPastedFileItem(
                    provider: oversizedURLProvider,
                    classification: .fileURL(fallbackTextTypeIdentifier: nil),
                    suggestedName: "notes.txt"
                ),
            ],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        #expect(oversizedResult.stagingDirectory == nil)
        #expect(oversizedResult.stagedURLs.isEmpty)
        #expect((oversizedResult.firstFailure as? MediaFileUploadFailure) == .sourceUnavailable)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @Test func stagingFailuresNeverRetryViaWholePayloadFallback() async throws {
        let workDir = try makeTemporaryDirectory()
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

        let blockingFile = workDir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        do {
            _ = try await ComposerPasteFileImporter.stageItem(item, stagingDirectory: blockingFile)
            Issue.record("Expected staging IO failure")
        } catch let failure as MediaFileUploadFailure {
            #expect(failure == .sourceUnavailable)
        }
        #expect(fileCalls.withLock { $0 } == 1)
    }

    @Test func cancelsItemProviderProgressAndLeavesNoStagedFiles() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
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
            await ComposerPasteFileImporter.stageFiles(
                [item],
                maxFiles: 10,
                stagingRoot: stagingRoot
            )
        }

        try await started.wait()
        importTask.cancel()
        try await cancelled.wait()

        let result = await importTask.value
        #expect(result.stagingDirectory == nil)
        #expect(result.stagedURLs.isEmpty)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @Test func stagesExtensionlessAndUnknownExtensionTempFilesUsingAdvertisedTypeIdentifier() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1. Extensionless temp file returned for com.adobe.pdf has contentType public.data,
        // which must NOT shadow the explicit com.adobe.pdf type identifier.
        let pdfBytes = Data("%PDF-1.4\n%%EOF\n".utf8)
        let extensionlessPDF = workDir.appendingPathComponent("tmp123")
        try pdfBytes.write(to: extensionlessPDF)
        let pdfProvider = NSItemProvider()
        pdfProvider.suggestedName = "Report.v2"
        pdfProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(extensionlessPDF, false, nil)
            return nil
        }

        // 2. Temp file with unknown ".v2" extension returned for public.comma-separated-text
        // has a dynamic UTType (dyn.*), which must NOT shadow the CSV type identifier.
        let csvBytes = Data("col1,col2\n1,2\n".utf8)
        let dynamicExtCSV = workDir.appendingPathComponent("export.v2")
        try csvBytes.write(to: dynamicExtCSV)
        let csvProvider = NSItemProvider()
        csvProvider.suggestedName = "export.v2"
        csvProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.commaSeparatedText.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(dynamicExtCSV, false, nil)
            return nil
        }

        let staging = await ComposerPasteFileImporter.stageFiles(
            [
                ComposerPastedFileItem(
                    provider: pdfProvider,
                    classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
                    suggestedName: "Report.v2"
                ),
                ComposerPastedFileItem(
                    provider: csvProvider,
                    classification: .supportedFile(typeIdentifier: UTType.commaSeparatedText.identifier, kind: .document),
                    suggestedName: "export.v2"
                ),
            ],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        let stagingDir = try #require(staging.stagingDirectory)
        defer { ComposerPasteFileImporter.removeStagingDirectory(stagingDir) }
        #expect(staging.firstFailure == nil)
        try #require(staging.stagedURLs.count == 2)

        let preparedPDF = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[0])
        #expect(preparedPDF.mediaType == "application/pdf")
        #expect(preparedPDF.fileName == "Report.v2.pdf")
        #expect(preparedPDF.data == pdfBytes)

        let preparedCSV = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[1])
        #expect(preparedCSV.mediaType == "text/csv")
        #expect(preparedCSV.fileName == "export.v2.csv")
        #expect(preparedCSV.data == csvBytes)
    }

    @Test func fallsBackToTextRepresentationWhenFileURLPointsToUnreadableFile() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let missingURL = workDir.appendingPathComponent("missing-notes.txt")
        let fallbackBody = Data("Fallback plain text body".utf8)
        let provider = NSItemProvider()
        provider.suggestedName = "notes.txt"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(missingURL.absoluteString.utf8), nil)
            return nil
        }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            completion(fallbackBody, nil)
            return nil
        }

        let staging = await ComposerPasteFileImporter.stageFiles(
            [
                ComposerPastedFileItem(
                    provider: provider,
                    classification: .fileURL(fallbackTextTypeIdentifier: UTType.utf8PlainText.identifier),
                    suggestedName: "notes.txt"
                ),
            ],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        let stagingDir = try #require(staging.stagingDirectory)
        defer { ComposerPasteFileImporter.removeStagingDirectory(stagingDir) }
        #expect(staging.firstFailure == nil)
        try #require(staging.stagedURLs.count == 1)

        let prepared = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[0])
        #expect(prepared.mediaType == "text/plain")
        #expect(prepared.fileName == "notes.txt")
        #expect(prepared.data == fallbackBody)
    }

    @Test func unreadableFileURLWithFilenameSurrogateDoesNotStageSurrogateText() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let missingURL = workDir.appendingPathComponent("missing-notes.txt")
        let provider = NSItemProvider()
        provider.suggestedName = "notes.txt"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(missingURL.absoluteString.utf8), nil)
            return nil
        }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            completion(Data("notes.txt".utf8), nil)
            return nil
        }
        let descriptor = ComposerPasteItemDescriptor(provider: provider)
        let classification = ComposerPasteFilePolicy.classify(descriptor)
        #expect(classification == .fileURL(fallbackTextTypeIdentifier: nil))

        let staging = await ComposerPasteFileImporter.stageFiles(
            [ComposerPastedFileItem(provider: provider, classification: classification, suggestedName: "notes.txt")],
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        #expect(staging.stagingDirectory == nil)
        #expect(staging.stagedURLs.isEmpty)
        #expect((staging.firstFailure as? MediaFileUploadFailure) == .sourceUnavailable)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @Test func cancelledTransferResumesImmediatelyWhenProviderNeverCallsBack() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfURL = workDir.appendingPathComponent("first.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfURL)
        let firstProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        firstProvider.suggestedName = "first.pdf"

        let started = TestLatch()
        let silentProvider = NSItemProvider()
        silentProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { _ in
            // Intentionally never invoke completion after cancellation.
            started.signal()
            return Progress(totalUnitCount: 100)
        }

        let importTask = Task {
            await ComposerPasteFileImporter.stageFiles(
                [
                    ComposerPastedFileItem(
                        provider: firstProvider,
                        classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
                        suggestedName: "first.pdf"
                    ),
                    ComposerPastedFileItem(
                        provider: silentProvider,
                        classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
                        suggestedName: "silent.pdf"
                    ),
                ],
                maxFiles: 10,
                stagingRoot: stagingRoot
            )
        }
        try await started.wait()
        importTask.cancel()

        let result = await importTask.value
        #expect(result.stagingDirectory == nil)
        #expect(result.stagedURLs.isEmpty)
        #expect(result.firstFailure == nil)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @Test func unsupportedFileURLDoesNotConsumeLastSlotAndWebURLWithFileSuffixStaysInlineText() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Web URL with document-looking suggestedName stays inline text.
        let webDescriptor = ComposerPasteItemDescriptor(
            registeredTypeIdentifiers: [UTType.url.identifier, UTType.utf8PlainText.identifier],
            openInPlaceTypeIdentifiers: [],
            suggestedName: "page.html"
        )
        #expect(ComposerPasteFilePolicy.classify(webDescriptor) == .inlineText)

        // Stale leftover staging directory is swept on entry.
        let containerRoot = stagingRoot.appendingPathComponent(
            ComposerPasteFileImporter.stagingContainerName,
            isDirectory: true
        )
        let staleDir = containerRoot.appendingPathComponent("wn-paste-stale", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -ComposerPasteFileImporter.staleStagingAge - 60)],
            ofItemAtPath: staleDir.path
        )

        // URL-only installer.dmg followed by report.pdf with maxFiles == 1 stages the PDF.
        let dmgURL = workDir.appendingPathComponent("installer.dmg")
        try Data("dmg".utf8).write(to: dmgURL)
        let dmgProvider = NSItemProvider()
        dmgProvider.suggestedName = "installer.dmg"
        dmgProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(dmgURL.absoluteString.utf8), nil)
            return nil
        }
        let pdfURL = workDir.appendingPathComponent("report.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfURL)
        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "report.pdf"

        let staging = await ComposerPasteFileImporter.stageFiles(
            [
                ComposerPastedFileItem(
                    provider: dmgProvider,
                    classification: .fileURL(fallbackTextTypeIdentifier: nil),
                    suggestedName: "installer.dmg"
                ),
                ComposerPastedFileItem(
                    provider: pdfProvider,
                    classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
                    suggestedName: "report.pdf"
                ),
            ],
            maxFiles: 1,
            stagingRoot: stagingRoot
        )
        let stagingDir = try #require(staging.stagingDirectory)
        defer { ComposerPasteFileImporter.removeStagingDirectory(stagingDir) }
        #expect(!FileManager.default.fileExists(atPath: staleDir.path))
        #expect(!staging.hadOverflow)
        if case .unsupportedAttachment = staging.firstFailure as? MediaDraftProcessor.Failure {
            // Expected unsupported .fileURL failure.
        } else {
            Issue.record("Expected unsupportedAttachment failure, got \(String(describing: staging.firstFailure))")
        }
        try #require(staging.stagedURLs.count == 1)
        let prepared = try await MediaDraftProcessor.preparedAttachment(fromFileURL: staging.stagedURLs[0])
        #expect(prepared.fileName == "report.pdf")
    }

    @Test func cancelledTransferDropsLateCompletionOnBackgroundThreadWithoutStaging() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pdfURL = workDir.appendingPathComponent("late.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfURL)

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
                // Simulate a provider that ignores cancellation and still delivers a file URL on a background queue.
                DispatchQueue.global().async {
                    completion(pdfURL, false, nil)
                }
            }
            started.signal()
            return progress
        }

        let importTask = Task {
            await ComposerPasteFileImporter.stageFiles(
                [
                    ComposerPastedFileItem(
                        provider: provider,
                        classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
                        suggestedName: "late.pdf"
                    ),
                ],
                maxFiles: 10,
                stagingRoot: stagingRoot
            )
        }
        try await started.wait()
        importTask.cancel()
        try await cancelled.wait()

        let result = await importTask.value
        #expect(result.stagingDirectory == nil)
        #expect(result.stagedURLs.isEmpty)
        #expect(try remainingItems(in: stagingRoot).isEmpty)
    }

    @MainActor
    @Test func imagePasteTextViewRoutesRichTextImagesNotesFileAndInsertsSeparateCaptionAtCursor() async throws {
        let workDir = try makeTemporaryDirectory()
        let stagingRoot = workDir.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }

        let textView = ImagePasteTextView()
        var pastedImages: [UIImage] = []
        var pastedFileBatches: [[ComposerPastedFileItem]] = []
        var fallbackCount = 0

        textView.onPasteImage = { pastedImages.append($0) }
        textView.onPasteFiles = { pastedFileBatches.append($0) }

        // 1. Ordinary plain text falls through to system paste.
        pasteboard.items = [[UTType.utf8PlainText.identifier: "Hello world"]]
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 1)
        #expect(pastedImages.isEmpty)
        #expect(pastedFileBatches.isEmpty)

        // 2. Rich text carrying PDF + RTF + UTF-8 with no file signal stays on default paste.
        pasteboard.items = [[
            UTType.utf8PlainText.identifier: "Copied from Pages",
            UTType.rtf.identifier: Data("{\\rtf1 Copied from Pages}".utf8),
            UTType.pdf.identifier: Data("%PDF-1.4\n%%EOF\n".utf8),
        ]]
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 2)
        #expect(pastedFileBatches.isEmpty)

        // 3. Mixed image + caption preserves #861 behavior.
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
        #expect(fallbackCount == 2)
        #expect(pastedImages.count == 1)
        #expect(pastedFileBatches.isEmpty)
        #expect(textView.text == "Blue square")

        // 4. Pasted notes.txt file does NOT insert its body into textView.text.
        let notesURL = workDir.appendingPathComponent("notes.txt")
        let notesBody = Data("Secret body inside notes.txt\n".utf8)
        try notesBody.write(to: notesURL)
        let notesProvider = try #require(NSItemProvider(contentsOf: notesURL))
        notesProvider.suggestedName = "notes.txt"
        pasteboard.itemProviders = [notesProvider]

        textView.text = ""
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 2)
        #expect(textView.text.isEmpty)
        #expect(pastedFileBatches.last?.count == 1)

        // 5. Separate intentional caption item + file-backed PDF inserts the
        // caption synchronously at the cursor and dispatches only the PDF item.
        let pdfURL = workDir.appendingPathComponent("quarterly.pdf")
        let pdfBytes = Data("%PDF-1.4\n%%EOF\n".utf8)
        try pdfBytes.write(to: pdfURL)
        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        pdfProvider.suggestedName = "quarterly.pdf"
        let captionProvider = NSItemProvider(object: "Please review Q4" as NSString)
        pasteboard.itemProviders = [pdfProvider, captionProvider]

        textView.text = "Hello  world"
        textView.selectedRange = NSRange(location: 6, length: 0)
        textView.performPaste(from: pasteboard) { fallbackCount += 1 }
        #expect(fallbackCount == 2)
        #expect(textView.text == "Hello Please review Q4 world")
        let pdfBatch = try #require(pastedFileBatches.last)
        #expect(pdfBatch.count == 1)

        let staged = await ComposerPasteFileImporter.stageFiles(
            pdfBatch,
            maxFiles: 10,
            stagingRoot: stagingRoot
        )
        let stagingDir = try #require(staged.stagingDirectory)
        defer { ComposerPasteFileImporter.removeStagingDirectory(stagingDir) }
        let preparedPdf = try await MediaDraftProcessor.preparedAttachment(fromFileURL: try #require(staged.stagedURLs.first))
        #expect(preparedPdf.mediaType == "application/pdf")
        #expect(preparedPdf.fileName == "quarterly.pdf")
        #expect(preparedPdf.data == pdfBytes)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComposerFilePasteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func remainingItems(in directory: URL) throws -> [URL] {
        let container = directory.appendingPathComponent(
            ComposerPasteFileImporter.stagingContainerName,
            isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: container.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
    }
}
