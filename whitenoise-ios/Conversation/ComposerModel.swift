import Foundation
import Observation
import MarmotKit

nonisolated struct VerifiedMediaUploadAttachment {
    let index: Int
    let data: Data
    let reference: MediaAttachmentReferenceFfi
    /// Whether `data` still hashes to `reference.plaintextSha256`. False when
    /// MDK rewrote the outbound bytes (such as stripping image metadata): the
    /// reference stays authoritative for sending, while `data` must not be
    /// cached under the rewritten digest.
    let matchesLocalPlaintext: Bool
}

nonisolated enum MediaUploadIntegrity {
    static func verifiedAttachments(
        plaintexts: [Data],
        references: [MediaAttachmentReferenceFfi]
    ) async -> [VerifiedMediaUploadAttachment] {
        var verified: [VerifiedMediaUploadAttachment] = []
        verified.reserveCapacity(min(plaintexts.count, references.count))
        for (index, (data, reference)) in zip(plaintexts, references).enumerated() {
            let matches = await MediaPlaintextHash.matches(
                data,
                expectedSha256: reference.plaintextSha256
            )
            verified.append(VerifiedMediaUploadAttachment(
                index: index,
                data: data,
                reference: reference,
                matchesLocalPlaintext: matches
            ))
        }
        return verified
    }
}

enum MediaSubmissionRecovery {
    /// With no local-send status, only an abandoned wait leaves admission
    /// unknown. A file-backed upload error returns after MDK stopped, so its
    /// missing status is definitive.
    static func isAmbiguousWithoutStatus(_ error: Error) -> Bool {
        if error is MediaFileUploadFailure { return false }
        return error is CancellationError
            || (error as? MarmotKitError)?.isAccountWorkerResponseTimedOut == true
    }
}

/// What Try Again re-sends for a failed optimistic row: its text, or its
/// staged attachments with the caption. Nil once nothing can be re-sent,
/// which leaves the row discard-only.
nonisolated enum FailedSendRetry {
    case text(String)
    case media([MediaDraftAttachment], caption: String)

    static func payload(record: AppMessageRecordFfi, staged: [MessageMediaAttachment]?) -> FailedSendRetry? {
        if let staged, !staged.isEmpty {
            let attachments = staged.compactMap(MediaDraftAttachment.init(retrying:))
            guard attachments.count == staged.count else { return nil }
            return .media(attachments, caption: record.plaintext)
        }
        guard !record.plaintext.isEmpty,
              record.tags.allSatisfy({ $0.values.first != "_media_pending" })
        else { return nil }
        return .text(record.plaintext)
    }
}

/// One outgoing message already parked in the timeline, waiting for its draft
/// revision and its trip to MDK. Everything the send publishes is captured at
/// the Send tap, so a composer edit afterwards belongs to the next message.
@MainActor
struct StagedOutgoingSend {
    let tempId: String
    let clientToken: String
    let accountRef: String
    let lifetime: UUID
    let replyTargetId: String?
    let text: String
    let attachments: [MediaDraftAttachment]
    let uploadEpoch: Int
    let reportsSizeRejection: Bool
    fileprivate let contentTokens: Task<MarkdownDocumentFfi, Never>
    fileprivate let preparedUploads: [DraftMediaUpload?]

    func cancelPreparedUploads() {
        for upload in preparedUploads {
            upload?.cancel()
        }
    }
}

