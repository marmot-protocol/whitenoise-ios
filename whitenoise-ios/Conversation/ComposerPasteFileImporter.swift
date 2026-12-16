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

/// A single file item extracted from `UIPasteboard.itemProviders` during an
/// explicit user paste action.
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

/// `NSItemProvider` is not annotated `Sendable` in Foundation, but
/// `loadFileRepresentation` is thread-safe and each item is consumed once.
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
        case fileURL(fallbackTextTypeIdentifier: String?)
        case unsupportedFile
        case inlineText
    }

    enum PasteboardRoute: Equatable, Sendable {
        case fileAttachments(fileIndices: [Int], captionIndices: [Int])
        case defaultPaste
    }

    private static let richTextClipboardIdentifiers: Set<String> = [
        "com.apple.uikit.attributedstring",
        UTType.flatRTFD.identifier,
        UTType.rtfd.identifier,
    ]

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
    /// inside `canPerformAction(_:withSender:)` so iOS does not trigger paste
    /// permission prompts ahead of an explicit user paste.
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
               !types.contains(identifier) {
                types.append(identifier)
            }
        }
        return types
    }()

    /// Classifies one clipboard item provider into at most one attachment
    /// representation so multi-UTI providers are never imported twice.
    ///
    /// Items carrying inline text with no file signal (`public.file-url`,
    /// open-in-place registration, or explicit file `suggestedName`) stay
    /// `.inlineText` so rich-text or spreadsheet-range copies never lose text.
    static func classify(_ descriptor: ComposerPasteItemDescriptor) -> ItemClassification {
        let identifiers = descriptor.registeredTypeIdentifiers
        guard !identifiers.isEmpty else { return .inlineText }

        let hasFileURL = identifiers.contains(UTType.fileURL.identifier)
        let hasWebURL = identifiers.contains(UTType.url.identifier)
        let isRichTextClipboard = identifiers.contains(where: { richTextClipboardIdentifiers.contains($0) })
        let allowsSuggestedNameFileSignal = !isRichTextClipboard && !hasWebURL
        let hasFileSignal = hasFileURL
            || !descriptor.openInPlaceTypeIdentifiers.isEmpty
            || hasExplicitFileName(descriptor.suggestedName, allowed: allowsSuggestedNameFileSignal)
        let hasInlineText = identifiers.contains(where: { inlineTextIdentifiers.contains($0) })

        if hasInlineText, !hasFileSignal {
            return .inlineText
        }

        if let supported = firstSupportedNonTextRepresentation(
            in: identifiers,
            suggestedName: descriptor.suggestedName
        ) {
            return supported
        }

        if hasFileURL {
            // Only fall back to a text representation explicitly advertised as an
            // open-in-place file representation so an unreadable `file://` URL never
            // silently stages a Finder/Files filename surrogate (e.g. "notes.txt").
            return .fileURL(
                fallbackTextTypeIdentifier: firstSupportedInlineTextDocumentIdentifier(
                    in: descriptor.openInPlaceTypeIdentifiers,
                    suggestedName: descriptor.suggestedName
                )
            )
        }

        if hasFileSignal,
           let textDocIdentifier = firstSupportedInlineTextDocumentIdentifier(
               in: identifiers,
               suggestedName: descriptor.suggestedName
           ) {
            return .supportedFile(typeIdentifier: textDocIdentifier, kind: .document)
        }

        if hasUnsupportedFileRepresentation(in: identifiers) {
            return .unsupportedFile
        }

        return .inlineText
    }

    static func routeWithClassifications(
        descriptors: [ComposerPasteItemDescriptor]
    ) -> (route: PasteboardRoute, classifications: [ItemClassification]) {
        guard !descriptors.isEmpty else { return (.defaultPaste, []) }
        let classifications = descriptors.map(classify)
        var fileIndices: [Int] = []
        var captionIndices: [Int] = []
        var hasNonImageFile = false

        for (index, classification) in classifications.enumerated() {
            switch classification {
            case .supportedFile(_, let kind):
                fileIndices.append(index)
                if kind != .image {
                    hasNonImageFile = true
                }
            case .fileURL, .unsupportedFile:
                fileIndices.append(index)
                hasNonImageFile = true
            case .inlineText:
                captionIndices.append(index)
            }
        }

        guard !fileIndices.isEmpty, hasNonImageFile else { return (.defaultPaste, classifications) }
        return (.fileAttachments(fileIndices: fileIndices, captionIndices: captionIndices), classifications)
    }

    /// Decides whether an explicit paste should route through file attachment
    /// staging or stay on the existing text / `#861` image-and-RTFD path.
    static func route(descriptors: [ComposerPasteItemDescriptor]) -> PasteboardRoute {
        routeWithClassifications(descriptors: descriptors).route
    }

    /// Returns a safe filename for our private staging directory, preserving
    /// the user's filename while ensuring the final extension conforms to the
    /// resolved media type (so `Report.v2` for a PDF stages as `Report.v2.pdf`).
    static func sanitizedStagingFileName(
        suggestedName: String?,
        sourceFileName: String?,
        mediaType: String
    ) -> String {
        let preferred = normalizedBaseName(suggestedName) ?? normalizedBaseName(sourceFileName)
        let fallbackExt = MediaAttachmentPolicy.fileExtension(for: mediaType, fileName: nil)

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
        if let existingExt = MediaAttachmentPolicy.safeFileExtension(from: capped),
           extensionMatchesMediaType(existingExt, mediaType: mediaType) {
            return capped
        }
        let sourceExt = MediaAttachmentPolicy.safeFileExtension(from: normalizedBaseName(sourceFileName))
        let chosenExt: String
        if let sourceExt, extensionMatchesMediaType(sourceExt, mediaType: mediaType) {
            chosenExt = sourceExt
        } else {
            chosenExt = fallbackExt
        }
        return "\(capped).\(chosenExt)"
    }

    private static func extensionMatchesMediaType(_ ext: String, mediaType: String) -> Bool {
        guard let extType = UTType(filenameExtension: ext) else { return false }
        let normalized = MediaAttachmentPolicy.canonicalMediaType(mediaType)
        guard let expectedType = UTType(mimeType: normalized) else { return false }
        return extType.conforms(to: expectedType) || expectedType.conforms(to: extType)
    }

    private static func hasExplicitFileName(
        _ suggestedName: String?,
        allowed: Bool
    ) -> Bool {
        guard allowed,
              let name = normalizedBaseName(suggestedName)
        else { return false }
        return MediaAttachmentPolicy.safeFileExtension(from: name) != nil
    }

    private static func normalizedBaseName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
        guard !last.isEmpty, last != ".", last != "..", last != "/" else { return nil }
        return last
    }

    private static func firstSupportedNonTextRepresentation(
        in identifiers: [String],
        suggestedName: String?
    ) -> ItemClassification? {
        var imageCandidate: String?
        for identifier in identifiers {
            if inlineTextIdentifiers.contains(identifier)
                || identifier == UTType.fileURL.identifier
                || identifier == UTType.item.identifier
                || identifier == UTType.data.identifier
                || identifier == UTType.content.identifier
                || identifier == UTType.svg.identifier {
                continue
            }
            guard let type = UTType(identifier) else { continue }
            if type.conforms(to: .svg) { continue }

            let kind = MediaDraftProcessor.kind(for: identifier, fileName: suggestedName)
            switch kind {
            case .video, .audio:
                if isSupportedRepresentation(type: type, kind: kind, suggestedName: suggestedName) {
                    return .supportedFile(typeIdentifier: identifier, kind: kind)
                }
            case .document:
                if isSupportedRepresentation(type: type, kind: .document, suggestedName: suggestedName) {
                    return .supportedFile(typeIdentifier: identifier, kind: .document)
                }
            case .image:
                if imageCandidate == nil, isSupportedImageRepresentation(type: type) {
                    imageCandidate = identifier
                }
            case .unsupported:
                continue
            }
        }
        if let imageCandidate {
            return .supportedFile(typeIdentifier: imageCandidate, kind: .image)
        }
        return nil
    }

    private static func firstSupportedInlineTextDocumentIdentifier(
        in identifiers: [String],
        suggestedName: String?
    ) -> String? {
        for identifier in identifiers {
            guard let type = UTType(identifier) else { continue }
            if type.conforms(to: .rtf) || type.conforms(to: .html) || type.conforms(to: .plainText) {
                if let ext = MediaAttachmentPolicy.safeFileExtension(from: suggestedName),
                   !MediaAttachmentPolicy.supportedDocumentExtensions.contains(ext) {
                    continue
                }
                return identifier
            }
        }
        return nil
    }

    private static func isSupportedRepresentation(
        type: UTType,
        kind: MediaAttachmentKind,
        suggestedName: String?
    ) -> Bool {
        let candidateFileName = suggestedName ?? type.preferredFilenameExtension.map { "file.\($0)" }
        if let mediaType = MediaAttachmentPolicy.mediaType(
            typeIdentifier: type.identifier,
            fileName: candidateFileName,
            fallbackKind: kind == .document ? nil : kind
        ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: candidateFileName) {
            return true
        }
        return false
    }

    private static func isSupportedImageRepresentation(type: UTType) -> Bool {
        guard !type.conforms(to: .svg) else { return false }
        if let mime = type.preferredMIMEType {
            return MediaAttachmentPolicy.isDecodableImageMediaType(mime)
        }
        return type.conforms(to: .jpeg)
            || type.conforms(to: .png)
            || type.conforms(to: .gif)
            || type.conforms(to: .webP)
            || type.conforms(to: .heic)
            || type.conforms(to: .heif)
    }

    private static func hasUnsupportedFileRepresentation(in identifiers: [String]) -> Bool {
        for identifier in identifiers {
            if inlineTextIdentifiers.contains(identifier)
                || identifier == UTType.item.identifier
                || identifier == UTType.data.identifier
                || identifier == UTType.content.identifier {
                continue
            }
            guard let type = UTType(identifier) else { continue }
            if type.conforms(to: .svg)
                || type.conforms(to: .archive)
                || type.conforms(to: .diskImage)
                || type.conforms(to: .executable)
                || type.conforms(to: .package)
                || type.conforms(to: .audiovisualContent)
                || type.conforms(to: .audio)
                || type.conforms(to: .movie)
                || type.conforms(to: .spreadsheet)
                || type.conforms(to: .presentation)
                || type.conforms(to: .database)
                || type.conforms(to: .font)
                || type.conforms(to: .sourceCode)
                || type.conforms(to: .script)
                || type.conforms(to: .fileURL) {
                return true
            }
        }
        return false
    }
}

