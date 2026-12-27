import Foundation
import MarmotKit

/// Sends the message being written, and what the composer's menu sends at once.
@MainActor
struct ComposerSending {
    let composer: ConversationComposerState
    let drafts: ComposerDrafts
    let editing: ComposerEditing
    let analytics: ProductAnalyticsRecorder
    let viewModel: () -> ConversationViewModel?
    let activeAccountRef: () -> String?
    /// Shows the newest messages again.
    let followLatest: () -> Void

    func send() {
        guard let viewModel = viewModel(), viewModel.canSendMessages else { return }
        let isEditing = composer.editSession != nil
        // Attachments still preparing would be missing from the snapshot.
        guard isEditing || (composer.hasSavedDraft && composer.preparingAttachmentCount == 0) else { return }
        // Reject over-limit text before any snapshot, staging, edit or send so
        // the draft, reply target and attachments stay exactly as they are.
        if let rejection = ConversationSendPreparation.textRejection(
            forOutgoing: viewModel.preparedComposerText(composer.draft)
        ) {
            present(rejection)
            return
        }
        guard !isEditing else { return editing.save() }
        guard let key = drafts.key else { return }
        if drafts.isConflicted {
            composer.showDraftConflictAlert = true
            return
        }
        if let rejection = ConversationSendPreparation.removeOversizedAttachments(from: &composer.mediaDrafts) {
            drafts.save()
            present(rejection)
            return
        }
        let originalAttachments = composer.mediaDrafts
        let originalReply = viewModel.replyTargetMessageIdHex
        let mentionState = viewModel.composerMentionDraftState(for: composer.draft)
        let saved = ConversationDraftSnapshot(canonicalText: mentionState.canonicalText.trimmingCharacters(in: .whitespacesAndNewlines),
            replyToMessageIdHex: originalReply, mediaAttachments: originalAttachments)
        guard !saved.canonicalText.isEmpty || !originalAttachments.isEmpty else { return }
        if let outgoing = viewModel.preparedComposerText(composer.draft) {
            let customEmoji = viewModel.customEmojiUsed(in: outgoing)
            if !customEmoji.isEmpty {
                let submitted = ConversationDraftSnapshot(canonicalText: mentionState.canonicalText,
                                                          replyToMessageIdHex: originalReply, mediaAttachments: [])
                sendWithCustomEmoji(outgoing, emoji: customEmoji, replyTargetId: originalReply,
                                    submitted: submitted, viewModel: viewModel)
                return
            }
        }

        // Everything up to the staged bubble is synchronous: the draft round-trip
        // and MDK are not on the path to the user's first visual acknowledgment.
        // The store is told in the same turn, so clearing the composer can't delete
        // the draft the queued submission still has to claim by revision.
        let tapped = analytics.beginTiming()
        let tappedContents = ConversationComposerContents(
            draft: composer.draft,
            mediaDrafts: originalAttachments,
            replyTargetMessageIdHex: originalReply
        )
        guard let staged = viewModel.stagePreparedSend(
            text: viewModel.consumeComposerText(composer.draft) ?? "",
            attachments: originalAttachments,
            replyTargetMessageIdHex: originalReply
        ) else {
            // Nothing left the composer. Only its mentions were taken.
            viewModel.restoreComposerMentionDraftState(mentionState)
            return
        }
        composer.draft = ""
        composer.mediaDrafts = []
        // Until MDK holds a large attachment as a file in the draft, there is
        // no draft revision to claim: clearing the composer deletes the saved
        // draft, and a failed send stays in its bubble. A text doesn't wait for
        // the send that holds the draft, such as a photo's, so it goes without.
        let goesBesideDraft = originalAttachments.isEmpty && drafts.store.isHeldBySend(
            accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        let sendsThroughDraft = !goesBesideDraft && drafts.store.sendsThroughDraft(
            originalAttachments, accountRef: key.accountRef, groupIdHex: key.groupIdHex
        )
        if goesBesideDraft {
            drafts.store.discardTypedDuringSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        } else if sendsThroughDraft {
            drafts.store.beginQueuedSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        }
        // The bubble is already in the timeline above. Everything below is
        // viewport follow-up: it never gates the local row, and when the window
        // is already on the live tail it issues no window command at all — a
        // redundant `returnToLatest` here delays MDK's pending-row projection.
        followLatest()

        guard sendsThroughDraft else {
            viewModel.enqueueStagedSubmission(hasAttachments: !originalAttachments.isEmpty) {
                if let rejection = await viewModel.submitStagedSend(staged) {
                    recover(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                }
            }
            return
        }

        // `ConversationDraftStore` admits one revision-checked submission at a
        // time, so queued sends serialize here while their bubbles are already up.
        viewModel.enqueueStagedSubmission(hasAttachments: !originalAttachments.isEmpty) {
            do {
                let revision = try await drafts.store.prepareSend(saved, accountRef: key.accountRef, groupIdHex: key.groupIdHex)
                analytics.recordTiming(.sendDraftReady, since: tapped)
                let rejection = await viewModel.submitStagedSend(staged, draftRevision: revision) { accepted in
                    await drafts.store.finishSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex, accepted: accepted)
                }
                if let rejection {
                    recover(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                }
            } catch {
                // The draft never reached a revision, so the submission was
                // never admitted. Leave the message in its bubble as a failed
                // send rather than publishing outside the revision-checked flow
                // or clobbering whatever the composer holds by now.
                analytics.recordTiming(.sendDraftReady, since: tapped, outcome: .failure)
                viewModel.failStagedSend(staged)
                if let rejection = ConversationSendPreparation.draftRejection(for: error, attachments: staged.attachments) {
                    recover(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                } else {
                    drafts.toasts.present(UserFacingError.toast(title: L10n.string("Send failed"), error: error))
                }
            }
            // A newer draft typed while this send was queued may have been
            // overwritten by its submitted snapshot; re-persist what's in the
            // composer now.
            if composer.editSession == nil, !composer.draft.isEmpty || !composer.mediaDrafts.isEmpty {
                drafts.save()
            }
        }
    }

    private func recover(
        _ staged: StagedOutgoingSend,
        rejection: OutgoingSendSizeRejection,
        tapped: ConversationComposerContents,
        mentionState: ComposerMentionDraftState
    ) {
        guard let viewModel = viewModel() else { return }
        let restored = ConversationSendRecovery.restoredContents(
            after: rejection,
            tapped: tapped,
            current: ConversationComposerContents(
                draft: composer.draft,
                mediaDrafts: composer.mediaDrafts,
                replyTargetMessageIdHex: viewModel.replyTargetMessageIdHex
            ),
            isEditing: composer.editSession != nil
        )
        if let restored {
            composer.show(
                restored.draft, mentions: mentionState, replyingTo: restored.replyTargetMessageIdHex,
                attachments: restored.mediaDrafts, in: viewModel
            )
        }
        viewModel.settleSizeRejectedSend(staged, rejection: rejection, restoredToComposer: restored != nil)
    }

    /// Reports a size rejection whose message is still in the composer.
    private func present(_ rejection: OutgoingSendSizeRejection) {
        Haptics.error()
        let notice = ConversationSendRecovery.notice(for: rejection, restored: true)
        drafts.toasts.present(.error(notice.title, message: notice.message))
    }

    /// Custom emoji messages publish through `sendTaggedMedia`, which has no
    /// draft revision or client token. The chat is claimed in the draft store
    /// for the whole send, so this and any reopened composer keep Send
    /// disabled and refuse attachments while the draft stays visible. Once MDK
    /// accepts it, the store clears the saved draft (even if this view is
    /// gone) and the composer on screen clears itself in
    /// `clearAcceptedCustomEmojiSend`. Any failure keeps the draft with an
    /// inline error so Send retries without re-uploading.
    private func sendWithCustomEmoji(
        _ text: String,
        emoji: [CustomEmojiSendable],
        replyTargetId: String?,
        submitted: ConversationDraftSnapshot,
        viewModel: ConversationViewModel
    ) {
        guard !viewModel.isSendingCustomEmojiMessage else { return }
        // A composer still showing an already accepted message clears instead.
        clearAcceptedCustomEmojiSend()
        guard !composer.draft.isEmpty else { return }
        guard composer.mediaDrafts.isEmpty else {
            viewModel.reportCustomEmojiSendError(.mixedWithAttachments)
            return
        }
        Task {
            await viewModel.sendCustomEmojiMessage(text: text, replyTargetId: replyTargetId, emoji: emoji, draft: submitted)
        }
    }

    /// Clears the composer on screen after its chat's custom emoji send was
    /// accepted, but only while it still shows exactly what was submitted:
    /// any change to the text, reply target, edit session or attachments
    /// during the upload keeps the composer.
    func clearAcceptedCustomEmojiSend() {
        guard let viewModel = viewModel(), let accepted = viewModel.acceptedCustomEmojiSend,
              CustomEmojiComposerReconciliation.clears(
                  submitted: accepted.submitted,
                  canonicalText: viewModel.composerMentionDraftState(for: composer.draft).canonicalText,
                  replyTargetId: viewModel.replyTargetMessageIdHex,
                  hasMediaDrafts: !composer.mediaDrafts.isEmpty,
                  isEditing: composer.editSession != nil
              ) else { return }
        _ = viewModel.consumeComposerText(composer.draft)
        if viewModel.replyTargetMessageIdHex != nil {
            viewModel.restoreReplyTarget(messageIdHex: nil)
        }
        composer.draft = ""
        viewModel.consumeAcceptedCustomEmojiSend(accepted.id)
        followLatest()
    }

    func admitSendOrWarn() -> Bool {
        if viewModel()?.canSendMessages == true { return true }
        if let message = viewModel()?.sendBlockedMessage { drafts.toasts.present(.warning(message)) }
        return false
    }

    func openCustomEmojiPicker() {
        guard composer.editSession == nil, let viewModel = viewModel(), viewModel.canSendCustomEmoji else { return }
        let emoji = viewModel.customEmojiSendables
        guard !emoji.isEmpty else { return }
        composer.customEmojiPicker = ConversationComposerState.CustomEmojiPicker(emoji: emoji)
    }

    func openLocationPicker() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        composer.showLocationPicker = true
    }

    func openPollComposer() {
        guard composer.editSession == nil,
              let viewModel = viewModel(),
              viewModel.canCreatePolls,
              let accountRef = activeAccountRef()
        else { return }
        composer.pollComposerSession = PollComposerSession(accountRef: accountRef)
    }

    func openUserPicker() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        composer.showUserPicker = true
    }

    func openGiphySearch() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        guard GiphyBuildConfig.current().isAvailable else {
            drafts.toasts.present(.warning(L10n.string("GIF search isn't configured in this build.")))
            return
        }
        composer.showGiphySearch = true
    }