/// Owns the conversation composer's send pipeline: the reply target and the
/// text/media send FFI orchestration. Optimistic rows are handed to
/// `TimelineStore` (the overlay is timeline-mirror state, not composer state);
/// the group-derived send gates are injected as closures so the composer holds
/// no group roster. Carved out of `ConversationViewModel` (Phase 5b).
///
/// Sending is two-phase: `stage` parks the bubble synchronously at the tap, and
/// `submit` publishes it behind `sendQueue`. Nothing blocks the Send button for
/// the round-trip, so rapid consecutive sends each get their bubble at once.
@Observable
@MainActor
final class ComposerModel {
    /// The message the composer is currently replying to (set by swipe / menu).
    var replyingTo: AppMessageRecordFfi? {
        didSet {
            restoredReplyTargetMessageIdHex = nil
        }
    }
    private var restoredReplyTargetMessageIdHex: String?
    var replyTargetMessageIdHex: String? {
        if let messageIdHex = replyingTo?.messageIdHex, !messageIdHex.isEmpty {
            return messageIdHex
        }
        return restoredReplyTargetMessageIdHex
    }

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private let groupIdHex: String
    @ObservationIgnored private unowned let timelineStore: TimelineStore
    @ObservationIgnored private let sendQueue = OutgoingSendQueue()
    @ObservationIgnored var canSendMessages: () -> Bool = { false }
    @ObservationIgnored var canSendMediaAttachments: () -> Bool = { false }
    @ObservationIgnored var currentGroupEpoch: () -> UInt64? = { nil }
    @ObservationIgnored var isOnline: () -> Bool = { MediaAutoDownloadStore.shared.isOnline }
    @ObservationIgnored var enqueueSubmission: (@escaping @MainActor () async -> Void) -> Task<Void, Never> = {
        operation in Task { @MainActor in await operation() }
    }
    @ObservationIgnored private let draftMediaUploads: DraftMediaPreuploads
    /// Byte progress of file-backed uploads, read by the pending media bubble.
    @ObservationIgnored let uploadProgress: MediaUploadProgressStore
    @ObservationIgnored private let marmotCalls: ComposerMarmotCalls
    /// Client tokens from failed sends whose `localSendStatus` was `nil`, reused
    /// on retry so MDK deduplicates if admission raced with the failure.
    @ObservationIgnored private var reusableClientTokens: [String: String] = [:]
    /// Original draft revisions from failed draft sends, claimed on retry only
    /// while that exact revision is still current in `ConversationDraftStore`.
    @ObservationIgnored private var failedDraftRevisions: [String: MessageDraftRevisionFfi] = [:]
    /// Verified uploaded attachment references from a failed media send, reused
    /// on retry through the unchanged draft revision while their epoch is current.
    @ObservationIgnored private var failedUploadReferences: [String: [MediaDraftAttachment.ID: MediaAttachmentReferenceFfi]] = [:]
    /// Failed sends MDK couldn't say anything about, by row. They keep showing
    /// as sending until it can.
    @ObservationIgnored private var unknownSends: [String: FailedSubmission] = [:]

    init(
        appState: AppState?,
        groupIdHex: String,
        timelineStore: TimelineStore,
        draftMediaUploader: DraftMediaPreuploads.Uploader? = nil,
        marmotCalls: ComposerMarmotCalls = .live
    ) {
        self.appState = appState
        self.groupIdHex = groupIdHex
        self.timelineStore = timelineStore
        self.marmotCalls = marmotCalls
        let uploadProgress = MediaUploadProgressStore()
        self.uploadProgress = uploadProgress
        self.draftMediaUploads = DraftMediaPreuploads(uploader: draftMediaUploader ?? { [weak appState] accountRef, attachment in
            guard let client = try appState?.currentMarmotClient() else { return nil }
            let result: MediaUploadResultFfi
            switch MediaUploadRoute.route(for: [attachment]) {
            case .bytes:
                result = try await client.uploadMedia(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    request: MediaUploadRequestFfi(
                        attachments: [attachment.uploadRequest],
                        caption: nil,
                        send: false,
                        blossomServer: nil
                    )
                )
            case .files:
                // Removing the draft cancels this task, which cancels the control.
                let control = MediaFileTransferControlFfi()
                let progress = uploadProgress.track([attachment], control: control)
                defer { progress.cancel() }
                result = try await MediaFileUploadRunner.run(
                    [attachment],
                    control: control,
                    limit: maxFileMediaCiphertextBytes()
                ) { sources in
                    try await client.uploadMediaFiles(
                        accountRef: accountRef,
                        groupIdHex: groupIdHex,
                        request: MediaFileUploadRequestFfi(
                            attachments: sources,
                            caption: nil,
                            send: false,
                            blossomServer: nil
                        ),
                        control: control
                    )
                }
            }
            return result.attachments.first?.reference
        })
    }

    func reconcileDraftMediaUploads(_ attachments: [MediaDraftAttachment]) {
        let accountRef = appState?.activeAccountRef
        // The draft store copies large ones into the draft as the draft changes.
        let fileBacked = accountRef.flatMap { accountRef in
            appState?.conversationDraftStore.fileBackedAttachmentIDs(accountRef: accountRef, groupIdHex: groupIdHex)
        } ?? []
        // A send without a draft revision uploads everything itself, so an
        // upload started now would be thrown away.
        let preuploaded = MediaDraftProcessor.sendsThroughDraft(attachments, fileBackedIDs: fileBacked) ? attachments : []
        draftMediaUploads.reconcile(preuploaded, accountRef: accountRef)
    }

    func cancelDraftMediaUploads() {
        draftMediaUploads.cancelAll()
    }

    func clearFailedRetryState(rowId: String) {
        reusableClientTokens.removeValue(forKey: rowId)
        failedDraftRevisions.removeValue(forKey: rowId)
        failedUploadReferences.removeValue(forKey: rowId)
        unknownSends.removeValue(forKey: rowId)
    }

