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

/// A single attachment item extracted from `UIPasteboard.itemProviders` during
/// an explicit user paste action.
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

/// A separate inline-text item copied alongside file attachments (never an
/// attachment item's own textual representation).
nonisolated struct ComposerPastedCaptionItem: Sendable {
    let typeIdentifier: String
    private let providerBox: UncheckedItemProviderBox

    var provider: NSItemProvider {
        providerBox.provider
    }

    init(provider: NSItemProvider, typeIdentifier: String) {
        self.providerBox = UncheckedItemProviderBox(provider: provider)
        self.typeIdentifier = typeIdentifier
    }
}

/// Payload handed from `ImagePasteTextView` to `ConversationView` for an
/// explicit file paste.
nonisolated struct ComposerPastedFileBatch: Sendable {
    let files: [ComposerPastedFileItem]
    let captions: [ComposerPastedCaptionItem]
}

/// `NSItemProvider` is not annotated `Sendable` in Foundation, but its
/// file-representation loading API (`loadFileRepresentation`) is thread-safe
/// and each item is consumed by a single staging operation.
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
        /// Prefers resolving `public.file-url` to the target file on disk so
        /// inline filename/URL surrogates are not imported as file contents.
        /// When `UIPasteboard` synthesizes `public.file-url` without exposing
        /// a readable file URL (e.g. `PBItem` round-trip of `NSItemProvider(contentsOf:)`),
        /// `fallbackTextTypeIdentifier` allows loading the file-backed text
        /// representation via `loadFileRepresentation`.
        case fileURL(fallbackTextTypeIdentifier: String?)
        case unsupportedFile
        case inlineText
    }

    enum PasteboardRoute: Equatable, Sendable {
        /// One or more file items, plus any *separate* inline-text items copied
        /// alongside them (never reading a file item's own text representation).
        case fileAttachments(fileIndices: [Int], captionIndices: [Int])
        case defaultPaste
    }

    private static let richTextClipboardIdentifiers: Set<String> = [
        "com.apple.uikit.attributedstring",
        UTType.flatRTFD.identifier,
        UTType.rtfd.identifier,
    ]

    /// Types that ordinary text/link/rich-text copies expose on iOS without
    /// representing a file attachment.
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

    private static let captionTextPriority: [String] = [
        UTType.utf8PlainText.identifier,
        UTType.plainText.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        UTType.text.identifier,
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
    ///
    /// When `public.file-url` is present alongside an inline-text type (such as
    /// a filename or URL surrogate for `notes.txt`), `.fileURLFallback` is
    /// preferred over the inline-text representation so the importer resolves
    /// the actual file on disk instead of the surrogate string.
    static func classify(_ descriptor: ComposerPasteItemDescriptor) -> ItemClassification {
        let identifiers = descriptor.registeredTypeIdentifiers
        guard !identifiers.isEmpty else { return .inlineText }

        if let supported = firstSupportedNonTextRepresentation(
            in: identifiers,
            suggestedName: descriptor.suggestedName
        ) {
            return supported
        }

        if identifiers.contains(UTType.fileURL.identifier) {
            let fallbackTextType: String?
            if case .supportedFile(let textType, .document) = firstSupportedInlineTextDocument(
                in: identifiers,
                suggestedName: descriptor.suggestedName
            ) {
                fallbackTextType = textType
            } else {
                fallbackTextType = nil
            }
            return .fileURL(fallbackTextTypeIdentifier: fallbackTextType)
        }

        if isStandaloneInlineTextFile(descriptor),
           let textDoc = firstSupportedInlineTextDocument(
               in: identifiers,
               suggestedName: descriptor.suggestedName
           )
        {
            return textDoc
        }

        if containsExplicitUnsupportedFileType(in: identifiers) {
            return .unsupportedFile
        }

        return .inlineText
    }

    /// Routes an explicit paste using provider metadata alone (without reading
    /// any clipboard payload synchronously on the MainActor).
    static func route(descriptors: [ComposerPasteItemDescriptor]) -> PasteboardRoute {
        let classifications = descriptors.map(classify)
        let hasNonImageFileItem = classifications.contains { classification in
            switch classification {
            case .supportedFile(_, let kind):
                kind != .image
            case .fileURL, .unsupportedFile:
                true
            case .inlineText:
                false
            }
        }
        guard hasNonImageFileItem else { return .defaultPaste }

        var fileIndices: [Int] = []
        var captionIndices: [Int] = []
        for (index, classification) in classifications.enumerated() {
            switch classification {
            case .inlineText:
                if preferredCaptionTypeIdentifier(in: descriptors[index].registeredTypeIdentifiers) != nil {
                    captionIndices.append(index)
                }
            case .supportedFile, .fileURL, .unsupportedFile:
                fileIndices.append(index)
            }
        }
        return .fileAttachments(fileIndices: fileIndices, captionIndices: captionIndices)
    }

    static func preferredCaptionTypeIdentifier(in identifiers: [String]) -> String? {
        for candidate in captionTextPriority where identifiers.contains(candidate) {
            return candidate
        }
        return nil
    }

    /// Returns true only when `ext` maps to `mediaType` under
    /// `MediaAttachmentPolicy`, rejecting misleading suffixes like `.v2`.
    static func extensionMatchesMediaType(_ ext: String, mediaType: String) -> Bool {
        let canonical = MediaAttachmentPolicy.canonicalMediaType(mediaType)
        let lowerExt = ext.lowercased()
        if let inferred = MediaAttachmentPolicy.mediaType(forFileExtension: lowerExt) {
            let canonicalInferred = MediaAttachmentPolicy.canonicalMediaType(inferred)
            if canonicalInferred == canonical {
                return true
            }
            if MediaAttachmentPolicy.fileExtension(for: canonicalInferred, fileName: nil)
                == MediaAttachmentPolicy.fileExtension(for: canonical, fileName: nil)
            {
                return true
            }
        }
        return MediaAttachmentPolicy.fileExtension(for: canonical, fileName: nil) == lowerExt
    }

    /// Returns a safe filename for our private staging directory, preserving the
    /// user's meaningful filename while validating that its extension matches
    /// the resolved media type so `MediaDraftProcessor.preparedAttachment(fromFileURL:)`
    /// always receives a correctly typed source.
    static func sanitizedStagingFileName(
        suggestedName: String?,
        sourceFileName: String?,
        mediaType: String
    ) -> String {
        let canonicalMediaType = MediaAttachmentPolicy.canonicalMediaType(mediaType)
        let canonicalExt = MediaAttachmentPolicy.fileExtension(for: canonicalMediaType, fileName: nil)
        let sourceExt = MediaAttachmentPolicy.safeFileExtension(from: normalizedBaseName(sourceFileName))
        let validatedExt: String
        if let sourceExt, extensionMatchesMediaType(sourceExt, mediaType: canonicalMediaType) {
            validatedExt = sourceExt
        } else {
            validatedExt = canonicalExt
        }

        let preferred = normalizedBaseName(suggestedName) ?? normalizedBaseName(sourceFileName)
        guard let preferred else {
            return "attachment.\(validatedExt)"
        }
        let cleaned = preferred
            .replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
        guard !cleaned.isEmpty else {
            return "attachment.\(validatedExt)"
        }

        if let existingExt = MediaAttachmentPolicy.safeFileExtension(from: cleaned),
           extensionMatchesMediaType(existingExt, mediaType: canonicalMediaType)
        {
            if cleaned.count <= 120 {
                return cleaned
            }
            let suffix = ".\(existingExt)"
            let stem = (cleaned as NSString).deletingPathExtension
            let prefixLength = max(1, 120 - suffix.count)
            return "\(String(stem.prefix(prefixLength)))\(suffix)"
        }

        let suffix = ".\(validatedExt)"
        let prefixLength = max(1, 120 - suffix.count)
        return "\(String(cleaned.prefix(prefixLength)))\(suffix)"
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

    private static func isStandaloneInlineTextFile(_ descriptor: ComposerPasteItemDescriptor) -> Bool {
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
///
/// Uses `loadFileRepresentation` exclusively (never `loadDataRepresentation`)
/// so oversized payloads are rejected by file size before allocating resident
/// memory.
nonisolated enum ComposerPasteFileImporter {
    static let directoryName = "WhiteNoisePastedMedia"
    static let staleAge: TimeInterval = 60 * 60
    static let maxFileURLRepresentationBytes = 8 * 1024
    static let maxCaptionBytes = 64 * 1024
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
                staged = try await stageFileRepresentation(
                    provider: item.provider,
                    typeIdentifier: typeIdentifier,
                    expectedKind: expectedKind,
                    suggestedName: item.suggestedName,
                    alongsideByteCounts: existingByteCounts,
                    stagingDirectory: stagingDirectory,
                    now: now
                )
            case .fileURL(let fallbackTextTypeIdentifier):
                staged = try await stageFileURLRepresentation(
                    provider: item.provider,
                    fallbackTextTypeIdentifier: fallbackTextTypeIdentifier,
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

    /// Loads a separate intentional caption item off the MainActor via a
    /// size-bounded file representation (never reading unbounded bytes into RAM).
    static func loadCaption(_ item: ComposerPastedCaptionItem) async throws -> String? {
        let task = Task.detached(priority: .userInitiated) { () async throws -> String? in
            try Task.checkCancellation()
            let raw = try await readBoundedUTF8FileRepresentation(
                provider: item.provider,
                typeIdentifier: item.typeIdentifier,
                maxBytes: maxCaptionBytes,
                failureOnInvalid: MediaFileUploadFailure.sourceUnavailable
            )
            guard let candidate = ComposerImagePasteText.text(string: raw, url: nil) else {
                return nil
            }
            if let parsedURL = URL(string: candidate), parsedURL.isFileURL {
                return nil
            }
            return candidate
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

    private enum BoundedFileReadError: Error {
        case providerUnavailable
        case invalidOrOversized
    }

    private static func stageFileURLRepresentation(
        provider: NSItemProvider,
        fallbackTextTypeIdentifier: String?,
        suggestedName: String?,
        alongsideByteCounts: [Int],
        stagingDirectory: URL,
        now: Date
    ) async throws -> StagedFile {
        let resolvedURL: URL?
        do {
            let data = try await readBoundedFileRepresentationData(
                provider: provider,
                typeIdentifier: UTType.fileURL.identifier,
                maxBytes: maxFileURLRepresentationBytes
            )
            if let parsed = parseFileURL(from: data) {
                resolvedURL = parsed
            } else if provider.canLoadObject(ofClass: URL.self),
                      let objectURL = try? await loadFileURLObject(from: provider)
            {
                resolvedURL = objectURL
            } else {
                resolvedURL = nil
            }
        } catch BoundedFileReadError.invalidOrOversized {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        } catch BoundedFileReadError.providerUnavailable {
            if provider.canLoadObject(ofClass: URL.self),
               let objectURL = try? await loadFileURLObject(from: provider)
            {
                resolvedURL = objectURL
            } else {
                resolvedURL = nil
            }
        }

        if let fileURL = resolvedURL {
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

        guard let fallbackTextTypeIdentifier else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
        try Task.checkCancellation()
        return try await stageFileRepresentation(
            provider: provider,
            typeIdentifier: fallbackTextTypeIdentifier,
            expectedKind: .document,
            suggestedName: suggestedName,
            alongsideByteCounts: alongsideByteCounts,
            stagingDirectory: stagingDirectory,
            now: now
        )
    }

    /// Loads a `URL` object reference from a `UIPasteboard` `PBItem` when
    /// UIKit exposes `public.file-url` as an `NSURL` object rather than a file
    /// representation. Loads only the URL reference, never the target file bytes.
    private static func loadFileURLObject(from provider: NSItemProvider) async throws -> URL {
        let gate = TransferGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let progress = provider.loadObject(ofClass: URL.self) { url, error in
                    guard !gate.isCancelled else {
                        gate.resumeIfNeeded(continuation, with: .failure(CancellationError()))
                        return
                    }
                    guard error == nil, let url, url.isFileURL else {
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

    private static func parseFileURL(from data: Data) -> URL? {
        if let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: raw),
           url.isFileURL
        {
            return url
        }
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            if let list = plist as? [String], let first = list.first,
               let url = URL(string: first), url.isFileURL
            {
                return url
            }
            if let str = plist as? String, let url = URL(string: str), url.isFileURL {
                return url
            }
        }
        return nil
    }

    /// Reads a small representation (`public.file-url` or separate caption item)
    /// via `loadFileRepresentation`, verifying regular-file status and byte
    /// count BEFORE reading into memory.
    private static func readBoundedFileRepresentationData(
        provider: NSItemProvider,
        typeIdentifier: String,
        maxBytes: Int
    ) async throws -> Data {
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
                        gate.resumeIfNeeded(continuation, with: .failure(BoundedFileReadError.providerUnavailable))
                        return
                    }
                    let result = Result<Data, Error> {
                        let resolvedURL = sourceURL.resolvingSymlinksInPath()
                        let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard values?.isRegularFile == true,
                              let size = values?.fileSize,
                              size <= maxBytes
                        else {
                            throw BoundedFileReadError.invalidOrOversized
                        }
                        let data = try Data(contentsOf: resolvedURL)
                        guard data.count <= maxBytes else {
                            throw BoundedFileReadError.invalidOrOversized
                        }
                        return data
                    }
                    if gate.isCancelled {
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

    private static func readBoundedUTF8FileRepresentation(
        provider: NSItemProvider,
        typeIdentifier: String,
        maxBytes: Int,
        failureOnInvalid: Error
    ) async throws -> String {
        let data: Data
        do {
            data = try await readBoundedFileRepresentationData(
                provider: provider,
                typeIdentifier: typeIdentifier,
                maxBytes: maxBytes
            )
        } catch BoundedFileReadError.providerUnavailable, BoundedFileReadError.invalidOrOversized {
            throw failureOnInvalid
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw failureOnInvalid
        }
        return string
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
        let resolvedSourceURL = sourceURL.resolvingSymlinksInPath()
        let values = try? resolvedSourceURL.resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey, .nameKey]
        )
        guard values?.isRegularFile == true else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }

        let sourceFileName = values?.name ?? resolvedSourceURL.lastPathComponent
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
            try manager.copyItem(at: resolvedSourceURL, to: stagedURL)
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
            guard MediaFileUploadLimit.fits(byteCount, alongside: alongsideByteCounts) else {
                throw MediaFileUploadFailure.exceedsTransferLimit(attachmentCount: alongsideByteCounts.count + 1)
            }
        }
    }
}