    func sendGiphyResult(_ result: GiphySearchResult) {
        guard admitSendOrWarn(), let viewModel = viewModel() else { return }
        Task { await viewModel.sendPreparedComposerText(result.media.wireText) }
        followLatest()
    }

    func sendSticker(_ sticker: StickerFfi) {
        guard admitSendOrWarn(), let viewModel = viewModel() else { return }
        Task { await viewModel.sendSticker(sticker) }
        followLatest()
    }

    func sendSharedLocation(latitude: Double, longitude: Double) {
        guard let viewModel = viewModel(), viewModel.canSendMessages else { return }
        let text = SharedLocationText.value(latitude: latitude, longitude: longitude)
        Task { await viewModel.sendPreparedComposerText(text) }
        followLatest()
    }

    func sendSharedUser(name: String?, npub: String) {
        guard let viewModel = viewModel(), viewModel.canSendMessages,
              let text = SharedUserText.value(name: name, npub: npub) else { return }
        Task { await viewModel.sendPreparedComposerText(text) }
        followLatest()
    }

    /// The sheet of a poll that MDK doesn't take stays open, and the chat behind it where it is.
    func sendPoll(_ submission: PollDraft.Submission, from session: PollComposerSession) async throws {
        guard let viewModel = viewModel(), session.isCurrent(
            activeAccountRef: activeAccountRef(), activeSessionID: composer.pollComposerSession?.id
        ) else { throw PollActionError.unavailable }
        try await viewModel.createPoll(submission)
        guard composer.pollComposerSession?.id == session.id else { return }
        composer.pollComposerSession = nil
        followLatest()
    }
}

enum ConversationSendPreparation {
    /// Rejects canonical outbound text (after mention expansion) over the
    /// protocol's max length before anything leaves the composer (#1276).
    static func textRejection(forOutgoing outgoing: String?) -> OutgoingSendSizeRejection? {
        guard let outgoing, !OutgoingSendSizePolicy.admitsText(outgoing) else { return nil }
        return .text
    }

    static func removeOversizedAttachments(from mediaDrafts: inout [MediaDraftAttachment]) -> OutgoingSendSizeRejection? {
        let oversized = OutgoingSendSizePolicy.oversizedAttachmentIDs(in: mediaDrafts)
        guard !oversized.isEmpty else { return nil }
        mediaDrafts.removeAll { oversized.contains($0.id) }
        return .attachments(oversized)
    }

    static func draftRejection(for error: Error, attachments: [MediaDraftAttachment]) -> OutgoingSendSizeRejection? {
        OutgoingSendSizePolicy.rejection(
            for: error,
            phase: attachments.isEmpty ? .admission : .upload(candidates: attachments)
        )
    }
}
