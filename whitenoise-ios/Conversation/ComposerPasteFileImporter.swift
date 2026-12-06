import Foundation
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Pure metadata extracted from an `NSItemProvider` without loading file bytes.
nonisolated struct ComposerPasteItemDescriptor: Equatable, Sendable {
    let registeredTypeIdentifiers: [String]
    let openInPlaceTypeIdentifiers: [String]
    let suggestedName: String?

    init(
        registeredTypeIdentifiers: [String],
        openInPlaceTypeIdentifiers: [String] = [],
        suggestedName: String? = nil
    ) {
        self.registeredTypeIdentifiers = registeredTypeIdentifiers
        self.openInPlaceTypeIdentifiers = openInPlaceTypeIdentifiers
        self.suggestedName = suggestedName
    }

    init(provider: NSItemProvider) {
        self.registeredTypeIdentifiers = provider.registeredTypeIdentifiers
        self.openInPlaceTypeIdentifiers = provider.registeredTypeIdentifiers(fileOptions: .openInPlace)
        self.suggestedName = provider.suggestedName
    }
}

/// A single item extracted from `UIPasteboard.itemProviders` during an explicit
/// user paste action.
nonisolated struct ComposerPastedFileItem: Sendable {
    let classification: ComposerPasteFilePolicy.ItemClassification
    let suggestedName: String?
    private let providerBox: UncheckedItemProviderBox

    var provider: NSItemProvider {
        providerBox.provider
    }

    init(
        provider: NSItemProvider,
        classification: ComposerPasteFilePolicy.ItemClassification,
        suggestedName: String?
    ) {
        self.providerBox = UncheckedItemProviderBox(provider: provider)
        self.classification = classification
        self.suggestedName = suggestedName
    }
}

/// `NSItemProvider` is not annotated `Sendable` in Foundation, but its
/// representation loading APIs (`loadFileRepresentation` /
/// `loadDataRepresentation`) are thread-safe and each item is consumed by a
/// single staging operation.
// swiftlint:disable:next no_unchecked_sendable
private nonisolated final class UncheckedItemProviderBox: @unchecked Sendable {
    let provider: NSItemProvider

    init(provider: NSItemProvider) {
        self.provider = provider
    }
}

