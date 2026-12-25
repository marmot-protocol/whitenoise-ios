import Contacts
import MarmotKit
import UIKit
import UniformTypeIdentifiers

/// The attachments of the message being written: photos, files and contacts
/// from the composer's menu, paste, drop, and files shared into the app.
@MainActor
struct ComposerAttachments {
    /// The chat the message is for.
    struct Chat {
        /// The account and group the composer was opened for.
        let accountRef: String?
        let groupIdHex: String
        /// Whether its messages can carry media.
        let takesMedia: () -> Bool
        /// False while a custom emoji send owns the composer.
        let admitsAttachments: () -> Bool
        let isOnScreen: () -> Bool
    }

    let composer: ConversationComposerState
    let appState: AppState
    let chat: Chat
    let requestFocus: () -> Void
    let dismissKeyboard: () -> Void

    func takePhoto() {
        guard composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            appState.present(.warning(L10n.string("Camera is not available on this device")))
            return
        }
        composer.showCameraCapture = true
    }

    func openPhotoLibrary() {
        guard composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        composer.showPhotoLibraryPicker = true
    }

    func openFileImporter() {
        guard composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        composer.fileProductTicket = appState.productAnalytics.ticket()
        composer.showFileImporter = true
    }

    func openContactPicker() {
        guard composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        composer.showContactPicker = true
    }

    func canBeginSelection() -> Bool {
        chat.admitsAttachments() && composer.hasSavedDraft && hasRoomForMore()
    }

    func pasteImage(_ image: UIImage) {
        guard composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        addCameraImage(image)
    }

    func pasteFiles(_ items: [ComposerPastedFileItem]) {
        guard !items.isEmpty, composer.editSession == nil else { return }
        guard canBeginSelection() else { return }
        let maxSlots = remainingSlots
        let taskID = UUID()
        let finishPreparing = composer.beginAttachmentPreparation()
        let task = Task { @MainActor in
            defer {
                finishPreparing()
                composer.pasteFileTasks.removeValue(forKey: taskID)
            }
            let staging = await ComposerPasteFileImporter.stageFiles(items, maxFiles: maxSlots)
            defer {
                if let stagingDirectory = staging.stagingDirectory {
                    ComposerPasteFileImporter.removeStagingDirectory(stagingDirectory)
                }
            }
            guard !Task.isCancelled, takesIncomingFiles else { return }
            if let firstFailure = staging.firstFailure {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: firstFailure))
            }
            if staging.hadOverflow, remainingSlots >= staging.stagedURLs.count {
                presentMaxAttachmentWarning()
            }
            guard !staging.stagedURLs.isEmpty else { return }
            var addedCount = 0
            let adding = addFiles(
                staging.stagedURLs,
                onlyWhileTakingIncomingFiles: true,
                onCommitted: { addedCount += 1 }
            )
            if let adding {
                _ = await withTaskCancellationHandler {
                    await adding.value
                } onCancel: {
                    adding.cancel()
                }
            }
            guard !Task.isCancelled else { return }
            if addedCount > 0 {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: L10n.plural("%lld attachments added", Int64(addedCount))
                )
            }
        }
        composer.pasteFileTasks[taskID] = task
    }

    func receiveDroppedFiles(_ urls: [URL]) -> Bool {
        let fileURLs = ChatSplitSelection.droppedFileURLs(urls)
        guard !fileURLs.isEmpty, composer.editSession == nil, canBeginSelection() else { return false }
        addFiles(fileURLs)
        return true
    }

    func addContactCard(_ contact: CNContact) {
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            do {
                let data = try ContactCardExport.data(for: contact)
                let attachment = try await MediaDraftProcessor.preparedAttachment(
                    from: data,
                    fileName: ContactCardExport.fileName(for: contact),
                    typeIdentifier: "public.vcard"
                )
                append(attachment)
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add contact"), error: error))
            }
        }
    }

    private func addCameraImage(_ image: UIImage) {
        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.cameraPrepare, since: timing, outcome: outcome) }
            do {
                let attachment = try await MediaDraftProcessor.preparedAttachment(from: image, fileName: nil)
                if append(attachment) { outcome = .success }
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }

    func addCameraCapture(_ capture: CameraCapture) {
        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.cameraPrepare, since: timing, outcome: outcome) }
            do {
                let attachment: MediaDraftAttachment
                switch capture.content {
                case .photo(let data):
                    attachment = try await MediaDraftProcessor.preparedAttachment(
                        from: data,
                        fileName: "camera.jpg",
                        typeIdentifier: UTType.jpeg.identifier
                    )
                case .video(let url):
                    defer { try? FileManager.default.removeItem(at: url) }
                    attachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: url)
                }
                if append(attachment) { outcome = .success }
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }

    func addPhotoLibrarySelections(_ selections: [PhotoLibrarySelection]) {
        guard hasRoomForMore() else { return }

        let selected = Array(selections.prefix(remainingSlots))
        guard !selected.isEmpty else { return }
        if selected.count < selections.count {
            presentMaxAttachmentWarning()
        }

        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.libraryPrepare, since: timing, outcome: outcome) }
            var prepared: [MediaDraftAttachment] = []
            for selection in selected {
                do {
                    let attachment = try await MediaDraftProcessor.preparedAttachment(
                        from: selection.data,
                        fileName: selection.fileName,
                        typeIdentifier: selection.typeIdentifier
                    )
                    prepared.append(attachment)
                } catch is CancellationError {
                    return
                } catch {
                    appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
                }
            }
            guard !prepared.isEmpty else { return }
            if appendPreparedVisualDrafts(prepared), prepared.count == selected.count { outcome = .success }
        }
    }

    private func appendPreparedVisualDrafts(_ attachments: [MediaDraftAttachment]) -> Bool {
        guard admitsPreparedAttachments() else { return false }
        let slotted = Array(attachments.prefix(remainingSlots))
        guard !slotted.isEmpty else {
            presentMaxAttachmentWarning()
            return false
        }
        let (accepted, refused) = MediaFileUploadLimit.admitting(slotted, alongside: composer.mediaDrafts)
        composer.mediaDrafts.append(contentsOf: accepted)
        if slotted.count < attachments.count {
            presentMaxAttachmentWarning()
        }
        if refused > 0 {
            presentBatchLimitWarning()
        }
        requestFocus()
        return accepted.count == attachments.count
    }

    func addFileImporterResult(_ result: Result<[URL], Error>) {
        let outcome: ProductOutcome
        switch result {
        case .success(let urls): outcome = urls.isEmpty ? .cancelled : .success
        case .failure(let error): outcome = (error as NSError).code == NSUserCancelledError ? .cancelled : .failure
        }
        appState.productAnalytics.record(.attachment(.picker, outcome), ticket: composer.fileProductTicket)
        composer.fileProductTicket = nil
        switch result {
        case .success(let urls):
            addFiles(urls)
        case .failure(let error):
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
        }
    }

    @discardableResult
    func addFiles(
        _ urls: [URL],
        onlyWhileTakingIncomingFiles: Bool = false,
        onCommitted: (@MainActor () -> Void)? = nil
    ) -> Task<[URL], Never>? {
        guard hasRoomForMore() else { return nil }
        let selected = Array(urls.prefix(remainingSlots))
        if selected.count < urls.count {
            presentMaxAttachmentWarning()
        }

        // Keep-first audio policy for every file source (drop, importer, incoming files):
        // a second audio file is skipped with the notice below, never replacing the first.
        let finishPreparing = composer.beginAttachmentPreparation()
        return Task { @MainActor in
            defer { finishPreparing() }
            var skippedAudio = false
            defer {
                if skippedAudio {
                    appState.present(.warning(L10n.string("A message can carry one audio file, so only the first was added")))
                }
            }
            for (index, url) in selected.enumerated() {
                if Task.isCancelled { return Array(selected[index...]) }
                let isSecurityScoped = url.startAccessingSecurityScopedResource()
                defer {
                    if isSecurityScoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let source = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .nameKey])
                let kind = MediaDraftProcessor.kind(
                    for: source?.contentType?.identifier,
                    fileName: source?.name ?? url.lastPathComponent
                )
                if kind == .audio, composer.mediaDrafts.contains(where: { $0.kind == .audio }) {
                    skippedAudio = true
                    continue
                }
                if let size = source?.fileSize,
                   MediaDraftProcessor.sendsSourceBytes(kind),
                   !MediaFileUploadLimit.fits(size, alongside: MediaDraftProcessor.draftsKept(
                       composer.mediaDrafts, addingAudio: kind == .audio
                   ).map(\.data.count)) {
                    presentBatchLimitWarning()
                    continue
                }
                do {
                    let attachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: url)
                    if Task.isCancelled { return Array(selected[index...]) }
                    if onlyWhileTakingIncomingFiles, !takesIncomingFiles { return Array(selected[index...]) }
                    if attachment.kind == .audio, composer.mediaDrafts.contains(where: { $0.kind == .audio }) {
                        skippedAudio = true
                        continue
                    }
                    if append(attachment) {
                        onCommitted?()
                    }
                } catch is CancellationError {
                    return Array(selected[index...])
                } catch {
                    appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
                }
            }
            return []
        }
    }

    private var takesIncomingFiles: Bool {
        chat.isOnScreen() && composer.editSession == nil && composer.hasSavedDraft && chat.admitsAttachments()
    }

    var acceptsIncomingFiles: Bool {
        takesIncomingFiles && incomingFileRoute.map(appState.navigation.hasIncomingFiles(for:)) == true
    }

    private var incomingFileRoute: VisibleChatRoute? {
        guard let accountRef = chat.accountRef, accountRef == appState.activeAccountRef else { return nil }
        return VisibleChatRoute(accountRef: accountRef, groupIdHex: chat.groupIdHex)
    }

    func attachIncomingFiles() {
        guard acceptsIncomingFiles, let route = incomingFileRoute else { return }
        let urls = appState.navigation.takeIncomingFiles(for: route)
        guard !urls.isEmpty else { return }
        let adding = addFiles(urls, onlyWhileTakingIncomingFiles: true)
        Task {
            let unreached = await adding?.value ?? []
            appState.navigation.returnIncomingFiles(unreached, to: route)
            let handled = urls.filter { !unreached.contains($0) }
            await Task.detached(priority: .utility) { IncomingFileInbox.remove(handled) }.value
        }
    }

    var remainingSlots: Int {
        max(0, MediaDraftProcessor.maxAttachmentCount - composer.mediaDrafts.count)
    }

    /// An attachment that finished preparing during an edit is refused with a
    /// notice: ending the edit restores the attachments from before it, and an
    /// audio draft clears the composer text, which is then the message being edited.
    private func admitsPreparedAttachments() -> Bool {
        guard composer.editSession == nil else {
            appState.present(.warning(L10n.string("Couldn't add attachment")))
            return false
        }
        return chat.admitsAttachments() && composer.hasSavedDraft
    }

    @discardableResult
    func append(
        _ attachment: MediaDraftAttachment,
        draftAtHoldStart: String = ""
    ) -> Bool {
        guard admitsPreparedAttachments() else { return false }
        let kept = MediaDraftProcessor.draftsKept(composer.mediaDrafts, addingAudio: attachment.kind == .audio)
        guard kept.count < MediaDraftProcessor.maxAttachmentCount else {
            presentMaxAttachmentWarning()
            return false
        }
        guard MediaFileUploadLimit.admitting([attachment], alongside: kept).refused == 0 else {
            presentBatchLimitWarning()
            return false
        }
        composer.mediaDrafts = kept + [attachment]
        if attachment.kind == .audio {
            composer.draft = VoiceNoteDraftText.draftAfterAttaching(
                current: composer.draft,
                atHoldStart: draftAtHoldStart
            )
            dismissKeyboard()
            return true
        }
        requestFocus()
        return true
    }

    func remove(_ id: MediaDraftAttachment.ID) {
        composer.retireVoicePreparation()
        composer.mediaDrafts.removeAll { $0.id == id }
    }

    func preview(_ id: MediaDraftAttachment.ID) {
        composer.mediaSelection = ComposerMediaSelection(
            attachments: composer.mediaDrafts,
            initialItemID: id
        )
    }

    func apply(
        _ selection: ComposerMediaSelection,
        includedItemIDs: Set<MediaDraftAttachment.ID>
    ) {
        composer.mediaDrafts = selection.applying(
            includedItemIDs: includedItemIDs,
            to: composer.mediaDrafts
        )
    }

    /// Says why when the chat takes no media or the message is full.
    private func hasRoomForMore() -> Bool {
        guard chat.takesMedia() else {
            appState.present(.warning(L10n.string("Media is not available in this group")))
            return false
        }
        guard remainingSlots > 0 else {
            presentMaxAttachmentWarning()
            return false
        }
        return true
    }

    private func presentBatchLimitWarning() {
        appState.present(UserFacingError.toast(
            title: L10n.string("Couldn't add attachment"),
            error: MediaFileUploadFailure.exceedsTransferLimit(attachmentCount: 2)
        ))
    }

    private func presentMaxAttachmentWarning() {
        appState.present(.warning(L10n.plural("You can send up to %lld attachments at once", Int64(MediaDraftProcessor.maxAttachmentCount))))
    }
}
