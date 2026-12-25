import Foundation

/// Keeps the message being written as the draft of its chat.
@MainActor
struct ComposerDrafts {
    let composer: ConversationComposerState
    let store: ConversationDraftStore
    let toasts: ToastState
    /// Nil without a profile: then nothing is read or saved.
    let key: ConversationDraftKey?
    /// Nil until the chat is loaded.
    let chat: () -> (any ComposerChat)?
    let mentionDisplayName: MarkdownMentionResolver

    /// The saved draft changed elsewhere, and the user hasn't chosen one yet.
    var isConflicted: Bool { key.map(store.conflictedKeys.contains) ?? false }

    @discardableResult
    func restore(surfacesTransientFailures: Bool = true) async -> ConversationDraftLoadResult? {
        guard let key, let chat = chat() else { return nil }
        let draftBeforeLoad = composer.draft
        let mediaIDsBeforeLoad = composer.mediaDrafts.map(\.id)
        let replyBeforeLoad = chat.replyTargetMessageIdHex
        let result = await store.loadSnapshot(
            accountRef: key.accountRef,
            groupIdHex: key.groupIdHex,
            surfacesTransientFailures: surfacesTransientFailures
        )
        // Transient and cancelled results are retried by the caller, and writes
        // keep the draft's files meanwhile. After a failed read nothing could
        // show or remove them, so writes stop keeping them.
        guard result.hydratesComposer, !Task.isCancelled, composer.editSession == nil else {
            if result == .failed { composer.draftHydrationFailed = true }
            return result
        }
        composer.didRestorePersistedDraft = true
        composer.draftHydrationFailed = false
        let isUntouched = composer.draft == draftBeforeLoad
            && composer.mediaDrafts.map(\.id) == mediaIDsBeforeLoad
            && chat.replyTargetMessageIdHex == replyBeforeLoad
        guard case .loaded(let loaded) = result, let snapshot = loaded else {
            guard isUntouched else { return result }
            composer.draft = ""
            composer.mediaDrafts.removeAll()
            chat.restoreReplyTarget(messageIdHex: nil)
            return result
        }
        guard isUntouched else {
            // Edited while loading: the edit wins, but the saved attachments
            // stay. Leaving one out would have MDK delete its file.
            // Attachments removed during the read stay removed.
            let removed = Set(mediaIDsBeforeLoad).subtracting(composer.mediaDrafts.map(\.id))
            let merged = ConversationDraftHydrationGate.attachments(
                composer: composer.mediaDrafts, loaded: snapshot.mediaAttachments.filter { !removed.contains($0.id) })
            if merged.map(\.id) != composer.mediaDrafts.map(\.id) {
                composer.mediaDrafts = merged
                save()
            }
            return result
        }
        let mentions = ComposerMentionDraftState(
            canonicalText: snapshot.canonicalText,
            mentionDisplayName: mentionDisplayName
        )
        composer.show(
            mentions.draft, mentions: mentions, replyingTo: snapshot.replyToMessageIdHex,
            attachments: snapshot.mediaAttachments, in: chat
        )
        return result
    }

    func resolveConflict(keepLocal: Bool) {
        guard let key else { return }
        Task {
            do {
                try await store.resolveConflict(
                    accountRef: key.accountRef,
                    groupIdHex: key.groupIdHex,
                    keepLocal: keepLocal
                )
                if !keepLocal {
                    await restore()
                } else if composer.editSession == nil,
                          !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !composer.mediaDrafts.isEmpty
                            || chat()?.replyTargetMessageIdHex != nil {
                    save()
                }
            } catch {
                toasts.present(UserFacingError.toast(title: L10n.string("Draft changed"), error: error))
            }
        }
    }

    /// Saves an edit. `text` is what the field holds now, which may be ahead of the composer.
    func noteChange(text: String? = nil) {
        guard ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: composer.didRestorePersistedDraft,
            alreadyChanged: composer.composerChangedBeforeDraftRestore,
            composerIsEmpty: (text ?? composer.draft).isEmpty && composer.mediaDrafts.isEmpty
                && chat()?.replyTargetMessageIdHex == nil
        ) else { return }
        if !composer.didRestorePersistedDraft { composer.composerChangedBeforeDraftRestore = true }
        save(text: text)
    }

    func save(text: String? = nil) {
        let text = text ?? composer.draft
        save(
            chat()?.composerMentionDraftState(for: text)
                ?? ComposerMentionDraftState(draft: text, selectedMentions: []),
            replyingTo: chat()?.replyTargetMessageIdHex,
            attachments: composer.mediaDrafts
        )
    }

    /// Saves the message for when the chat opens again. During an edit that's
    /// the one from before it.
    func saveForClosing() {
        guard let editSession = composer.editSession else { return save() }
        save(
            editSession.preservedMentionState,
            replyingTo: editSession.preservedReplyTargetMessageIdHex,
            attachments: editSession.preservedMediaDrafts
        )
    }

    private func save(
        _ mentions: ComposerMentionDraftState,
        replyingTo messageIdHex: String?,
        attachments: [MediaDraftAttachment]
    ) {
        guard chat()?.isLocallyReset != true, let key else { return }
        // An untouched composer that never hydrated (runtime still resuming)
        // must not overwrite or delete the saved draft.
        guard composer.didRestorePersistedDraft || composer.composerChangedBeforeDraftRestore else { return }
        store.setDraft(
            ConversationDraftSnapshot(
                canonicalText: mentions.canonicalText,
                replyToMessageIdHex: messageIdHex,
                mediaAttachments: attachments
            ),
            accountRef: key.accountRef,
            groupIdHex: key.groupIdHex,
            keepsSavedFiles: composer.keepsSavedFiles
        )
    }
}
