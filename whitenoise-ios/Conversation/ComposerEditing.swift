import Foundation
import MarmotKit

/// Edits a sent message in the composer. The message being written is put aside
/// meanwhile and comes back afterwards.
@MainActor
struct ComposerEditing {
    let composer: ConversationComposerState
    let chat: () -> (any ComposerChat)?
    let cancelRecording: () -> Void
    let requestFocus: () -> Void

    /// False while the text is still what was sent.
    var allowsSubmission: Bool {
        guard let editSession = composer.editSession, let chat = chat(),
              let outgoing = chat.preparedComposerText(composer.draft)
        else { return composer.editSession == nil }
        return outgoing != editSession.message.plaintext
    }

    func begin(_ message: AppMessageRecordFfi) {
        guard let chat = chat() else { return }
        let preservedDraft = composer.editSession?.preservedDraft ?? composer.draft
        let preservedMediaDrafts = composer.editSession?.preservedMediaDrafts ?? composer.mediaDrafts
        let preservedMentionState = composer.editSession?.preservedMentionState
            ?? chat.composerMentionDraftState(for: preservedDraft)
        let preservedReplyTargetMessageIdHex = composer.editSession?.preservedReplyTargetMessageIdHex
            ?? chat.replyTargetMessageIdHex
        chat.restoreReplyTarget(messageIdHex: nil)
        composer.mediaDrafts.removeAll()
        cancelRecording()
        // Dictation belongs to the draft it started on; it must not land in,
        // or be sent from, another one.
        composer.dictation.cancel()
        composer.editSession = ConversationComposerState.EditSession(
            message: message,
            preservedDraft: preservedDraft,
            preservedMediaDrafts: preservedMediaDrafts,
            preservedMentionState: preservedMentionState,
            preservedReplyTargetMessageIdHex: preservedReplyTargetMessageIdHex
        )
        composer.draft = chat.editingText(for: message)
        requestFocus()
    }

    func save() {
        guard allowsSubmission, let editSession = composer.editSession, let chat = chat() else { return }
        let editedContent = composer.draft
        // The save restores the preserved draft when it lands; dictation
        // finishing meanwhile would be lost or mixed into it.
        composer.dictation.cancel()
        composer.editSaveInFlight = true
        Task {
            defer { composer.editSaveInFlight = false }
            guard await chat.editMessage(editSession.message, content: editedContent) else { return }
            guard composer.editSession?.id == editSession.id else { return }
            end(editSession, in: chat)
        }
    }

    func cancel() {
        guard let editSession = composer.editSession, let chat = chat() else { return }
        composer.dictation.cancel()
        end(editSession, in: chat)
    }

    private func end(_ editSession: ConversationComposerState.EditSession, in chat: any ComposerChat) {
        composer.editSession = nil
        composer.show(
            editSession.preservedDraft, mentions: editSession.preservedMentionState,
            replyingTo: editSession.preservedReplyTargetMessageIdHex,
            attachments: editSession.preservedMediaDrafts, in: chat
        )
    }
}
