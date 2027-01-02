import Foundation
import MarmotKit

extension MarmotClient {
    func approveOnboarding(accountID: String, revision: UInt64, recoveryEpoch: String?) async throws -> OnboardingSnapshotFfi {
        if let recoveryEpoch {
            return try await marmot.approveOnboardingRepairInEpoch(
                accountRef: accountID, revision: revision, recoveryEpoch: recoveryEpoch
            )
        }
        return try await marmot.approveOnboardingRepair(accountRef: accountID, revision: revision)
    }

    /// Persists a revision-bound preview only; it never signs or publishes.
    func proposeOnboardingRelayRepair(accountID: String, step: OnboardingStepFfi) async throws -> OnboardingSnapshotFfi {
        try await marmot.proposeOnboardingRelayRepair(accountRef: accountID, step: step)
    }

    func acknowledgeOnboarding(accountID: String, revision: UInt64, recoveryEpoch: String?) async throws -> OnboardingSnapshotFfi {
        if let recoveryEpoch {
            return try await marmot.acknowledgeOnboardingSingleDeviceInEpoch(
                accountRef: accountID, revision: revision, recoveryEpoch: recoveryEpoch
            )
        }
        return try await marmot.acknowledgeOnboardingSingleDevice(accountRef: accountID, revision: revision)
    }

    @concurrent
    func onboardingRecoveryRequired(accountRef: String) async throws -> Bool {
        try marmot.onboardingRecoveryRequired(accountRef: accountRef)
    }

    func recoverOnboarding(accountRef: String) async throws -> String {
        try await marmot.recoverOnboarding(accountRef: accountRef, acknowledgeLatestOnlyEvidence: true)
    }

    /// Durable local reads; no network I/O.
    func historyNotices(accountRef: String) async throws -> [HistoryNoticeFfi] {
        try await marmot.historyNotices(accountRef: accountRef)
    }

    /// False for a stale id: re-read the list.
    func dismissHistoryNotice(accountRef: String, noticeId: String) async throws -> Bool {
        try await marmot.dismissHistoryNotice(accountRef: accountRef, noticeId: noticeId)
    }