/// Pure policy for classifying clipboard representations during `canPerformAction`
/// and explicit `paste(_:)`.
nonisolated enum ComposerPasteFilePolicy {
    enum ItemClassification: Equatable, Sendable {
        case supportedFile(typeIdentifier: String, kind: MediaAttachmentKind)
        case fileURLFallback
        case unsupportedFile
        case inlineText
    }

    enum PasteboardRoute: Equatable, Sendable {
        case fileAttachments(indices: [Int], accompanyingText: String?)
        case defaultPaste
    }

    private static let richTextClipboardIdentifiers: Set<String> = [
        "com.apple.uikit.attributedstring",
        UTType.flatRTFD.identifier,
        UTType.rtfd.identifier,
    ]

    /// Types that ordinary text/link/rich-text copies expose on iOS without
    /// representing a file attachment. These are treated as files only when
    /// accompanied by a file signal (`public.file-url`, open-in-place
    /// registration, or a non-empty file `suggestedName` without rich-text
    /// clipboard wrappers).
    private static let inlineTextIdentifiers: Set<String> = [
        UTType.plainText.identifier,
        UTType.utf8PlainText.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        UTType.text.identifier,
        UTType.rtf.identifier,
        UTType.html.identifier,
        UTType.webArchive.identifier,
        UTType.url.identifier,
        "com.apple.uikit.attributedstring",
        UTType.flatRTFD.identifier,
        UTType.rtfd.identifier,
    ]

    private static let inlineTextDocumentExtensions: Set<String> = [
        "txt",
        "rtf",
        "html",
        "htm",
    ]

    /// Metadata-only type list checked via `UIPasteboard.contains(pasteboardTypes:)`
    /// inside `canPerformAction(_:withSender:)`. Checking type identifiers avoids
    /// reading clipboard data or triggering iOS paste prompts ahead of an explicit
    /// user paste.
    static let pasteboardCheckTypes: [String] = {
        var types: [String] = [
            UTType.pdf.identifier,
            UTType.mpeg4Movie.identifier,
            UTType.quickTimeMovie.identifier,
            UTType.mpeg4Audio.identifier,
            UTType.mp3.identifier,
            UTType.wav.identifier,
            UTType.zip.identifier,
            UTType.commaSeparatedText.identifier,
            UTType.json.identifier,
            UTType.vCard.identifier,
            UTType.yaml.identifier,
            UTType.xml.identifier,
            UTType.fileURL.identifier,
        ]
        for ext in MediaAttachmentPolicy.supportedDocumentExtensions.sorted()
        where !inlineTextDocumentExtensions.contains(ext) {
            if let identifier = UTType(filenameExtension: ext)?.identifier,
               !types.contains(identifier)
            {
                types.append(identifier)
            }
        }
        return types
    }()

    /// Classifies one clipboard item provider into at most one attachment
    /// representation so multi-UTI providers are never imported twice.
    static func classify(_ descriptor: ComposerPasteItemDescriptor) -> ItemClassification {
        let identifiers = descriptor.registeredTypeIdentifiers
        guard !identifiers.isEmpty else { return .inlineText }

        if let supported = firstSupportedNonTextRepresentation(
            in: identifiers,
            suggestedName: descriptor.suggestedName
        ) {
            return supported
        }

        let hasFileURL = identifiers.contains(UTType.fileURL.identifier)
        if isInlineTextFile(descriptor, hasFileURL: hasFileURL),
           let textDoc = firstSupportedInlineTextDocument(
               in: identifiers,
               suggestedName: descriptor.suggestedName
           )
        {
            return textDoc
        }

        if hasFileURL {
            return .fileURLFallback
        }

        if containsExplicitUnsupportedFileType(in: identifiers) {
            return .unsupportedFile
        }

        return .inlineText
    }

    /// Decides whether an explicit paste should route through the file
    /// attachment importer or fall back to the existing image / RTFD / system
    /// text paste pipeline.
    static func route(
        descriptors: [ComposerPasteItemDescriptor],
        pasteboardString: String?,
        pasteboardURL: URL?
    ) -> PasteboardRoute {
        let classifications = descriptors.map(classify)
        let hasNonImageFileItem = classifications.contains { classification in
            switch classification {
            case .supportedFile(_, let kind):
                kind != .image
            case .fileURLFallback, .unsupportedFile:
                true
            case .inlineText:
                false
            }
        }
        guard hasNonImageFileItem else { return .defaultPaste }

        var attachmentIndices: [Int] = []
        var hasSeparateTextItem = false
        var pastedNames: [String] = []
        for (index, classification) in classifications.enumerated() {
            switch classification {
            case .inlineText:
                hasSeparateTextItem = true
            case .supportedFile, .fileURLFallback, .unsupportedFile:
                attachmentIndices.append(index)
                if let name = descriptors[index].suggestedName?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty
                {
                    pastedNames.append(name)
                }
            }
        }

        let text = accompanyingText(
            string: pasteboardString,
            url: pasteboardURL,
            pastedSuggestedNames: pastedNames,
            hasSeparateTextItem: hasSeparateTextItem
        )
        return .fileAttachments(indices: attachmentIndices, accompanyingText: text)
    }

    /// Extracts genuine accompanying caption text copied alongside pasted files,
    /// while dropping raw `file://` URLs and synthetic filename strings that iOS
    /// Files / Universal Clipboard place into `UIPasteboard.string`.
    static func accompanyingText(
        string: String?,
        url: URL?,
        pastedSuggestedNames: [String],
        hasSeparateTextItem: Bool
    ) -> String? {
        guard let candidate = ComposerImagePasteText.text(string: string, url: url) else {
            return nil
        }
        if let parsedURL = URL(string: candidate), parsedURL.isFileURL {
            return nil
        }
        if !hasSeparateTextItem, matchesPastedFileNames(candidate, names: pastedSuggestedNames) {
            return nil
        }
        return candidate
    }

    /// Returns a safe filename for our private staging directory, preserving the
    /// user's filename and ensuring a valid extension for `MediaDraftProcessor`.
    static func sanitizedStagingFileName(
        suggestedName: String?,
        sourceFileName: String?,
        mediaType: String
    ) -> String {
        let preferred = normalizedBaseName(suggestedName) ?? normalizedBaseName(sourceFileName)
        let sourceExt = MediaAttachmentPolicy.safeFileExtension(from: normalizedBaseName(sourceFileName))
        let fallbackExt = MediaAttachmentPolicy.fileExtension(
            for: mediaType,
            fileName: preferred ?? sourceFileName
        )

        guard let preferred else {
            return "attachment.\(fallbackExt)"
        }
        let cleaned = preferred
            .replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
        guard !cleaned.isEmpty else {
            return "attachment.\(fallbackExt)"
        }
        let capped = String(cleaned.prefix(120))
        if MediaAttachmentPolicy.safeFileExtension(from: capped) != nil {
            return capped
        }
        if let sourceExt, MediaAttachmentPolicy.mediaType(forFileExtension: sourceExt) != nil {
            return "\(capped).\(sourceExt)"
        }
        return "\(capped).\(fallbackExt)"
    }

    private static func normalizedBaseName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let component = trimmed.split(separator: "/").last.map(String.init)
        guard let component, !component.isEmpty, component != ".", component != ".." else {
            return nil
        }
        return component
    }

    private static func matchesPastedFileNames(_ candidate: String, names: [String]) -> Bool {
        guard !names.isEmpty else { return false }
        let lines = candidate
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        let normalizedNames = Set(names.flatMap { name -> [String] in
            let lower = name.lowercased()
            let stem = (lower as NSString).deletingPathExtension
            return stem.isEmpty ? [lower] : [lower, stem]
        })
        return lines.allSatisfy { line in
            let lower = line.lowercased()
            let stem = (lower as NSString).deletingPathExtension
            return normalizedNames.contains(lower) || (!stem.isEmpty && normalizedNames.contains(stem))
        }
    }

    private static func isInlineTextFile(
        _ descriptor: ComposerPasteItemDescriptor,
        hasFileURL: Bool
    ) -> Bool {
        if hasFileURL { return true }
        let hasRichWrapper = descriptor.registeredTypeIdentifiers.contains {
            richTextClipboardIdentifiers.contains($0)
        }
        guard !hasRichWrapper else { return false }
        if !descriptor.openInPlaceTypeIdentifiers.isEmpty { return true }
        if let name = descriptor.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty
        {
            return true
        }
        return false
    }

    private static func firstSupportedNonTextRepresentation(
        in identifiers: [String],
        suggestedName: String?
    ) -> ItemClassification? {
        var fallbackAbstractImage: String?
        for identifier in identifiers {
            if identifier == UTType.fileURL.identifier || inlineTextIdentifiers.contains(identifier) {
                continue
            }
            guard let type = UTType(identifier) else { continue }
            if type == .svg || identifier == UTType.svg.identifier {
                continue
            }
            if type.conforms(to: .image) {
                if identifier == UTType.image.identifier {
                    fallbackAbstractImage = fallbackAbstractImage ?? identifier
                    continue
                }
                if let mime = type.preferredMIMEType {
                    guard MediaAttachmentPolicy.isDecodableImageMediaType(mime) else { continue }
                }
                return .supportedFile(typeIdentifier: identifier, kind: .image)
            }
            if type.conforms(to: .movie) {
                if let mediaType = MediaAttachmentPolicy.mediaType(
                    typeIdentifier: identifier,
                    fileName: suggestedName,
                    fallbackKind: nil
                ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: suggestedName) {
                    return .supportedFile(typeIdentifier: identifier, kind: .video)
                }
                continue
            }
            if type.conforms(to: .audio) {
                if let mediaType = MediaAttachmentPolicy.mediaType(
                    typeIdentifier: identifier,
                    fileName: suggestedName,
                    fallbackKind: nil
                ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: suggestedName) {
                    return .supportedFile(typeIdentifier: identifier, kind: .audio)
                }
                continue
            }
            if let mediaType = MediaAttachmentPolicy.mediaType(
                typeIdentifier: identifier,
                fileName: suggestedName,
                fallbackKind: nil
            ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: suggestedName) {
                let kind = MediaAttachmentKind.classify(mediaType: mediaType, fileName: suggestedName)
                if kind != .unsupported {
                    return .supportedFile(typeIdentifier: identifier, kind: kind)
                }
            }
        }
        if let fallbackAbstractImage {
            return .supportedFile(typeIdentifier: fallbackAbstractImage, kind: .image)
        }
        return nil
    }

    private static func firstSupportedInlineTextDocument(
        in identifiers: [String],
        suggestedName: String?
    ) -> ItemClassification? {
        for identifier in identifiers {
            guard inlineTextIdentifiers.contains(identifier),
                  identifier != UTType.url.identifier,
                  !richTextClipboardIdentifiers.contains(identifier),
                  identifier != UTType.webArchive.identifier
            else { continue }
            if let mediaType = MediaAttachmentPolicy.mediaType(
                typeIdentifier: identifier,
                fileName: suggestedName,
                fallbackKind: nil
            ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: suggestedName) {
                return .supportedFile(typeIdentifier: identifier, kind: .document)
            }
        }
        return nil
    }

    private static func containsExplicitUnsupportedFileType(in identifiers: [String]) -> Bool {
        for identifier in identifiers {
            if inlineTextIdentifiers.contains(identifier) || identifier == UTType.fileURL.identifier {
                continue
            }
            guard let type = UTType(identifier) else { continue }
            if type == .svg
                || type.conforms(to: .movie)
                || type.conforms(to: .audio)
                || type.conforms(to: .archive)
                || type.conforms(to: .executable)
                || type.conforms(to: .diskImage)
                || type.conforms(to: .package)
                || type.conforms(to: .font)
                || type.conforms(to: .threeDContent)
                || type.conforms(to: .database)
                || type.conforms(to: .spreadsheet)
                || type.conforms(to: .presentation)
            {
                return true
            }
        }
        return false
    }
}