    func clearAllFailedRetryState() {
        reusableClientTokens.removeAll()
        failedDraftRevisions.removeAll()
        failedUploadReferences.removeAll()
        unknownSends.removeAll()
    }

    func restoreReplyTarget(messageIdHex: String?, record: AppMessageRecordFfi?) {
        replyingTo = record
        if record == nil {
            restoredReplyTargetMessageIdHex = Hex.normalized32Bytes(messageIdHex)
        }
    }

    /// Re-sends a failed message from its retained optimistic record, and a
    /// media send from the staged bytes its row still holds. Reuses the local
    /// display identity, and when the original draft revision is still
    /// unchanged, claims that revision inside the submission queue so MDK
    /// consumes it atomically and reuses any still-valid uploaded references.
    /// Returns false when the row isn't a retryable failed send.
    @discardableResult
    func retryFailedTransientSend(rowId: String) async -> Bool {
        guard let record = timelineStore.failedTransientRecord(rowId: rowId),
              let retry = FailedSendRetry.payload(
                  record: record,
                  staged: timelineStore.mediaProjections.pending(forRowId: rowId)
              )
        else { return false }
        // Keep the failed row when the device is offline — a retry would fail
        // straight back into the same state and read as the button doing
        // nothing. Say why instead.
        guard isOnline() else {
            appState?.present(.warning(L10n.string("You're offline. Try again once you're connected.")))
            return false
        }
        // A retry usually follows a connectivity change, and relay recovery
        // is otherwise tied to app-foreground activation — pump the account
        // workers first (what foregrounding does), then wait out any runtime
        // warm-up before re-sending into the same failure it just left.
        if let appState, let client = try? appState.currentMarmotClient() {
            try? await client.catchUpAccounts()
        }
        var waited = 0
        while let appState, appState.isRuntimeWarmingUp, waited < 10 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 1
        }
        // The row is the only copy of the user's message — never discard it
        // unless the send below is actually going to run, and re-check the
        // row itself: the awaits above are wide enough for a second retry or
        // a Delete to have consumed it already.
        guard timelineStore.failedTransientRecord(rowId: rowId) != nil else { return false }
        let replyTargetId = ConversationViewModel.replyTargetMessageId(in: record)
        let retryTempId = String(rowId.dropFirst("msg:".count))
        let retryText: String
        let retryAttachments: [MediaDraftAttachment]
        switch retry {
        case .text(let text):
            guard canSendMessages() else {
                appState?.present(.error(L10n.string("Send failed")))
                return false
            }
            retryText = text
            retryAttachments = []
        case .media(let attachments, let caption):
            guard canSendMediaAttachments() else {
                appState?.present(.error(L10n.string("Send failed")))
                return false
            }
            retryText = caption
            retryAttachments = attachments
        }
        let reusableToken = reusableClientTokens[rowId]
        let savedRevision = failedDraftRevisions[rowId]
        guard let staged = stage(
            text: retryText,
            attachments: retryAttachments,
            replyTargetId: replyTargetId,
            retryTempId: retryTempId,
            clientToken: reusableToken
        ) else {
            appState?.present(.error(L10n.string("Send failed")))
            return false
        }
        reusableClientTokens.removeValue(forKey: rowId)
        failedDraftRevisions.removeValue(forKey: rowId)
        await enqueueSubmission { [weak self] in
            guard let self else { return }
            let draftRevision: MessageDraftRevisionFfi?
            if let savedRevision {
                draftRevision = await self.appState?.conversationDraftStore.prepareRetryIfUnchanged(
                    revision: savedRevision, accountRef: staged.accountRef, groupIdHex: self.groupIdHex
                )
            } else {
                draftRevision = nil
            }
            await self.submit(staged, draftRevision: draftRevision) { [weak appState = self.appState, groupIdHex = self.groupIdHex] accepted in
                guard draftRevision != nil else { return }
                await appState?.conversationDraftStore.finishSend(
                    accountRef: staged.accountRef, groupIdHex: groupIdHex, accepted: accepted
                )
            }
        }.value
        return true
    }

    /// Parks the message in the timeline synchronously, at the Send tap. No
    /// await runs before the bubble exists, so draft persistence, markdown
    /// parsing and MDK are all off the path to first paint. The submitted text,
    /// reply target and attachments are captured here, so later composer edits
    /// cannot change what publishes.
    func stage(
        text: String,
        attachments: [MediaDraftAttachment] = [],
        replyTargetId overrideReplyTargetId: String? = nil,
        retryTempId: String? = nil,
        clientToken overrideClientToken: String? = nil,
        reportsSizeRejection: Bool = false
    ) -> StagedOutgoingSend? {
        guard let appState, let accountRef = appState.activeAccountRef else { return nil }
        let outgoing = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Defense-in-depth: callers reject oversized text before staging; never
        // publish a shortened copy of it (#54, #1276).
        guard OutgoingSendSizePolicy.admitsText(outgoing) else { return nil }
        if attachments.isEmpty {
            guard !outgoing.isEmpty, canSendMessages() else { return nil }
        } else {
            guard canSendMediaAttachments() else { return nil }
        }

        let clientToken = overrideClientToken ?? UUID().uuidString
        let tempId = retryTempId ?? clientToken
        let rowID = "msg:\(tempId)"
        // Media replies keep their target: the draft carries it and MDK tags the
        // sent media message, so the bubble shows the reply from the first frame.
        // A retry re-sends the failed record's own target, never the composer's.
        let isRetry = retryTempId != nil
        let replyTargetId = Self.stagedReplyTarget(
            override: overrideReplyTargetId,
            composer: replyTargetMessageId(),
            isRetry: isRetry
        )
        let now = UInt64(Date().timeIntervalSince1970)
        // A reply is a kind-9 with `e` + `q` tags pointing at the parent; a plain
        // message is a bare kind-9.
        let optimisticTags = Self.replyTags(to: replyTargetId).map { MessageTagFfi(values: $0) }
        // Staged with no parsed tokens: `displayBlocks` returns nil for an empty
        // document and the bubble renders its plain-text path until the
        // off-MainActor parse upgrades the row (#226 kept the parse off the UI
        // thread; this also keeps it off the path to first paint).
        let record = AppMessageRecordFfi(
            messageIdHex: "",
            direction: "sent",
            groupIdHex: groupIdHex,
            sender: appState.activeAccount?.accountIdHex ?? "",
            plaintext: outgoing,
            contentTokens: .emptyDocument,
            kind: MessageSemantics.kindChat,
            tags: optimisticTags,
            recordedAt: now,
            receivedAt: now
        )
        // Measured from the tap, so tap-to-draft-ready is inside the window.
        timelineStore.beginMessageVisibility(rowID: rowID, operation: .outboundMessageVisible)
        if !attachments.isEmpty {
            timelineStore.mediaProjections.setPending(attachments.map(\.displayItem), forRowId: rowID)
        }
        timelineStore.applyPendingOutgoingMessage(tempId: tempId, record: record, clientToken: clientToken)
        if !isRetry {
            replyingTo = nil
        }

        let contentTokens = Task { @MainActor [weak timelineStore] () -> MarkdownDocumentFfi in
            guard !outgoing.isEmpty else { return .emptyDocument }
            let parsed = await appState.parseMarkdown(text: outgoing)
            timelineStore?.upgradePendingOutgoingTokens(tempId: tempId, contentTokens: parsed)
            return parsed
        }
        let preparedUploads: [DraftMediaUpload?]
        if isRetry, let retained = failedUploadReferences.removeValue(forKey: rowID) {
            preparedUploads = attachments.map { attachment in
                guard let reference = retained[attachment.id] else { return nil }
                return DraftMediaUpload { reference }
            }
        } else {
            preparedUploads = draftMediaUploads.take(attachments, accountRef: accountRef)
        }
        return StagedOutgoingSend(
            tempId: tempId,
            clientToken: clientToken,
            accountRef: accountRef,
            lifetime: timelineStore.outgoingLifetime,
            replyTargetId: replyTargetId,
            text: outgoing,
            attachments: attachments,
            // Captured before the upload round-trip: a wipe completing while the
            // send is in flight must invalidate the post-upload cache store.
            uploadEpoch: MessageMediaCache.currentProducerEpoch(),
            reportsSizeRejection: reportsSizeRejection,
            contentTokens: contentTokens,
            preparedUploads: preparedUploads
        )
    }

    /// Admits staged sends in tap order; MDK owns publication after acceptance.
    @discardableResult
    func submit(
        _ staged: StagedOutgoingSend,
        draftRevision: MessageDraftRevisionFfi? = nil,
        completion: (@MainActor (Bool) async -> Void)? = nil
    ) async -> OutgoingSendSizeRejection? {
        guard let appState else { await completion?(false); return nil }
        if staged.attachments.isEmpty {
            return await submitText(staged, appState: appState, draftRevision: draftRevision, completion: completion)
        }
        return await submitMedia(staged, appState: appState, draftRevision: draftRevision, completion: completion)
    }

    /// Stage-and-submit for sends with no draft revision behind them (Giphy,
    /// shared location).
    func send(_ text: String, draftRevision: MessageDraftRevisionFfi? = nil,
              completion: (@MainActor (Bool) async -> Void)? = nil) async {
        guard let staged = stage(text: text) else {
            await completion?(false)
            return
        }
        await submit(staged, draftRevision: draftRevision, completion: completion)
    }

    private func settleRejectedSubmission(
        _ staged: StagedOutgoingSend,
        appState: AppState,
        error: Error,
        phase: OutgoingSendPhase
    ) -> OutgoingSendSizeRejection? {
        timelineStore.markFailed(tempId: staged.tempId)
        // A cancelled upload admitted nothing; the failed bubble keeps the message.
        if MediaFileUploadErrorMapping.isCancellation(error) { return nil }
        if staged.reportsSizeRejection,
           let rejection = OutgoingSendSizePolicy.rejection(for: error, phase: phase) {
            Haptics.error()
            return rejection
        }
        if case MarmotKitError.GroupDisbanding = error {
            Haptics.warning()
            appState.present(.warning(UserFacingError.message(for: error)))
            return nil
        }
        Haptics.error()
        appState.present(UserFacingError.toast(title: L10n.string("Send failed"), error: error))
        return nil
    }

    private func submitText(
        _ staged: StagedOutgoingSend,
        appState: AppState,
        draftRevision: MessageDraftRevisionFfi?,
        completion: (@MainActor (Bool) async -> Void)?
    ) async -> OutgoingSendSizeRejection? {
        await sendQueue.enqueue { [self] () -> OutgoingSendSizeRejection? in
            // host_message_send: the send task itself, from dequeue; queue wait excluded.
            let sendTask = appState.productAnalytics.beginTiming()
            var sendOutcome = HostPerformanceOutcomeFfi.cancelled
            defer { appState.productAnalytics.recordStage(.messageSend, since: sendTask, outcome: sendOutcome) }
            guard timelineStore.outgoingLifetime == staged.lifetime,
                  appState.activeAccountRef == staged.accountRef else {
                await completion?(false)
                return nil
            }
            _ = await staged.contentTokens.value
            guard timelineStore.outgoingLifetime == staged.lifetime,
                  appState.activeAccountRef == staged.accountRef else {
                await completion?(false)
                return nil
            }
            let submission = appState.productAnalytics.beginTiming()
            weak let runtime = appState.client
            do {
                timelineStore.markLocalSendSubmitted(tempId: staged.tempId)
                let summary = try await sendText(
                    appState: appState,
                    accountRef: staged.accountRef,
                    replyTargetId: staged.replyTargetId,
                    text: staged.text,
                    draftRevision: draftRevision,
                    clientToken: staged.clientToken
                )
                appState.productAnalytics.recordTiming(.sendSubmission, since: submission)
                sendOutcome = .success
                await completion?(true)
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else { return nil }
                clearFailedRetryState(rowId: "msg:\(staged.tempId)")
                timelineStore.acceptLocalSend(
                    tempId: staged.tempId,
                    clientToken: summary.clientToken,
                    messageIdHex: summary.messageIdHex
                )
            } catch {
                appState.productAnalytics.recordTiming(.sendSubmission, since: submission, outcome: .failure)
                sendOutcome = .failure
                let failure = FailedSubmission(staged: staged, error: error, runtime: runtime)
                let outcome = await recoverSubmission(failure, appState: appState)
                // Refresh the selected revision after uncertain admission before releasing draft writes.
                await completion?(outcome.mayBeAdmitted)
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else { return nil }
                keepDraftRevision(draftRevision, for: failure, outcome: outcome, appState: appState)
                guard settle(failure, outcome: outcome) else { return nil }
                return settleRejectedSubmission(staged, appState: appState, error: error, phase: .admission)
            }
            return nil
        }.value
    }

    private func sendText(
        appState: AppState,
        accountRef: String,
        replyTargetId: String?,
        text: String,
        draftRevision: MessageDraftRevisionFfi?,
        clientToken: String
    ) async throws -> LocalSendAcceptanceFfi {
        if let draftRevision {
            return try await marmotCalls.sendDraft(appState, accountRef, draftRevision, [], clientToken)
        }
        if let replyTargetId {
            return try await marmotCalls.reply(appState, accountRef, groupIdHex, replyTargetId, text, clientToken)
        }
        return try await marmotCalls.sendText(appState, accountRef, groupIdHex, text, clientToken)
    }

    func sendMedia(_ attachments: [MediaDraftAttachment], caption: String,
                   draftRevision: MessageDraftRevisionFfi? = nil,
                   completion: (@MainActor (Bool) async -> Void)? = nil) async {
        guard let staged = stage(text: caption, attachments: attachments) else {
            await completion?(false)
            return
        }
        await submit(staged, draftRevision: draftRevision, completion: completion)
    }

    private func submitMedia(
        _ staged: StagedOutgoingSend,
        appState: AppState,
        draftRevision: MessageDraftRevisionFfi?,
        completion: (@MainActor (Bool) async -> Void)?
    ) async -> OutgoingSendSizeRejection? {
        await sendQueue.enqueue { [self] () -> OutgoingSendSizeRejection? in
            // host_message_send: the send task itself, from dequeue; queue wait excluded.
            let sendTask = appState.productAnalytics.beginTiming()
            var sendOutcome = HostPerformanceOutcomeFfi.cancelled
            defer { appState.productAnalytics.recordStage(.messageSend, since: sendTask, outcome: sendOutcome) }
            guard timelineStore.outgoingLifetime == staged.lifetime,
                  appState.activeAccountRef == staged.accountRef else {
                staged.cancelPreparedUploads()
                await completion?(false)
                return nil
            }
            if draftRevision == nil {
                staged.cancelPreparedUploads()
            }
            _ = await staged.contentTokens.value
            let submission = appState.productAnalytics.beginTiming()
            weak var runtime = appState.client
            var phase = OutgoingSendPhase.admission
            var retainedReferences: [MediaDraftAttachment.ID: MediaAttachmentReferenceFfi] = [:]
            do {
                // MDK may project its retained row before admission returns.
                timelineStore.markLocalSendSubmitted(tempId: staged.tempId)
                let prepared: [MediaAttachmentReferenceFfi?]
                if draftRevision == nil {
                    prepared = staged.attachments.map { _ in nil }
                } else {
                    prepared = await preparedReferences(for: staged)
                    for (attachment, reference) in zip(staged.attachments, prepared) {
                        if let reference { retainedReferences[attachment.id] = reference }
                    }
                }
                let missing = zip(staged.attachments, prepared).filter { $0.1 == nil }.map(\.0)
                var submitted: MediaUploadSubmissionFfi?
                if !missing.isEmpty {
                    phase = .upload(candidates: missing)
                    submitted = try await uploadWithClientToken(
                        missing,
                        appState: appState,
                        staged: staged,
                        send: draftRevision == nil
                    )
                    phase = .admission
                }
                let resolved = DraftMediaPreuploadResolution.merged(
                    staged.attachments,
                    prepared: prepared,
                    uploaded: submitted?.upload.attachments.map(\.reference) ?? []
                )
                let verifiedAttachments = await MediaUploadIntegrity.verifiedAttachments(
                    plaintexts: resolved.attachments.map(\.data),
                    references: resolved.references
                )
                let references = verifiedAttachments.map(\.reference)
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else {
                    appState.productAnalytics.recordTiming(.sendSubmission, since: submission, outcome: .cancelled)
                    await completion?(false)
                    return nil
                }
                retainedReferences.removeAll()
                for verified in verifiedAttachments {
                    let attachment = resolved.attachments[verified.index]
                    retainedReferences[attachment.id] = verified.reference
                    timelineStore.mediaProjections.retainOwnSend(
                        attachment.displayItem,
                        plaintextSha256: verified.reference.plaintextSha256
                    )
                }
                let sent: LocalSendAcceptanceFfi?
                if let draftRevision {
                    // The uploads may have outlived the runtime they began in.
                    runtime = appState.client
                    sent = try await marmotCalls.sendDraft(
                        appState, staged.accountRef, draftRevision, references, staged.clientToken
                    )
                } else {
                    // The upload admits the message when `send` is set.
                    sent = submitted?.acceptance
                }
                appState.productAnalytics.recordTiming(.sendSubmission, since: submission)
                sendOutcome = .success
                await completion?(true)
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else { return nil }
                clearFailedRetryState(rowId: "msg:\(staged.tempId)")
                for attachment in verifiedAttachments where attachment.matchesLocalPlaintext {
                    await MessageMediaCache.store(
                        attachment.data,
                        for: attachment.reference,
                        producerGeneration: staged.uploadEpoch
                    )
                }
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else { return nil }
                if let sent {
                    timelineStore.acceptLocalSend(
                        tempId: staged.tempId,
                        clientToken: sent.clientToken,
                        messageIdHex: sent.messageIdHex
                    )
                    let id = sent.messageIdHex
                    if !id.isEmpty,
                       timelineStore.replaceMediaReferences(references, forMessageId: id) {
                        timelineStore.noteProjectionChanged()
                    }
                } else {
                    timelineStore.markSendCompletionUnknown(tempId: staged.tempId)
                }
            } catch {
                appState.productAnalytics.recordTiming(.sendSubmission, since: submission, outcome: .failure)
                sendOutcome = .failure
                let failure = FailedSubmission(staged: staged, error: error, runtime: runtime)
                let outcome = await recoverSubmission(failure, appState: appState)
                // Refresh the selected revision after uncertain admission before releasing draft writes.
                await completion?(outcome.mayBeAdmitted)
                guard timelineStore.outgoingLifetime == staged.lifetime,
                      appState.activeAccountRef == staged.accountRef else { return nil }
                keepDraftRevision(draftRevision, for: failure, outcome: outcome, appState: appState)
                if outcome != .accepted, !retainedReferences.isEmpty, Self.retainsUploadedReferences(after: error) {
                    failedUploadReferences["msg:\(staged.tempId)"] = retainedReferences
                }
                guard settle(failure, outcome: outcome) else { return nil }
                return settleRejectedSubmission(staged, appState: appState, error: error, phase: phase)
            }
            return nil
        }.value
    }

    /// The `e` + `q` pair MDK puts on a reply, for the optimistic row and for
    /// a media upload that sends itself.
    nonisolated static func replyTags(to targetMessageId: String?) -> [[String]] {
        guard let targetMessageId else { return [] }
        return [
            [MessageSemantics.eventRefTag, targetMessageId],
            [MessageSemantics.quoteRefTag, targetMessageId],
        ]
    }

    private func uploadWithClientToken(
        _ attachments: [MediaDraftAttachment],
        appState: AppState,
        staged: StagedOutgoingSend,
        send: Bool
    ) async throws -> MediaUploadSubmissionFfi {
        let accountRef = staged.accountRef
        let groupIdHex = groupIdHex
        let caption = staged.text.isEmpty ? nil : staged.text
        let clientToken = staged.clientToken
        // A draft send takes its reply from the draft; an upload that sends
        // itself carries it as tags, which MDK keeps since 0.16.0.
        let messageTags = send ? Self.replyTags(to: staged.replyTargetId) : []
        switch MediaUploadRoute.route(for: attachments) {
        case .bytes:
            return try await marmotCalls.uploadMedia(
                appState,
                accountRef,
                groupIdHex,
                MediaUploadRequestFfi(
                    attachments: attachments.map(\.uploadRequest),
                    caption: caption,
                    send: send,
                    blossomServer: nil,
                    messageTags: messageTags
                ),
                clientToken
            )
        case .files:
            let client = try appState.currentMarmotClient()
            let control = MediaFileTransferControlFfi()
            let progress = uploadProgress.track(attachments, control: control)
            defer { progress.cancel() }
            return try await MediaFileUploadRunner.run(
                attachments,
                control: control,
                limit: maxFileMediaCiphertextBytes()
            ) { sources in
                try await client.uploadFilesWithClientToken(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    request: MediaFileUploadRequestFfi(
                        attachments: sources,
                        caption: caption,
                        send: send,
                        blossomServer: nil,
                        messageTags: messageTags
                    ),
                    control: control,
                    clientToken: clientToken
                )
            }
        }
    }

    private func preparedReferences(for staged: StagedOutgoingSend) async -> [MediaAttachmentReferenceFfi?] {
        var references: [MediaAttachmentReferenceFfi?] = []
        for upload in staged.preparedUploads {
            let reference = await upload?.value
            references.append(DraftMediaPreuploadResolution.reusable(reference, currentEpoch: currentGroupEpoch()))
        }
        return references
    }

    /// A send that ended in an error, and the runtime it was given to.
    private final class FailedSubmission {
        let staged: StagedOutgoingSend
        let error: Error
        private(set) weak var runtime: MarmotClient?

        init(staged: StagedOutgoingSend, error: Error, runtime: MarmotClient?) {
            self.staged = staged
            self.error = error
            self.runtime = runtime
        }
    }

    private enum RecoveryOutcome {
        /// MDK has the send, and its row follows MDK from now on.
        case accepted
        /// MDK couldn't say, or may still take it.
        case unknown
        case rejected
        case missingStatus

        var mayBeAdmitted: Bool { self == .accepted || self == .unknown }
    }

    private func recoverSubmission(_ failure: FailedSubmission, appState: AppState) async -> RecoveryOutcome {
        let staged = failure.staged
        do {
            let (status, runtime) = try await sendStatus(of: staged, appState: appState)
            guard timelineStore.outgoingLifetime == staged.lifetime,
                  appState.activeAccountRef == staged.accountRef else { return .unknown }
            switch status {
            case .queued(let messageIdHex), .engineOwned(let messageIdHex):
                timelineStore.acceptLocalSend(
                    tempId: staged.tempId,
                    clientToken: staged.clientToken,
                    messageIdHex: messageIdHex
                )
                return .accepted
            case .completed(let summary):
                timelineStore.acceptLocalSend(
                    tempId: staged.tempId,
                    clientToken: staged.clientToken,
                    messageIdHex: summary.messageIds.first ?? ""
                )
                return .accepted
            case .rejected, .refusedNewMembers:
                return .rejected
            case nil:
                // An abandoned call may still reach MDK while its runtime runs.
                let mayStillRun = runtime === failure.runtime
                    && MediaSubmissionRecovery.isAmbiguousWithoutStatus(failure.error)
                return mayStillRun ? .unknown : .missingStatus
            }
        } catch {
            // A failed status read is not evidence that admission failed.
            return .unknown
        }
    }

    /// Lets Retry consume the saved draft, unless it has changed since. After an
    /// uncertain admission the store has read the draft again.
    private func keepDraftRevision(
        _ draftRevision: MessageDraftRevisionFfi?, for failure: FailedSubmission,
        outcome: RecoveryOutcome, appState: AppState
    ) {
        guard let draftRevision, outcome != .accepted, Self.retainsDraftRevision(after: failure.error) else { return }
        failedDraftRevisions["msg:\(failure.staged.tempId)"] = outcome == .unknown
            ? appState.conversationDraftStore.savedRevision(
                accountRef: failure.staged.accountRef, groupIdHex: groupIdHex)
            : draftRevision
    }

    /// Keeps what the next step for a failed send needs. Returns whether it is
    /// known not to have been sent.
    private func settle(_ failure: FailedSubmission, outcome: RecoveryOutcome) -> Bool {
        let rowID = "msg:\(failure.staged.tempId)"
        unknownSends[rowID] = nil
        switch outcome {
        case .accepted:
            return false
        case .unknown:
            timelineStore.markSendCompletionUnknown(tempId: failure.staged.tempId)
            unknownSends[rowID] = failure
            return false
        case .rejected:
            return true
        case .missingStatus:
            reusableClientTokens[rowID] = failure.staged.clientToken
            return true
        }
    }

    /// Asks MDK again about sends it couldn't say anything about. Sends nothing:
    /// one it doesn't know becomes Not delivered, and Retry reuses its token.
    func settleUnknownSends() async {
        guard let appState else { return }
        for (rowID, failure) in unknownSends {
            let outcome = await recoverSubmission(failure, appState: appState)
            guard unknownSends[rowID] === failure,
                  timelineStore.outgoingLifetime == failure.staged.lifetime,
                  appState.activeAccountRef == failure.staged.accountRef else { continue }
            if settle(failure, outcome: outcome) {
                timelineStore.markFailed(tempId: failure.staged.tempId)
            } else if outcome == .accepted {
                clearFailedRetryState(rowId: rowID)
            }
        }
    }

    /// Whether MDK admitted a send. Leaving the app closes the runtime under
    /// the send or under this read, and then only the next one can answer.
    private func sendStatus(
        of staged: StagedOutgoingSend, appState: AppState
    ) async throws -> (status: LocalSendStatusFfi?, runtime: MarmotClient?) {
        let lifecycle = appState.runtimeLifecycle
        while true {
            await lifecycle.waitForBackgroundSuspensionToEnd()
            let generation = lifecycle.runtimeGeneration
            let runtime = appState.client
            do {
                let status = try await marmotCalls.localSendStatus(
                    appState, staged.accountRef, groupIdHex, staged.clientToken)
                return (status, runtime)
            } catch {
                await lifecycle.waitForBackgroundSuspensionToEnd()
                guard lifecycle.runtimeGeneration != generation else { throw error }
            }
        }
    }

    nonisolated static func retainsDraftRevision(after error: Error) -> Bool {
        (error as? MarmotKitError) != .MessageDraftRevisionConflict
    }

    nonisolated static func retainsUploadedReferences(after error: Error) -> Bool {
        switch error as? MarmotKitError {
        case .MediaReferenceStaleEpoch?, .InvalidMediaReference?:
            return false
        default:
            return true
        }
    }

    nonisolated static func stagedReplyTarget(override: String?, composer: String?, isRetry: Bool) -> String? {
        isRetry ? override : (override ?? composer)
    }

    private func replyTargetMessageId() -> String? {
        replyTargetMessageIdHex
    }
}
