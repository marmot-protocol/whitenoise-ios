import Foundation
import UIKit

/// Speaking into the composer: dictation into its text field, and voice messages.
@MainActor
struct ComposerVoiceInput {
    let composer: ConversationComposerState
    let toasts: ToastState
    let attachments: ComposerAttachments
    let voicePlayback: ConversationVoicePlaybackCoordinator
    /// The profile, chat and runtime a recording belongs to.
    let origin: () -> VoiceRecordingPreparationOrigin
    let replyTargetMessageIdHex: () -> String?
    let send: () -> Void
    let dismissKeyboard: () -> Void

    var dictationBinding: ComposerDictationBinding? {
        guard ComposerDictationSupport.isSupportedOS, composer.dictationPreferences.isEnabled else { return nil }
        return ComposerDictationBinding(
            state: composer.dictation.state,
            transcript: composer.dictation.transcript,
            onBegin: beginDictation,
            onDrag: { composer.dictation.updateDrag($0) },
            onEnd: { composer.dictation.endPress() },
            onCancel: { composer.dictation.cancel() },
            onStop: { composer.dictation.stopLocked() },
            sendsOnFinish: ComposerDictationPresentation.sendsOnFinish(
                isEditing: composer.editSession != nil,
                composerAtHoldStart: composer.dictationBaseline,
                composerNow: holdSnapshot
            )
        )
    }

    private func beginDictation(keyboardLanguage: String?, locked: Bool) {
        // A second hold during locked dictation must not move the running
        // session's baseline.
        guard !composer.voiceRecorder.isActive, !composer.dictation.isActive else { return }
        voicePlayback.stop()
        let languages = DictationLocalePolicy.candidateIdentifiers(
            lastKeyboardLanguage: keyboardLanguage,
            activeKeyboardLanguages: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
            preferredLanguages: Locale.preferredLanguages
        )
        composer.dictationBaseline = holdSnapshot
        composer.dictation.begin(
            localeIdentifiers: languages,
            locked: locked,
            onFinish: finishDictation,
            onError: presentDictationError
        )
    }

    /// Dictation is the fast path: what was said goes out at once. Editing a
    /// sent message only fills the field, since saving is a separate decision.
    func finishDictation(_ result: DictationResult) {
        let composerNow = holdSnapshot
        let merged = DictationTextMerge.merged(draft: composer.draft, transcript: result.text)
        guard merged != composer.draft else {
            if !result.isComplete {
                toasts.present(.error(L10n.string("Couldn't dictate")))
            }
            return
        }
        composer.draft = merged
        if !result.isComplete {
            toasts.present(.warning(
                L10n.string("Dictation stopped early"),
                message: L10n.string("Check the message before sending.")
            ))
        }
        guard ComposerDictationPresentation.sendsOnFinish(
            isEditing: composer.editSession != nil,
            isComplete: result.isComplete,
            composerAtHoldStart: composer.dictationBaseline,
            composerNow: composerNow
        ) else { return }
        // The text stays in the composer; say why it wasn't sent.
        if composer.editSession == nil, composer.preparingAttachmentCount > 0 {
            toasts.present(.warning(
                L10n.string("Message not sent yet"),
                message: L10n.string("Send it once the attachments finish preparing.")
            ))
            return
        }
        send()
    }

    private func presentDictationError(_ error: Error) {
        guard case DictationFailure.modelDownloading = error else {
            toasts.present(UserFacingError.toast(title: L10n.string("Couldn't dictate"), error: error))
            return
        }
        toasts.present(.warning(L10n.string("Getting dictation ready"), message: error.localizedDescription))
        guard #available(iOS 26.0, *),
              composer.dictationInstallWatch == nil,
              let install = DictationModelInstaller.shared.currentInstall
        else { return }
        composer.dictationInstallWatch = Task { @MainActor in
            let status = await install.value
            composer.dictationInstallWatch = nil
            guard !Task.isCancelled else { return }
            switch status {
            case .ready:
                toasts.present(.success(L10n.string("Dictation is ready")))
            case .failed:
                toasts.present(.error(L10n.string("Couldn't download the speech model")))
            default:
                // Still downloading in iOS: the next hold reports it again.
                break
            }
        }
    }