/// Guards async paste imports against account switches, conversation changes,
/// runtime rebuilds, or view dismissal.
nonisolated struct ComposerPasteSessionContext: Equatable, Sendable {
    let accountRef: String?
    let groupIdHex: String
    let runtimeGeneration: Int
    let viewModelID: ObjectIdentifier?

    func isValid(
        current: ComposerPasteSessionContext,
        isOnScreen: Bool,
        isEditing: Bool,
        hasSavedDraft: Bool,
        admitsNewAttachments: Bool,
        canAddMediaAttachments: Bool
    ) -> Bool {
        self == current
            && isOnScreen
            && !isEditing
            && hasSavedDraft
            && admitsNewAttachments
            && canAddMediaAttachments
    }
}

/// Stages clipboard `NSItemProvider` file representations off the MainActor into
/// a private complete-protection directory, validates type and size bounds
/// before copying, hands off to `MediaDraftProcessor.preparedAttachment(fromFileURL:)`,
/// and guarantees removal of temporary files on success, failure, or cancellation.
nonisolated enum ComposerPasteFileImporter {
    static let directoryName = "WhiteNoisePastedMedia"
    static let staleAge: TimeInterval = 60 * 60
    private static let maxFileURLDataBytes = 8 * 1024
    private static let protectedAttributes: [FileAttributeKey: Any] = [
        .protectionKey: FileProtectionType.complete,
    ]

    static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    private struct StagedFile: Sendable {
        let containerDirectory: URL
        let fileURL: URL
    }

    /// Accessed exclusively while holding `Mutex<TransferState>`.
    private struct TransferState: ~Copyable {
        var progress: Progress?
        var cancelled = false
        var resumed = false
    }

    private final class TransferGate: Sendable {
        private let state = Mutex(TransferState())

        var isCancelled: Bool {
            state.withLock { $0.cancelled }
        }

        func install(_ progress: Progress) {
            let shouldCancelNow = state.withLock { current -> Bool in
                current.progress = progress
                return current.cancelled
            }
            if shouldCancelNow {
                progress.cancel()
            }
        }

        func cancel() {
            let progress = state.withLock { current -> Progress? in
                current.cancelled = true
                return current.progress
            }
            progress?.cancel()
        }

        func resumeIfNeeded<T>(
            _ continuation: CheckedContinuation<T, Error>,
            with result: Result<T, Error>
        ) {
            let shouldResume = state.withLock { current -> Bool in
                guard !current.resumed else { return false }
                current.resumed = true
                return true
            }
            guard shouldResume else { return }
            continuation.resume(with: result)
        }
    }

    static func prepare(
        _ item: ComposerPastedFileItem,
        alongsideByteCounts existingByteCounts: [Int],
        stagingDirectory: URL = defaultDirectory,
        now: Date = Date()
    ) async throws -> MediaDraftAttachment {
        let task = Task.detached(priority: .userInitiated) { () async throws -> MediaDraftAttachment in
            try Task.checkCancellation()
            let staged: StagedFile
            switch item.classification {
            case .unsupportedFile, .inlineText:
                throw MediaDraftProcessor.Failure.unsupportedAttachment
            case .supportedFile(let typeIdentifier, let expectedKind):
                staged = try await stageSupportedRepresentation(
                    provider: item.provider,
                    typeIdentifier: typeIdentifier,
                    expectedKind: expectedKind,
                    suggestedName: item.suggestedName,
                    alongsideByteCounts: existingByteCounts,
                    stagingDirectory: stagingDirectory,
                    now: now
                )
            case .fileURLFallback:
                staged = try await stageFileURLRepresentation(
                    provider: item.provider,
                    suggestedName: item.suggestedName,
                    alongsideByteCounts: existingByteCounts,
                    stagingDirectory: stagingDirectory,
                    now: now
                )
            }
            defer { try? FileManager.default.removeItem(at: staged.containerDirectory) }
            try Task.checkCancellation()
            return try await MediaDraftProcessor.preparedAttachment(fromFileURL: staged.fileURL)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Maps any underlying staging/IO failure to a sanitized, user-facing error
    /// that never exposes private file paths.
    static func sanitizedError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if error is MediaDraftProcessor.Failure { return error }
        if error is MediaFileUploadFailure { return error }
        return MediaFileUploadFailure.sourceUnavailable
    }

    /// Prefers `loadFileRepresentation` so file-backed clipboard items (Files,
    /// Universal Clipboard) stream from disk without loading resident bytes.
    /// Falls back to `loadDataRepresentation` only when the pasteboard item
    /// exposes an in-memory data representation that UIKit cannot materialize as
    /// a file (e.g., `UIPasteboard.setData(_:forPasteboardType:)`).
    private static func stageSupportedRepresentation(
        provider: NSItemProvider,
        typeIdentifier: String,
        expectedKind: MediaAttachmentKind,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) async throws -> StagedFile {
        do {
            return try await stageFileRepresentation(
                provider: provider,
                typeIdentifier: typeIdentifier,
                expectedKind: expectedKind,
                suggestedName: suggestedName,
                alongsideByteCounts: alongsideByteCounts,
                stagingDirectory: stagingDirectory,
                now: now
            )
        } catch let failure as MediaFileUploadFailure where failure == .sourceUnavailable {
            try Task.checkCancellation()
            return try await stageDataRepresentationFallback(
                provider: provider,
                typeIdentifier: typeIdentifier,
                expectedKind: expectedKind,
                suggestedName: suggestedName,
                alongsideByteCounts: alongsideByteCounts,
                stagingDirectory: stagingDirectory,
                now: now
            )
        }
    }

    private static func stageDataRepresentationFallback(
        provider: NSItemProvider,
        typeIdentifier: String,
        expectedKind: MediaAttachmentKind,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) async throws -> StagedFile {
        let gate = TransferGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let progress = provider.loadDataRepresentation(
                    forTypeIdentifier: typeIdentifier
                ) { data, error in
                    guard !gate.isCancelled else {
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    guard error == nil, let data else {
                        gate.resumeIfNeeded(
                            continuation,
                            with: .failure(MediaFileUploadFailure.sourceUnavailable)
                        )
                        return
                    }
                    let result = Result<StagedFile, Error> {
                        try writeBoundedProtectedData(
                            data,
                            typeIdentifier: typeIdentifier,
                            fallbackKind: expectedKind,
                            suggestedName: suggestedName,
                            alongsideByteCounts: alongsideByteCounts,
                            stagingDirectory: stagingDirectory,
                            now: now
                        )
                    }
                    if gate.isCancelled {
                        if case .success(let staged) = result {
                            try? FileManager.default.removeItem(at: staged.containerDirectory)
                        }
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    gate.resumeIfNeeded(continuation, with: result)
                }
                gate.install(progress)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private static func writeBoundedProtectedData(
        _ data: Data,
        typeIdentifier: String,
        fallbackKind: MediaAttachmentKind,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) throws -> StagedFile {
        let resolvedKind = resolveSupportedKind(
            typeIdentifier: typeIdentifier,
            fileName: suggestedName,
            sourceFileName: nil,
            fallbackKind: fallbackKind
        )
        guard resolvedKind != .unsupported,
              let mediaType = MediaAttachmentPolicy.mediaType(
                  typeIdentifier: typeIdentifier,
                  fileName: suggestedName,
                  fallbackKind: resolvedKind
              ),
              MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: suggestedName)
        else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
        try validateSizeBounds(
            byteCount: data.count,
            kind: resolvedKind,
            alongsideByteCounts: alongsideByteCounts
        )

        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: true,
                attributes: protectedAttributes
            )
            try? manager.setAttributes(protectedAttributes, ofItemAtPath: stagingDirectory.path)
        } catch {
            throw MediaFileUploadFailure.sourceUnavailable
        }
        MediaUploadSourceFiles.removeStale(in: stagingDirectory, olderThan: staleAge, now: now)

        let containerDirectory = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let safeName = ComposerPasteFilePolicy.sanitizedStagingFileName(
            suggestedName: suggestedName,
            sourceFileName: nil,
            mediaType: mediaType
        )
        let stagedURL = containerDirectory.appendingPathComponent(safeName, isDirectory: false)
        do {
            try manager.createDirectory(
                at: containerDirectory,
                withIntermediateDirectories: true,
                attributes: protectedAttributes
            )
            try data.write(to: stagedURL, options: [.withoutOverwriting, .completeFileProtection])
            try manager.setAttributes(protectedAttributes, ofItemAtPath: stagedURL.path)
            return StagedFile(containerDirectory: containerDirectory, fileURL: stagedURL)
        } catch {
            try? manager.removeItem(at: containerDirectory)
            throw sanitizedError(error)
        }
    }

    private static func stageFileRepresentation(
        provider: NSItemProvider,
        typeIdentifier: String,
        expectedKind: MediaAttachmentKind,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) async throws -> StagedFile {
        let gate = TransferGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let progress = provider.loadFileRepresentation(
                    forTypeIdentifier: typeIdentifier
                ) { sourceURL, error in
                    guard !gate.isCancelled else {
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    guard error == nil, let sourceURL else {
                        gate.resumeIfNeeded(
                            continuation,
                            with: .failure(MediaFileUploadFailure.sourceUnavailable)
                        )
                        return
                    }
                    let result = Result<StagedFile, Error> {
                        try copyBoundedProtectedFile(
                            from: sourceURL,
                            preferredTypeIdentifier: typeIdentifier,
                            fallbackKind: expectedKind,
                            suggestedName: suggestedName,
                            alongsideByteCounts: alongsideByteCounts,
                            stagingDirectory: stagingDirectory,
                            now: now
                        )
                    }
                    if gate.isCancelled {
                        if case .success(let staged) = result {
                            try? FileManager.default.removeItem(at: staged.containerDirectory)
                        }
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    gate.resumeIfNeeded(continuation, with: result)
                }
                gate.install(progress)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private static func stageFileURLRepresentation(
        provider: NSItemProvider,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) async throws -> StagedFile {
        let fileURL = try await loadFileURL(from: provider)
        let isSecurityScoped = fileURL.startAccessingSecurityScopedResource()
        defer {
            if isSecurityScoped {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }
        try Task.checkCancellation()
        return try copyBoundedProtectedFile(
            from: fileURL,
            preferredTypeIdentifier: nil,
            fallbackKind: nil,
            suggestedName: suggestedName,
            alongsideByteCounts: alongsideByteCounts,
            stagingDirectory: stagingDirectory,
            now: now
        )
    }

    private static func loadFileURL(from provider: NSItemProvider) async throws -> URL {
        let gate = TransferGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let progress = provider.loadDataRepresentation(
                    forTypeIdentifier: UTType.fileURL.identifier
                ) { data, error in
                    guard !gate.isCancelled else {
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    guard error == nil,
                          let data,
                          data.count <= maxFileURLDataBytes,
                          let raw = String(data: data, encoding: .utf8)?
                              .trimmingCharacters(in: .whitespacesAndNewlines),
                          let url = URL(string: raw),
                          url.isFileURL
                    else {
                        gate.resumeIfNeeded(
                            continuation,
                            with: .failure(MediaDraftProcessor.Failure.unsupportedAttachment)
                        )
                        return
                    }
                    gate.resumeIfNeeded(continuation, with: .success(url))
                }
                gate.install(progress)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private static func copyBoundedProtectedFile(
        from sourceURL: URL,
        preferredTypeIdentifier: String?,
        fallbackKind: MediaAttachmentKind?,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) throws -> StagedFile {
        let values = try? sourceURL.resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey, .nameKey]
        )
        guard values?.isRegularFile == true else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }

        let sourceFileName = values?.name ?? sourceURL.lastPathComponent
        let effectiveTypeIdentifier = preferredTypeIdentifier ?? values?.contentType?.identifier
        let probeName = suggestedName ?? sourceFileName
        let resolvedKind = resolveSupportedKind(
            typeIdentifier: effectiveTypeIdentifier,
            fileName: probeName,
            sourceFileName: sourceFileName,
            fallbackKind: fallbackKind
        )
        guard resolvedKind != .unsupported else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }

        guard let mediaType = MediaAttachmentPolicy.mediaType(
            typeIdentifier: effectiveTypeIdentifier,
            fileName: probeName,
            fallbackKind: resolvedKind
        ) ?? MediaAttachmentPolicy.mediaType(
            typeIdentifier: values?.contentType?.identifier,
            fileName: sourceFileName,
            fallbackKind: resolvedKind
        ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: probeName)
            || MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: sourceFileName)
        else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }

        if let declaredSize = values?.fileSize {
            try validateSizeBounds(
                byteCount: declaredSize,
                kind: resolvedKind,
                alongsideByteCounts: alongsideByteCounts
            )
        }

        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: true,
                attributes: protectedAttributes
            )
            try? manager.setAttributes(protectedAttributes, ofItemAtPath: stagingDirectory.path)
        } catch {
            throw MediaFileUploadFailure.sourceUnavailable
        }
        MediaUploadSourceFiles.removeStale(in: stagingDirectory, olderThan: staleAge, now: now)

        let containerDirectory = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let safeName = ComposerPasteFilePolicy.sanitizedStagingFileName(
            suggestedName: suggestedName,
            sourceFileName: sourceFileName,
            mediaType: mediaType
        )
        let stagedURL = containerDirectory.appendingPathComponent(safeName, isDirectory: false)

        do {
            try manager.createDirectory(
                at: containerDirectory,
                withIntermediateDirectories: true,
                attributes: protectedAttributes
            )
            try manager.copyItem(at: sourceURL, to: stagedURL)
            guard MediaUploadSourceFiles.isRegularFile(at: stagedURL) else {
                throw MediaDraftProcessor.Failure.unsupportedAttachment
            }
            try manager.setAttributes(protectedAttributes, ofItemAtPath: stagedURL.path)
            let copiedSize = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            guard let copiedSize else {
                throw MediaFileUploadFailure.sourceUnavailable
            }
            try validateSizeBounds(
                byteCount: copiedSize,
                kind: resolvedKind,
                alongsideByteCounts: alongsideByteCounts
            )
            return StagedFile(containerDirectory: containerDirectory, fileURL: stagedURL)
        } catch {
            try? manager.removeItem(at: containerDirectory)
            throw sanitizedError(error)
        }
    }

    private static func resolveSupportedKind(
        typeIdentifier: String?,
        fileName: String?,
        sourceFileName: String?,
        fallbackKind: MediaAttachmentKind?
    ) -> MediaAttachmentKind {
        let primary = MediaDraftProcessor.kind(for: typeIdentifier, fileName: fileName)
        if primary != .unsupported { return primary }
        let secondary = MediaDraftProcessor.kind(for: typeIdentifier, fileName: sourceFileName)
        if secondary != .unsupported { return secondary }
        return fallbackKind ?? .unsupported
    }

    private static func validateSizeBounds(
        byteCount: Int,
        kind: MediaAttachmentKind,
        alongsideByteCounts: [Int]
    ) throws {
        guard byteCount <= MediaDraftProcessor.maxSourceBytes(for: kind) else {
            throw MediaDraftProcessor.Failure.attachmentTooLarge(byteCount)
        }
        if MediaDraftProcessor.sendsSourceBytes(kind) {
            let keptCounts = alongsideByteCounts
            guard MediaFileUploadLimit.fits(byteCount, alongside: keptCounts) else {
                throw MediaFileUploadFailure.exceedsTransferLimit(attachmentCount: keptCounts.count + 1)
            }
        }
    }
}