    func groupRecoveryStatus(accountRef: String, groupIdHex: String) async throws -> GroupRecoveryStatusFfi {
        try await marmot.groupRecoveryStatus(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func requestSiblingChatResync(accountRef: String, groupIdHex: String) async throws -> GroupRecoveryStatusFfi {
        try await marmot.requestSiblingChatResync(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func confirmSiblingChatResync(accountRef: String, groupIdHex: String) async throws -> GroupRecoveryStatusFfi {
        try await marmot.confirmSiblingChatResync(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func cancelSiblingChatResync(accountRef: String, groupIdHex: String) async throws -> GroupRecoveryStatusFfi {
        try await marmot.cancelSiblingChatResync(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func confirmGroupRejoin(accountRef: String, offer: GroupRejoinInvitationFfi) async throws -> GroupRecoveryStatusFfi {
        try await marmot.confirmGroupRejoin(
            accountRef: accountRef, welcomeIdHex: offer.welcomeIdHex, localStateToken: offer.localStateToken
        )
    }

    func declineGroupRejoin(accountRef: String, welcomeIdHex: String) async throws {
        try await marmot.declineGroupRejoin(accountRef: accountRef, welcomeIdHex: welcomeIdHex)
    }

    func presentedChatList(accountRef: String, includeArchived: Bool) async throws -> PresentedChatListSnapshotFfi {
        try await marmot.presentedChatList(accountRef: accountRef, includeArchived: includeArchived)
    }

    func presentedChatListRow(accountRef: String, groupIdHex: String) async throws -> PresentedChatRowFfi? {
        try await marmot.presentedChatListRow(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func openChatListWindow(accountRef: String, view: ChatListViewFfi) async throws -> ChatListWindowSubscription {
        try await marmot.openChatListWindow(accountRef: accountRef, view: view, initialRows: 50)
    }

    func openConversationWindow(accountRef: String, groupIdHex: String,
                                mode: ConversationOpenModeFfi = .automatic,
                                messageIdHex: String? = nil) async throws -> ConversationWindowSubscription {
        try await marmot.openConversationWindow(accountRef: accountRef, groupIdHex: groupIdHex,
            mode: mode, messageIdHex: messageIdHex, initialRows: 50, timeoutMs: 0)
    }

    @concurrent
    func selectedMessageDraft(accountRef: String, groupIdHex: String) async throws -> SelectedMessageDraftFfi {
        try marmot.selectedMessageDraft(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Saves `snapshot`, keeping each attachment the draft holds by its id
    /// (`retainedIDs`) and leaving out large ones it doesn't hold yet. MDK
    /// keeps the draft's other attachments unless they're in `removing`.
    @concurrent
    func saveMessageDraftIfRevision(accountRef: String, revision: MessageDraftRevisionFfi,
        snapshot: ConversationDraftSnapshot, retainedIDs: Set<String> = [],
        removingUnnamed removing: [String] = []) async throws -> SelectedMessageDraftFfi {
        let attachments = MessageDraftAttachmentInputs.inputs(for: snapshot.mediaAttachments,
            retainedIDs: retainedIDs, removingUnnamed: removing)
        return try marmot.saveMessageDraftInputsIfRevision(accountRef: accountRef, revision: revision,
            content: snapshot.canonicalText, replyToMessageIdHex: snapshot.replyToMessageIdHex,
            mediaAttachments: attachments)
    }

    /// Copies `attachment` into the account's encrypted media store as a
    /// file-backed attachment of the draft `revision` selects.
    func stageMessageDraftAttachment(accountRef: String, revision: MessageDraftRevisionFfi,
        attachment: MediaDraftAttachment, sourcePath: String,
        control: MediaFileTransferControlFfi) async throws -> SelectedMessageDraftFfi {
        try await marmot.stageMessageDraftAttachmentFile(accountRef: accountRef, revision: revision,
            request: MessageDraftAttachmentInputs.fileRequest(for: attachment, sourcePath: sourcePath),
            control: control)
    }

    @concurrent
    func clearMessageDraftIfRevision(accountRef: String, revision: MessageDraftRevisionFfi) async throws -> SelectedMessageDraftFfi {
        try marmot.clearMessageDraftIfRevision(accountRef: accountRef, revision: revision)
    }

    /// Leaving the chat cancels it, which removes a partly copied file.
    @concurrent
    func hydrateSelectedDraft(accountRef: String, selected: SelectedMessageDraftFfi) async throws -> MessageDraftFfi? {
        guard let draft = selected.draft else { return nil }
        var attachments: [MessageDraftAttachmentFfi] = []
        for item in draft.mediaAttachments {
            let bytes: Data
            if item.fileBacked {
                // Mapped from a private copy, never resident: it can be 512 MiB.
                bytes = try await PickedMediaFile.mappedData(expectedSize: item.plaintextSize) { offset in
                    try await marmot.readMessageDraftAttachment(accountRef: accountRef, revision: selected.revision,
                        attachmentId: item.id, offset: offset, limit: MessageDraftAttachmentInputs.readChunkBytes)
                }
            } else {
                let inline = try marmot.messageDraftAttachmentIfRevision(accountRef: accountRef,
                    revision: selected.revision, attachmentId: item.id)
                guard let inline else {
                    throw MarmotKitError.InvalidMessageDraft(details: "Draft attachment is unavailable.")
                }
                bytes = inline
            }
            attachments.append(MessageDraftAttachmentFfi(id: item.id, fileName: item.fileName, mediaType: item.mediaType,
                plaintext: bytes, dim: item.dim, thumbhash: item.thumbhash,
                durationSeconds: item.durationSeconds, waveformSamples: item.waveformSamples))
        }
        return MessageDraftFfi(groupIdHex: draft.groupIdHex, content: draft.content,
            replyToMessageIdHex: draft.replyToMessageIdHex, mediaAttachments: attachments,
            createdAtMs: draft.createdAtMs, updatedAtMs: draft.updatedAtMs)
    }

    func sendMessageDraft(accountRef: String, revision: MessageDraftRevisionFfi,
        attachments: [MediaAttachmentReferenceFfi]) async throws -> SendSummaryFfi {
        try await marmot.sendMessageDraft(accountRef: accountRef, revision: revision, attachments: attachments)
    }

    func subscribeAccountAttention() async throws -> AccountAttentionSubscription {
        try await marmot.subscribeAccountAttention()
    }

    func forgetGroupLocal(accountRef: String, groupIdHex: String) async throws -> Bool {
        try await marmot.forgetGroupLocal(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func openPresentedChatList(accountRef: String, includeArchived: Bool) async throws -> PresentedChatListSubscription {
        try await marmot.openPresentedChatList(accountRef: accountRef, includeArchived: includeArchived)
    }

    @concurrent
    func presentedChatListSubscriptionSnapshot(_ subscription: PresentedChatListSubscription) async -> PresentedChatListUpdateFfi? {
        subscription.snapshot()
    }
}