    private var holdSnapshot: ComposerHoldSnapshot {
        ComposerHoldSnapshot(
            draft: composer.draft,
            attachmentIDs: composer.mediaDrafts.map(\.id),
            replyTargetMessageIdHex: replyTargetMessageIdHex()
        )
    }

    func beginPress() {
        guard !composer.dictation.isActive else { return }
        guard attachments.canBeginSelection() else { return }
        voicePlayback.stop()
        composer.retireVoicePreparation()
        composer.voiceBaseline = holdSnapshot
        composer.voiceRecorder.beginPress { error in
            toasts.present(UserFacingError.toast(title: L10n.string("Couldn't record audio"), error: error))
        } onStopped: { result in
            addRecording(result)
        }
    }

    func updateDrag(_ translation: CGSize) {
        composer.voiceRecorder.updateDrag(translation)
    }

    func endPress() {
        let shouldDismissKeyboard = composer.voiceRecorder.hasStartedRecording
        let result = composer.voiceRecorder.endPress()
        if shouldDismissKeyboard {
            dismissKeyboard()
        }
        guard let result else { return }
        addRecording(result, sendsWhenReady: true)
    }

    func reviewLockedRecording() {
        guard let result = composer.voiceRecorder.stopLockedRecording() else { return }
        dismissKeyboard()
        addRecording(result, sendsWhenReady: false)
    }

    func stopLockedRecording() {
        guard let result = composer.voiceRecorder.stopLockedRecording() else { return }
        dismissKeyboard()
        addRecording(result, sendsWhenReady: true)
    }

    /// What was said until a call came in, the app was left or the composer
    /// went away is kept for review.
    func keepInterruptedRecording() {
        guard let result = composer.voiceRecorder.finishIfActive() else { return }
        addRecording(result)
    }

    func cancelRecording() {
        let shouldDismissKeyboard = composer.voiceRecorder.hasStartedRecording
        composer.voiceRecorder.cancel()
        composer.retireVoicePreparation()
        if shouldDismissKeyboard {
            dismissKeyboard()
        }
    }

    /// A finished hold sends its recording, like dictation, unless something
    /// else changed the composer meanwhile; a locked Stop stages the recording
    /// into the existing playable audio draft for review before sending.
    func addRecording(_ result: VoiceRecordingResult, sendsWhenReady: Bool = false) {
        composer.retireVoicePreparation()
        let generation = composer.voicePreparationGeneration
        let baseline = composer.voiceBaseline
        let originAtStart = origin()
        let finishPreparing = composer.beginAttachmentPreparation(showsInStrip: false)
        composer.voicePreparationTask = Task { @MainActor in
            defer {
                finishPreparing()
                if composer.voicePreparationGeneration == generation {
                    composer.voicePreparationTask = nil
                }
            }
            do {
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: result.url)
                    return
                }
                let attachment = try await MediaDraftProcessor.preparedVoiceAttachment(from: result)
                // Released before the send below, which would otherwise wait on this file.
                finishPreparing()
                let disposition = VoiceRecordingPreparationPolicy.disposition(
                    sendsWhenReady: sendsWhenReady,
                    isEditing: composer.editSession != nil,
                    originAtStart: originAtStart,
                    originNow: origin(),
                    composerAtHoldStart: baseline,
                    composerNow: holdSnapshot,
                    tokenMatches: !Task.isCancelled && composer.voicePreparationGeneration == generation
                )
                switch disposition {
                case .discardStale:
                    return
                case .stageForReview:
                    attachments.append(attachment, draftAtHoldStart: baseline?.draft ?? "")
                case .stageAndSend:
                    if attachments.append(attachment, draftAtHoldStart: baseline?.draft ?? "") {
                        send()
                    }
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: result.url)
                return
            } catch {
                guard composer.voicePreparationGeneration == generation,
                      origin().isSameChat(as: originAtStart) else { return }
                toasts.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }
}