/// Stages clipboard files into a private `.complete`-protected temporary
/// directory off the MainActor so `ConversationView.addFileAttachments(_:)`
/// validates and attaches them through the same path as the Files picker.
nonisolated enum ComposerPasteFileImporter {
    static let maxFileURLRepresentationBytes = 8 * 1024
    static let stagingContainerName = "WhiteNoisePastedMedia"
    static let staleStagingAge: TimeInterval = 3600

    struct StagingResult: Sendable {
        let stagingDirectory: URL?
        let stagedURLs: [URL]
        let hadOverflow: Bool
        let firstFailure: (any Error & Sendable)?
    }

    /// Single-resume gate guarding an `NSItemProvider` completion against task
    /// cancellation. Retains the continuation so `cancel()` resumes immediately
    /// with `CancellationError()` even if a provider never calls back.
    private final class TransferGate<Value: Sendable>: Sendable {
        private struct State {
            var progress: Progress?
            var continuation: CheckedContinuation<Value, Error>?
            var finished = false
            var cancelled = false
        }

        private let state = Mutex(State())

        var isInactive: Bool {
            state.withLock { $0.cancelled || $0.finished }
        }

        func install(continuation: CheckedContinuation<Value, Error>) -> Bool {
            let resumeImmediately = state.withLock { current -> CheckedContinuation<Value, Error>? in
                if current.cancelled || current.finished {
                    current.finished = true
                    return continuation
                }
                current.continuation = continuation
                return nil
            }
            if let resumeImmediately {
                resumeImmediately.resume(throwing: CancellationError())
                return false
            }
            return true
        }

        func setProgress(_ value: Progress) {
            let shouldCancel = state.withLock { current -> Bool in
                if current.finished || current.cancelled {
                    return true
                }
                current.progress = value
                return false
            }
            if shouldCancel {
                value.cancel()
            }
        }

        func cancel() {
            let (progress, continuation) = state.withLock { current -> (Progress?, CheckedContinuation<Value, Error>?) in
                current.cancelled = true
                let progress = current.progress
                guard !current.finished else { return (progress, nil) }
                current.finished = true
                let continuation = current.continuation
                current.continuation = nil
                return (progress, continuation)
            }
            progress?.cancel()
            continuation?.resume(throwing: CancellationError())
        }

        func finish(_ result: Result<Value, Error>) {
            let continuation = state.withLock { current -> CheckedContinuation<Value, Error>? in
                guard !current.finished else { return nil }
                current.finished = true
                let continuation = current.continuation
                current.continuation = nil
                return continuation
            }
            continuation?.resume(with: result)
        }
    }

    /// Stages up to `maxFiles` supported clipboard file items into a private
    /// temp directory. Unsupported or failed items are reported via `firstFailure`
    /// without consuming `maxFiles` slots.
    @concurrent
    static func stageFiles(
        _ items: [ComposerPastedFileItem],
        maxFiles: Int,
        stagingRoot: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) async -> StagingResult {
        let containerRoot = stagingRoot.appendingPathComponent(stagingContainerName, isDirectory: true)
        MediaUploadSourceFiles.removeStale(in: containerRoot, olderThan: staleStagingAge, now: now)

        var firstFailure: (any Error & Sendable)?
        var eligible: [ComposerPastedFileItem] = []
        for item in items {
            if case .unsupportedFile = item.classification {
                if firstFailure == nil {
                    firstFailure = MediaDraftProcessor.Failure.unsupportedAttachment
                }
            } else {
                eligible.append(item)
            }
        }

        let cappedMax = max(0, maxFiles)
        guard !eligible.isEmpty else {
            return StagingResult(
                stagingDirectory: nil,
                stagedURLs: [],
                hadOverflow: false,
                firstFailure: firstFailure
            )
        }
        guard cappedMax > 0 else {
            return StagingResult(
                stagingDirectory: nil,
                stagedURLs: [],
                hadOverflow: true,
                firstFailure: firstFailure
            )
        }

        let stagingDirectory: URL
        do {
            stagingDirectory = try createPrivateStagingDirectory(in: containerRoot)
        } catch {
            return StagingResult(
                stagingDirectory: nil,
                stagedURLs: [],
                hadOverflow: eligible.count > cappedMax,
                firstFailure: firstFailure ?? MediaFileUploadFailure.sourceUnavailable
            )
        }

        var stagedURLs: [URL] = []
        var hadOverflow = false
        for item in eligible {
            if Task.isCancelled {
                removeStagingDirectory(stagingDirectory)
                return StagingResult(
                    stagingDirectory: nil,
                    stagedURLs: [],
                    hadOverflow: false,
                    firstFailure: nil
                )
            }
            if stagedURLs.count >= cappedMax {
                hadOverflow = true
                break
            }
            do {
                let staged = try await stageItem(item, stagingDirectory: stagingDirectory)
                stagedURLs.append(staged)
            } catch is CancellationError {
                removeStagingDirectory(stagingDirectory)
                return StagingResult(
                    stagingDirectory: nil,
                    stagedURLs: [],
                    hadOverflow: false,
                    firstFailure: nil
                )
            } catch let failure as MediaDraftProcessor.Failure {
                if firstFailure == nil { firstFailure = failure }
            } catch let failure as MediaFileUploadFailure {
                if firstFailure == nil { firstFailure = failure }
            } catch {
                if firstFailure == nil { firstFailure = MediaFileUploadFailure.sourceUnavailable }
            }
        }

        if stagedURLs.isEmpty || Task.isCancelled {
            removeStagingDirectory(stagingDirectory)
            return StagingResult(
                stagingDirectory: nil,
                stagedURLs: [],
                hadOverflow: hadOverflow,
                firstFailure: firstFailure
            )
        }

        return StagingResult(
            stagingDirectory: stagingDirectory,
            stagedURLs: stagedURLs,
            hadOverflow: hadOverflow,
            firstFailure: firstFailure
        )
    }

    /// Stages a single provider into `stagingDirectory` using `loadFileRepresentation`
    /// exclusively (never `loadDataRepresentation`).
    static func stageItem(
        _ item: ComposerPastedFileItem,
        stagingDirectory: URL
    ) async throws -> URL {
        try Task.checkCancellation()
        switch item.classification {
        case .supportedFile(let typeIdentifier, let kind):
            return try await loadFile(
                provider: item.provider,
                typeIdentifier: typeIdentifier
            ) { tempURL in
                try copyProtectedFile(
                    from: tempURL,
                    typeIdentifier: typeIdentifier,
                    expectedKind: kind,
                    suggestedName: item.suggestedName,
                    stagingDirectory: stagingDirectory
                )
            }
        case .fileURL(let fallbackTextTypeIdentifier):
            do {
                let resolvedURL = try await resolveFileURL(from: item.provider)
                return try copyResolvedFileURL(
                    resolvedURL,
                    suggestedName: item.suggestedName,
                    stagingDirectory: stagingDirectory
                )
            } catch let error where (error as? MediaFileUploadFailure) == .sourceUnavailable || error is CocoaError {
                guard let fallbackTextTypeIdentifier else {
                    throw (error as? MediaFileUploadFailure) ?? MediaFileUploadFailure.sourceUnavailable
                }
                return try await loadFile(
                    provider: item.provider,
                    typeIdentifier: fallbackTextTypeIdentifier
                ) { tempURL in
                    try copyProtectedFile(
                        from: tempURL,
                        typeIdentifier: fallbackTextTypeIdentifier,
                        expectedKind: .document,
                        suggestedName: item.suggestedName,
                        stagingDirectory: stagingDirectory
                    )
                }
            }
        case .unsupportedFile, .inlineText:
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
    }

    static func createPrivateStagingDirectory(in root: URL) throws -> URL {
        let dir = root.appendingPathComponent("wn-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        return dir
    }

    static func removeStagingDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Single cancellable `NSItemProvider.loadFileRepresentation` wrapper.
    /// `handle` runs synchronously inside UIKit's callback before the temporary
    /// source URL is deleted on callback return.
    private static func loadFile<T: Sendable>(
        provider: NSItemProvider,
        typeIdentifier: String,
        handle: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        let gate = TransferGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation: continuation) else { return }
                if Task.isCancelled {
                    gate.cancel()
                    return
                }
                let progress = provider.loadFileRepresentation(
                    forTypeIdentifier: typeIdentifier
                ) { tempURL, error in
                    guard !gate.isInactive else { return }
                    if error != nil {
                        gate.finish(.failure(MediaFileUploadFailure.sourceUnavailable))
                        return
                    }
                    guard let tempURL else {
                        gate.finish(.failure(MediaFileUploadFailure.sourceUnavailable))
                        return
                    }
                    do {
                        let value = try handle(tempURL)
                        gate.finish(.success(value))
                    } catch {
                        gate.finish(.failure(error))
                    }
                }
                gate.setProgress(progress)
                if Task.isCancelled {
                    gate.cancel()
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private static func resolveFileURL(from provider: NSItemProvider) async throws -> URL {
        try await loadFile(
            provider: provider,
            typeIdentifier: UTType.fileURL.identifier
        ) { tempURL in
            let values = try tempURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize <= maxFileURLRepresentationBytes
            else {
                throw MediaFileUploadFailure.sourceUnavailable
            }
            let data = try Data(contentsOf: tempURL, options: .mappedIfSafe)
            guard data.count <= maxFileURLRepresentationBytes,
                  let text = String(data: data, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: text),
                  url.isFileURL
            else {
                throw MediaFileUploadFailure.sourceUnavailable
            }
            return url
        }
    }

    private static func copyResolvedFileURL(
        _ url: URL,
        suggestedName: String?,
        stagingDirectory: URL
    ) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .contentTypeKey, .nameKey])
        guard values.isDirectory != true, values.isRegularFile == true else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
        let fileName = suggestedName ?? values.name ?? url.lastPathComponent
        let typeIdentifier = values.contentType?.identifier
        let kind = MediaDraftProcessor.kind(for: typeIdentifier, fileName: fileName)
        return try copyProtectedFile(
            from: url,
            typeIdentifier: typeIdentifier,
            expectedKind: kind,
            suggestedName: fileName,
            stagingDirectory: stagingDirectory
        )
    }

    private static func copyProtectedFile(
        from sourceURL: URL,
        typeIdentifier: String?,
        expectedKind: MediaAttachmentKind,
        suggestedName: String?,
        stagingDirectory: URL
    ) throws -> URL {
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isDirectoryKey, .contentTypeKey])
        guard values.isDirectory != true, values.isRegularFile == true else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
        let candidateFileName = suggestedName ?? sourceURL.lastPathComponent
        let sourceTypeIdentifier = values.contentType?.identifier
        let resolvedTypeIdentifier: String?
        if let sourceTypeIdentifier,
           let sourceType = UTType(sourceTypeIdentifier),
           sourceType != .data,
           sourceType != .item,
           sourceType != .content,
           !sourceType.isDynamic
        {
            resolvedTypeIdentifier = sourceTypeIdentifier
        } else {
            resolvedTypeIdentifier = typeIdentifier ?? sourceTypeIdentifier
        }
        let kind = MediaDraftProcessor.kind(
            for: resolvedTypeIdentifier,
            fileName: candidateFileName
        )
        let effectiveKind = (expectedKind == .document && kind != .document && kind != .unsupported)
            ? kind
            : expectedKind
        guard effectiveKind != .unsupported,
              let mediaType = MediaAttachmentPolicy.mediaType(
                  typeIdentifier: resolvedTypeIdentifier,
                  fileName: candidateFileName,
                  fallbackKind: effectiveKind == .document ? nil : effectiveKind
              ), MediaAttachmentPolicy.isSupported(mediaType: mediaType, fileName: candidateFileName) else {
            throw MediaDraftProcessor.Failure.unsupportedAttachment
        }
        guard let fileSize = values.fileSize, fileSize > 0 else {
            throw MediaFileUploadFailure.sourceUnavailable
        }
        let limit = MediaDraftProcessor.maxSourceBytes(for: effectiveKind)
        guard fileSize <= limit else {
            throw MediaDraftProcessor.Failure.attachmentTooLarge(fileSize)
        }

        let safeName = ComposerPasteFilePolicy.sanitizedStagingFileName(
            suggestedName: suggestedName,
            sourceFileName: sourceURL.lastPathComponent,
            mediaType: mediaType
        )
        let itemDir = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stagedURL = itemDir.appendingPathComponent(safeName)
        do {
            try FileManager.default.createDirectory(
                at: itemDir,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
            try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
            guard MediaUploadSourceFiles.isRegularFile(at: stagedURL) else {
                throw MediaFileUploadFailure.sourceUnavailable
            }
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: stagedURL.path
            )
            return stagedURL
        } catch {
            try? FileManager.default.removeItem(at: itemDir)
            throw MediaFileUploadFailure.sourceUnavailable
        }
    }
}
