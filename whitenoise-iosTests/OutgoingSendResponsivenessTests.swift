import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// Tap-to-bubble behaviour for outgoing messages: the local row is rendered
/// before draft persistence and MDK, and is reconciled with MDK's authoritative
/// row without duplicating, dropping or reordering it.
@MainActor
struct OutgoingSendResponsivenessTests {

    // MARK: - Follow-latest command suppression

    @Test func stayingOnTheLiveTailNeedsNoReturnToLatestCommand() {
        #expect(!ConversationLatestIntent.needsLatestCommand(
            hasWindow: true, intent: .followingLatest, hasMoreAfter: false,
            pendingAnchorIntent: nil, navigationFailed: false))
    }

    @Test func anythingOffTheLiveTailStillIssuesReturnToLatest() {
        // Scrolled into history.
        #expect(ConversationLatestIntent.needsLatestCommand(
            hasWindow: true, intent: .history("anchor"), hasMoreAfter: false,
            pendingAnchorIntent: nil, navigationFailed: false))
        // Newer messages sit outside the loaded window.
        #expect(ConversationLatestIntent.needsLatestCommand(
            hasWindow: true, intent: .followingLatest, hasMoreAfter: true,
            pendingAnchorIntent: nil, navigationFailed: false))
        // An anchor command is still queued.
        #expect(ConversationLatestIntent.needsLatestCommand(
            hasWindow: true, intent: .followingLatest, hasMoreAfter: false,
            pendingAnchorIntent: "anchor", navigationFailed: false))
        // A previous latest/jump failed, so the intent is not in force.
        #expect(ConversationLatestIntent.needsLatestCommand(
            hasWindow: true, intent: .followingLatest, hasMoreAfter: false,
            pendingAnchorIntent: nil, navigationFailed: true))
        // No window open yet: the intent still has to be issued.
        #expect(ConversationLatestIntent.needsLatestCommand(
            hasWindow: false, intent: .followingLatest, hasMoreAfter: false,
            pendingAnchorIntent: nil, navigationFailed: false))
    }

    @Test func aSendOnTheLiveTailDoesNotDependOnAFollowLatestCommand() throws {
        let harness = SendHarness()
        harness.installWindow([])
        // No conversation window is installed in this harness, so a follow-latest
        // request would be issued rather than skipped — the bubble must be up
        // before it is asked for either way.
        let staged = try #require(harness.composer.stage(text: "on the tail"))
        harness.viewModel.followConversationLatest()

        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
        #expect(harness.statuses == [.sending])
    }

    // MARK: - Staging

    @Test func sendTapParksItsBubbleBeforeAnyAwait() throws {
        let harness = SendHarness()
        harness.installWindow([])

        let staged = try #require(harness.composer.stage(text: "  hello  "))

        // No await ran between the tap and this assertion.
        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
        #expect(harness.store.localSendPhase(rowID: "msg:\(staged.tempId)") == .pending)
        #expect(harness.plaintexts == ["hello"])
    }

    @Test func aBlockedDraftSaveStillShowsTheBubbleAndSettlesItAsFailed() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let gate = TestLatch()

        let staged = try #require(harness.composer.stage(text: "waiting on the draft store"))
        #expect(harness.rowIDs.count == 1)

        let submission = Task { @MainActor in
            try await gate.wait()
            harness.viewModel.failStagedSend(staged)
        }
        // The bubble is up while the "draft save" is still blocked.
        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
        #expect(harness.statuses == [.sending])
        gate.signal()
        try await submission.value
        #expect(harness.statuses == [.failed])
        #expect(harness.store.failedTransientRecord(rowId: "msg:\(staged.tempId)") != nil)
        #expect(harness.viewModel.error == nil)
    }

    @Test func aBlockedPublicationKeepsTheBubbleVisible() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let gate = TestLatch()
        harness.marmot.sendText = { _, _, _, token in
            try await gate.wait()
            return accepted("a", token: token)
        }

        let send = Task { @MainActor in await harness.composer.send("still publishing") }
        await Task.yield()
        #expect(harness.rowIDs.count == 1)
        #expect(harness.statuses == [.sending])
        gate.signal()
        await send.value
        #expect(harness.rowIDs.count == 1)
    }

    // MARK: - Reconciliation

    @Test func aProjectionArrivingBeforeTheSendResponseReusesTheSameRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let gate = TestLatch()
        harness.marmot.sendText = { _, _, _, token in
            // MDK commits its pending row before this call returns.
            harness.installWindow([harness.ownRecord(id: hexId(1), text: "hi", timelineAt: 10, delivered: false, token: token)])
            try await gate.wait()
            return accepted(hexId(1), token: token)
        }

        let send = Task { @MainActor in await harness.composer.send("hi") }
        try await eventually { harness.store.protocolID(forDisplayID: harness.rowIDs.first ?? "") != nil }
        let rowID = try #require(harness.rowIDs.first)
        #expect(harness.rowIDs == [rowID])
        #expect(harness.store.protocolID(forDisplayID: rowID) == hexId(1))
        #expect(harness.statuses == [.sending])

        gate.signal()
        await send.value
        #expect(harness.rowIDs == [rowID])
        harness.installWindow([harness.ownRecord(id: hexId(1), text: "hi", timelineAt: 10, delivered: true, token: String(rowID.dropFirst(4)))])
        #expect(harness.rowIDs == [rowID])
        #expect(harness.statuses == [.sent])
    }

    @Test func aProjectionArrivingAfterAcceptanceReusesTheSameRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in accepted(hexId(2), token: token) }
        let staged = try #require(harness.composer.stage(text: "hi"))
        await harness.composer.submit(staged)
        let rowID = try #require(harness.rowIDs.first)
        #expect(harness.store.protocolID(forDisplayID: rowID) == nil)
        #expect(harness.statuses == [.sending])
        harness.installWindow([harness.ownRecord(id: hexId(2), text: "hi", timelineAt: 11,
            delivered: true, token: staged.clientToken)])
        #expect(harness.rowIDs == [rowID])
        #expect(harness.statuses == [.sent])
    }

    @Test func aTokenlessProjectionArrivingAfterAcceptanceReusesTheSameRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in accepted(hexId(20), token: token) }
        let staged = try #require(harness.composer.stage(text: "hi"))
        await harness.composer.submit(staged)
        let rowID = try #require(harness.rowIDs.first)

        // Even if MDK emits the durable row without `clientToken`, acceptance
        // already bound the optimistic row to `hexId(20)`.
        harness.installWindow([harness.ownRecord(id: hexId(20), text: "hi", timelineAt: 12, delivered: true, token: nil)])
        #expect(harness.rowIDs == [rowID])
        #expect(harness.store.protocolID(forDisplayID: rowID) == hexId(20))
        #expect(harness.statuses == [.sent])
    }

    @Test func aTokenlessProjectionArrivingBeforeAcceptanceCollapsesIntoTheSameRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let gate = TestLatch()
        harness.marmot.sendText = { _, _, _, token in
            // Durable row arrives without `clientToken` before the send RPC returns.
            harness.installWindow([harness.ownRecord(id: hexId(21), text: "hi", timelineAt: 13, delivered: true, token: nil)])
            try await gate.wait()
            return accepted(hexId(21), token: token)
        }

        let staged = try #require(harness.composer.stage(text: "hi"))
        let send = Task { @MainActor in await harness.composer.submit(staged) }
        try await eventually { harness.rowIDs.count == 2 }
        gate.signal()
        await send.value

        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
        #expect(harness.store.protocolID(forDisplayID: "msg:\(staged.tempId)") == hexId(21))
        #expect(harness.statuses == [.sent])
    }

    @Test func recoveredSendBindsOptimisticRowByMessageIdWhenDurableRecordHasNoClientToken() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, _ in
            throw MarmotKitError.Runtime(details: "connection dropped after commit")
        }
        harness.marmot.localSendStatus = { _, _, _ in .queued(messageIdHex: hexId(24)) }

        let staged = try #require(harness.composer.stage(text: "recovered"))
        let rowID = "msg:\(staged.tempId)"
        await harness.composer.submit(staged)

        harness.installWindow([harness.ownRecord(id: hexId(24), text: "recovered", timelineAt: 14, delivered: true, token: nil)])
        #expect(harness.rowIDs == [rowID])
        #expect(harness.store.protocolID(forDisplayID: rowID) == hexId(24))
        #expect(harness.statuses == [.sent])
    }

    @Test func retryingAFailedSendReusesItsClientTokenWhenStatusWasMissing() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        var tokens: [String] = []
        var shouldFail = true
        harness.marmot.localSendStatus = { _, _, _ in nil }
        harness.marmot.sendText = { _, _, _, token in
            tokens.append(token)
            if shouldFail {
                throw MarmotKitError.Runtime(details: "relay disconnected")
            }
            return accepted(hexId(22), token: token)
        }

        let staged = try #require(harness.composer.stage(text: "retry me"))
        await harness.composer.submit(staged)
        #expect(harness.statuses == [.failed])
        #expect(tokens == [staged.clientToken])

        shouldFail = false
        let retried = await harness.composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)")
        #expect(retried)
        #expect(tokens == [staged.clientToken, staged.clientToken])
    }

    @Test func aSendWhoseStatusCouldNotBeReadIsSettledByALaterRead() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        var tokens: [String] = []
        harness.marmot.sendText = { _, _, _, token in
            tokens.append(token)
            throw MarmotKitError.Runtime(details: "relay disconnected")
        }
        harness.marmot.localSendStatus = { _, _, _ in throw MarmotKitError.Runtime(details: "database is locked") }
        let staged = try #require(harness.composer.stage(text: "unsettled"))
        await harness.composer.submit(staged)
        #expect(harness.statuses == [.sending])

        // MDK never took it.
        harness.marmot.localSendStatus = { _, _, _ in nil }
        await harness.composer.settleUnknownSends()
        #expect(harness.statuses == [.failed])

        harness.marmot.sendText = { _, _, _, token in
            tokens.append(token)
            return accepted(hexId(25), token: token)
        }
        #expect(await harness.composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)"))
        #expect(tokens == [staged.clientToken, staged.clientToken])
    }

    @Test func aSendMDKTookIsNeverMarkedNotDelivered() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, _ in throw MarmotKitError.Runtime(details: "relay disconnected") }
        harness.marmot.localSendStatus = { _, _, _ in throw MarmotKitError.Runtime(details: "database is locked") }
        let staged = try #require(harness.composer.stage(text: "taken"))
        await harness.composer.submit(staged)

        harness.marmot.localSendStatus = { _, _, _ in .queued(messageIdHex: hexId(26)) }
        await harness.composer.settleUnknownSends()
        // It is settled, so MDK isn't asked again.
        harness.marmot.localSendStatus = { _, _, _ in Issue.record("asked again"); return nil }
        await harness.composer.settleUnknownSends()
        #expect(harness.statuses == [.sending])

        harness.installWindow([harness.ownRecord(id: hexId(26), text: "taken", timelineAt: 14, delivered: true)])
        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
        #expect(harness.statuses == [.sent])
    }

    /// The chat's own `error` is for one that couldn't load, and is shown only
    /// while the timeline is empty.
    @Test func retryingOfflineSaysSoAndKeepsTheMessage() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, _ in throw MarmotKitError.Runtime(details: "relay disconnected") }
        let staged = try #require(harness.composer.stage(text: "keep me"))
        await harness.composer.submit(staged)
        #expect(harness.viewModel.error == nil)

        harness.composer.isOnline = { false }
        let retried = await harness.composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)")
        #expect(!retried)
        #expect(harness.statuses == [.failed])
        #expect(harness.appState.activeToast?.title == L10n.string("You're offline. Try again once you're connected."))
        #expect(harness.viewModel.error == nil)
    }

    @Test func anOversizedFirstMessageLeavesAnEmptyChatEmpty() throws {
        let harness = SendHarness()
        harness.installWindow([])
        let staged = try #require(harness.composer.stage(text: "too long"))

        harness.viewModel.settleSizeRejectedSend(staged, rejection: .text, restoredToComposer: true)

        #expect(harness.rowIDs.isEmpty)
        #expect(harness.appState.activeToast != nil)
        #expect(harness.viewModel.error == nil)
    }

    @Test func retryingARejectedSendMintsAFreshClientToken() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        var tokens: [String] = []
        var shouldFail = true
        harness.marmot.localSendStatus = { _, _, _ in .rejected }
        harness.marmot.sendText = { _, _, _, token in
            tokens.append(token)
            if shouldFail {
                throw MarmotKitError.Runtime(details: "rejected")
            }
            return accepted(hexId(23), token: token)
        }

        let staged = try #require(harness.composer.stage(text: "rejected once"))
        await harness.composer.submit(staged)
        #expect(harness.store.failedTransientRecord(rowId: "msg:\(staged.tempId)") != nil)

        shouldFail = false
        let retried = await harness.composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)")
        #expect(retried)
        #expect(tokens.count == 2)
        #expect(tokens[0] == staged.clientToken)
        #expect(tokens[1] != staged.clientToken)
    }

    /// The text overtakes the photo, so its bubble is in its place from the start.
    @Test func aTextIsShownAboveAPhotoThatIsStillUploading() throws {
        let harness = SendHarness()
        harness.installWindow([])
        let file = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([1, 2, 3]), dim: nil)
        let photo = try #require(harness.composer.stage(text: "", attachments: [file]))
        let text = try #require(harness.composer.stage(text: "look"))
        let order = ["msg:\(text.tempId)", "msg:\(photo.tempId)"]
        #expect(harness.rowIDs == order)

        harness.store.markLocalSendSubmitted(tempId: text.tempId)
        harness.installWindow([
            harness.ownRecord(id: hexId(6), text: "look", timelineAt: 20, delivered: false, token: text.clientToken),
        ])
        #expect(harness.rowIDs == order)
    }

    @Test func identicalBackToBackSendsProduceOneRowEach() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in accepted("unused", token: token) }

        let first = try #require(harness.composer.stage(text: "same"))
        let second = try #require(harness.composer.stage(text: "same"))
        harness.store.markLocalSendSubmitted(tempId: first.tempId)
        harness.store.markLocalSendSubmitted(tempId: second.tempId)

        harness.installWindow([
            harness.ownRecord(id: hexId(3), text: "same", timelineAt: 20, delivered: false, token: first.clientToken),
            harness.ownRecord(id: hexId(4), text: "same", timelineAt: 21, delivered: false, token: second.clientToken),
        ])

        #expect(harness.rowIDs == ["msg:\(first.tempId)", "msg:\(second.tempId)"])
        #expect(harness.store.protocolID(forDisplayID: "msg:\(first.tempId)") == hexId(3))
        #expect(harness.store.protocolID(forDisplayID: "msg:\(second.tempId)") == hexId(4))
    }

    @Test func exactTokensDisambiguateIdenticalSendsInReverseOrder() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let first = try #require(harness.composer.stage(text: "same"))
        let second = try #require(harness.composer.stage(text: "same"))
        harness.store.markLocalSendSubmitted(tempId: first.tempId)
        harness.store.markLocalSendSubmitted(tempId: second.tempId)
        harness.installWindow([harness.ownRecord(id: hexId(5), text: "same", timelineAt: 20,
            delivered: false, token: second.clientToken)])
        #expect(harness.store.protocolID(forDisplayID: "msg:\(second.tempId)") == hexId(5))
        #expect(harness.store.protocolID(forDisplayID: "msg:\(first.tempId)") == nil)
        #expect(harness.rowIDs.count == 2)
    }

    @Test func aSubmittedBubbleNeverClaimsAnotherDevicesTokenlessRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let staged = try #require(harness.composer.stage(text: "same"))
        harness.store.markLocalSendSubmitted(tempId: staged.tempId)

        harness.installWindow([harness.ownRecord(id: hexId(6), text: "same", timelineAt: 30, delivered: true)])

        #expect(harness.store.protocolID(forDisplayID: "msg:\(staged.tempId)") == nil)
        #expect(harness.rowIDs == ["msg:\(hexId(6))", "msg:\(staged.tempId)"])
    }

    @Test func aReplyBubbleOnlyClaimsARowWithTheSameParent() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let parent = hexId(7)
        let staged = try #require(harness.composer.stage(text: "answer", replyTargetId: parent))
        harness.store.markLocalSendSubmitted(tempId: staged.tempId)

        var unrelated = harness.ownRecord(id: hexId(8), text: "answer", timelineAt: 40, delivered: false)
        unrelated.replyToMessageIdHex = nil
        harness.installWindow([unrelated])
        #expect(harness.store.protocolID(forDisplayID: "msg:\(staged.tempId)") == nil)

        var reply = harness.ownRecord(id: hexId(9), text: "answer", timelineAt: 41, delivered: false)
        reply.replyToMessageIdHex = parent
        reply.clientToken = staged.clientToken
        harness.installWindow([unrelated, reply])
        #expect(harness.store.protocolID(forDisplayID: "msg:\(staged.tempId)") == hexId(9))
    }

    @Test func aMediaReplyBubbleShowsItsParentFromTheFirstFrame() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let parent = hexId(11)
        let photo = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([1, 2, 3]), dim: nil)
        let staged = try #require(harness.composer.stage(text: "look", attachments: [photo], replyTargetId: parent))

        #expect(staged.replyTargetId == parent)
        let bubble = try #require(harness.store.timeline.compactMap { item -> AppMessageRecordFfi? in
            if case .message(let record, _) = item.kind { return record } else { return nil }
        }.first)
        #expect(ConversationViewModel.replyTargetMessageId(in: bubble) == parent)
    }

    @Test func anAttachmentBubbleKeepsItsPickedBytesUntilTheDurableRowArrives() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let attachment = MessageMediaAttachment(id: "local", reference: nil, fileName: "local.jpg",
            mediaType: "image/jpeg", dim: nil, localData: Data([1, 2, 3]))
        let rowID = "msg:photo"
        harness.store.mediaProjections.setPending([attachment], forRowId: rowID)
        harness.store.applyPendingOutgoingMessage(tempId: "photo", record: harness.optimisticRecord(text: "caption"))
        harness.store.markLocalSendSubmitted(tempId: "photo")
        #expect(harness.rowIDs == [rowID])

        // A text row with the same caption must not consume the media bubble.
        harness.installWindow([harness.ownRecord(id: hexId(10), text: "caption", timelineAt: 50, delivered: false)])
        #expect(harness.store.protocolID(forDisplayID: rowID) == nil)
        #expect(harness.store.mediaProjections.pending(forRowId: rowID)?.count == 1)
    }

    @Test func anOpenDraftDocumentKeepsItsPresentationOwnerWhenItsSendConfirms() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let photo = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([1]), dim: nil)
        let document = MediaDraftAttachment(fileName: "notes.txt", mediaType: "text/plain", data: Data("hello".utf8), dim: nil)
        let rowID = "msg:album"
        harness.store.mediaProjections.setPending([photo.displayItem, document.displayItem], forRowId: rowID)
        harness.store.applyPendingOutgoingMessage(tempId: "album", record: harness.optimisticRecord(text: ""), clientToken: "album")
        harness.store.markLocalSendSubmitted(tempId: "album")
        let initialRow = try #require(harness.store.timeline.first)
        let initial = try #require(MessageMediaAttachment.inlineRows(harness.store.mediaItems(for: initialRow), outgoing: true).first)
        let openedDigest = await MediaPlaintextHash.digest(document.data)

        let digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        var reference = mediaReference(plaintextSha256: digest)
        reference.mediaType = "text/plain"
        reference.fileName = "notes.txt"
        var durable = harness.ownRecord(id: hexId(12), text: "", timelineAt: 70, delivered: true, token: "album")
        durable.media = [.accepted(attachmentIndex: 0, reference: mediaReference(plaintextSha256: String(repeating: "a", count: 64))),
                         .accepted(attachmentIndex: 1, reference: reference)]
        harness.installWindow([durable])
        let confirmedRow = try #require(harness.store.timeline.first)
        let confirmed = try #require(MessageMediaAttachment.inlineRows(harness.store.mediaItems(for: confirmedRow), outgoing: true).first)
        #expect(initialRow.id == confirmedRow.id)
        #expect(initial.id == .outgoingDocument(1))
        #expect(initial.id == confirmed.id)
        #expect(initial.item.id != confirmed.item.id)
        #expect(confirmed.item.localData == nil)
        let opening = try #require(OpeningDraftDocument(initial.item, outgoing: true))
        #expect(opening.update(to: confirmed.item))
        #expect(await opening.verify())
        #expect(opening.current.localTarget == AttachmentLocalTargetFfi(messageIdHex: durable.messageIdHex,
            sourceMessageIdHex: durable.messageIdHex, attachmentIndex: 1))

        let stale = try #require(OpeningDraftDocument(initial.item, outgoing: true))
        reference.plaintextSha256 = String(repeating: "f", count: 64)
        let other = try #require(MessageMediaAttachment.displayItems(from: [reference], ownerId: "album").first)
        #expect(stale.update(to: other))
        #expect(await !stale.verify())
        let source = DocumentPreviewSource(confirmed.item)
        #expect(source.continues(DocumentPreviewSource(initial.item), outgoing: true, openedDraftDigest: openedDigest))
        #expect(!source.continues(DocumentPreviewSource(initial.item), outgoing: true, openedDraftDigest: "different"))
    }

    @Test(arguments: [true, false])
    func aJustSentAttachmentRendersFromItsOwnBytesOnceTheDurableRowArrives(retained: Bool) async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let draft = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([4, 5, 6]), dim: nil)
        let rowID = "msg:photo"
        harness.store.mediaProjections.setPending([draft.displayItem], forRowId: rowID)
        harness.store.applyPendingOutgoingMessage(tempId: "photo", record: harness.optimisticRecord(text: ""),
            clientToken: "photo")
        harness.store.markLocalSendSubmitted(tempId: "photo")
        let plaintextSha256 = String(repeating: "d", count: 64)
        if retained {
            harness.store.mediaProjections.retainOwnSend(draft.displayItem, plaintextSha256: plaintextSha256)
        }

        var durable = harness.ownRecord(id: hexId(12), text: "", timelineAt: 70, delivered: true, token: "photo")
        durable.media = [.accepted(attachmentIndex: 0, reference: mediaReference(plaintextSha256: plaintextSha256))]
        harness.installWindow([durable])

        let row = try #require(harness.store.timeline.first)
        #expect(harness.store.protocolID(forDisplayID: rowID) == hexId(12))
        #expect(harness.store.mediaProjections.pending(forRowId: row.id) == nil)
        let items = harness.store.mediaItems(for: row)
        #expect(items.first?.reference?.plaintextSha256 == plaintextSha256)
        #expect(items.first?.localData == (retained ? Data([4, 5, 6]) : nil))
    }

    @Test func ownSendBytesRetainedAfterTheRowIsCachedAppearOnTheNextRead() async throws {
        let harness = SendHarness()
        let plaintextSha256 = String(repeating: "e", count: 64)
        var durable = harness.ownRecord(id: hexId(13), text: "", timelineAt: 70, delivered: true, token: "late")
        durable.media = [.accepted(attachmentIndex: 0, reference: mediaReference(plaintextSha256: plaintextSha256))]
        harness.installWindow([durable])
        let row = try #require(harness.store.timeline.first)
        #expect(harness.store.mediaItems(for: row).first?.localData == nil)

        let draft = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([7, 8]), dim: nil)
        harness.store.mediaProjections.retainOwnSend(draft.displayItem, plaintextSha256: plaintextSha256)
        #expect(harness.store.mediaItems(for: row).first?.localData == Data([7, 8]))

        harness.store.mediaProjections.removeAllPending()
        #expect(harness.store.mediaItems(for: row).first?.localData == nil)
    }

    @Test func anAmbiguousCompletionKeepsTheBubbleClaimableRatherThanFailed() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in throw MarmotKitError.AccountWorkerResponseTimedOut }

        await harness.composer.send("maybe landed")
        let rowID = try #require(harness.rowIDs.first)
        #expect(harness.store.localSendPhase(rowID: rowID) == .completionUnknown)
        #expect(harness.store.failedTransientRecord(rowId: rowID) == nil)

        harness.installWindow([harness.ownRecord(id: hexId(11), text: "maybe landed", timelineAt: 60, delivered: true, token: String(rowID.dropFirst(4)))])
        #expect(harness.rowIDs == [rowID])
        #expect(harness.store.protocolID(forDisplayID: rowID) == hexId(11))
    }

    @Test func aDefinitiveFailureCannotPaintOverAnAlreadyProjectedRow() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in
            harness.installWindow([harness.ownRecord(id: hexId(12), text: "landed", timelineAt: 70, delivered: false, token: token)])
            throw MarmotKitError.Runtime(details: "relay disconnected")
        }

        await harness.composer.send("landed")

        let rowID = try #require(harness.rowIDs.first)
        #expect(harness.rowIDs == [rowID])
        #expect(harness.statuses == [.sending])
        #expect(harness.store.failedTransientRecord(rowId: rowID) == nil)
    }

    @Test func aConversationResetDuringPreparationRetiresTheStagedSend() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in
            Issue.record("A retired conversation must not reach the SDK")
            return accepted("unused", token: token)
        }
        let staged = try #require(harness.composer.stage(text: "leaving"))
        #expect(harness.rowIDs.count == 1)

        harness.store.resetOptimisticState()
        await harness.composer.submit(staged)

        #expect(harness.rowIDs.isEmpty)
    }

    @Test func anAccountSwitchDuringPreparationRetiresTheStagedSend() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        harness.marmot.sendText = { _, _, _, token in
            Issue.record("A retired account must not reach the SDK")
            return accepted("unused", token: token)
        }
        let staged = try #require(harness.composer.stage(text: "switching"))

        harness.appState.activeAccountRef = "another-account"
        var submitAccepted: Bool?
        await harness.composer.submit(staged) { submitAccepted = $0 }

        #expect(submitAccepted == false)
    }

    // MARK: - Reconnecting the open chat

    @Test func aPhotoStillUploadingWhenTheChatReconnectsIsSent() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let uploading = TestLatch()
        let uploaded = TestLatch()
        harness.marmot.uploadMedia = { _, _, _, _ in
            uploading.signal()
            try await uploaded.wait()
            return MediaUploadSubmissionFfi(
                upload: MediaUploadResultFfi(attachments: [MediaUploadAttachmentResultFfi(
                    reference: mediaReference(plaintextSha256: hexId(41)), encryptedSizeBytes: 64)], sent: nil),
                acceptance: nil
            )
        }
        var sentTokens: [String] = []
        harness.marmot.sendDraft = { _, _, _, token in
            sentTokens.append(token)
            return accepted(hexId(40), token: token)
        }
        let photo = MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: Data([1, 2, 3]), dim: nil)
        let staged = try #require(harness.composer.stage(text: "", attachments: [photo]))
        let send = Task {
            await harness.composer.submit(staged, draftRevision: MessageDraftRevisionFfi(noPointer: .init()))
        }
        try await uploading.wait()

        // What the screen does on the way back from Chat Info or the Home Screen.
        await harness.viewModel.start()
        uploaded.signal()
        _ = await send.value

        #expect(sentTokens == [staged.clientToken])
        #expect(harness.rowIDs == ["msg:\(staged.tempId)"])
    }

    @Test func aFailedBubbleKeepsItsRetryWhenTheChatReconnects() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        var tokens: [String] = []
        harness.marmot.sendText = { _, _, _, token in
            tokens.append(token)
            guard tokens.count > 1 else { throw MarmotKitError.Runtime(details: "relay disconnected") }
            return accepted(hexId(42), token: token)
        }
        let staged = try #require(harness.composer.stage(text: "try again"))
        await harness.composer.submit(staged)

        await harness.viewModel.start()

        #expect(harness.statuses == [.failed])
        #expect(await harness.composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)"))
        #expect(tokens == [staged.clientToken, staged.clientToken])
    }

    @Test func startingTheChatForAnotherProfileRetiresTheFirstOnesSends() async throws {
        let harness = SendHarness()
        harness.installWindow([])
        let staged = try #require(harness.composer.stage(text: "first profile"))

        harness.appState.activeAccountRef = "another-account"
        await harness.viewModel.start()
        #expect(harness.rowIDs.isEmpty)

        harness.appState.activeAccountRef = "account-ref"
        await harness.viewModel.start()
        // The double records an issue if this reaches the SDK.
        await harness.composer.submit(staged)
        #expect(harness.rowIDs.isEmpty)
    }
}

// MARK: - Helpers

@MainActor
private final class SendHarness {
    let appState: AppState
    let viewModel: ConversationViewModel
    let store: TimelineStore
    let composer: ComposerModel
    let marmot: ComposerMarmotDouble

    init() {
        marmot = ComposerMarmotDouble()
        appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        viewModel = ConversationViewModel(appState: appState, group: harnessGroup(), composerMarmotCalls: marmot.calls)
        store = viewModel.timelineStore
        composer = viewModel.composer
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        composer.canSendMediaAttachments = { true }
        composer.isOnline = { true }
    }

    var rowIDs: [String] { store.timeline.map(\.id) }

    var statuses: [MessageStatus] {
        store.timeline.compactMap { if case .message(_, let status) = $0.kind { return status } else { return nil } }
    }

    var plaintexts: [String] {
        store.timeline.compactMap { if case .message(let record, _) = $0.kind { return record.plaintext } else { return nil } }
    }

    /// Drives the prepared conversation-window path, which is what a live chat uses.
    func installWindow(_ records: [TimelineMessageRecordFfi]) {
        store.applyConversationWindowPage(
            TimelinePageFfi(messages: records, hasMoreBefore: false, hasMoreAfter: false)
        )
    }

    func ownRecord(id: String, text: String, timelineAt: UInt64, delivered: Bool, token: String? = nil) -> TimelineMessageRecordFfi {
        var record = TimelineMessageRecordFfi(
            messageIdHex: id, sourceMessageIdHex: delivered ? id : nil, direction: "sent",
            groupIdHex: harnessGroupId, sender: "", plaintext: text,
            contentTokens: .emptyDocument, kind: MessageSemantics.kindChat, tags: [],
            timelineAt: timelineAt, receivedAt: timelineAt, replyToMessageIdHex: nil, replyPreview: nil,
            mediaJson: nil, media: [], groupSystem: nil,
            reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []), edit: nil,
            deleted: false, deletedByMessageIdHex: nil, invalidationStatus: nil
        )
        record.clientToken = token
        return record
    }

    func optimisticRecord(text: String) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: "", direction: "sent", groupIdHex: harnessGroupId, sender: "",
            plaintext: text, kind: MessageSemantics.kindChat, tags: [], recordedAt: 1, receivedAt: 1
        )
    }

}

private extension StagedOutgoingSend {
    var recordForTesting: AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: "", direction: "sent", groupIdHex: harnessGroupId, sender: "",
            plaintext: text, kind: MessageSemantics.kindChat, tags: [], recordedAt: 1, receivedAt: 1
        )
    }
}

/// A latch a test can hold a send behind.
private func accepted(_ id: String, token: String) -> LocalSendAcceptanceFfi {
    LocalSendAcceptanceFfi(clientToken: token, messageIdHex: id)
}

private func hexId(_ n: Int) -> String { String(format: "%064x", n) }

private func mediaReference(plaintextSha256: String) -> MediaAttachmentReferenceFfi {
    MediaAttachmentReferenceFfi(
        locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/photo")],
        ciphertextSha256: String(repeating: "a", count: 64),
        plaintextSha256: plaintextSha256,
        nonceHex: String(repeating: "2", count: 24),
        fileName: "photo.jpg",
        mediaType: "image/jpeg",
        version: .v1,
        sourceEpoch: 1,
        dim: nil,
        thumbhash: nil
    )
}

private let harnessGroupId = String(repeating: "c", count: 64)

private func harnessGroup() -> AppGroupRecordFfi {
    AppGroupRecordFfi(
        groupIdHex: harnessGroupId, endpoint: "", name: "Harness", description: "",
        admins: [], relays: [], nostrGroupIdHex: "", avatarUrl: nil, avatarDim: nil, avatarThumbhash: nil,
        encryptedMedia: AppGroupEncryptedMediaComponentFfi(
            componentId: 0x8008, component: "marmot.group.encrypted-media.v1", required: true,
            mediaFormat: EncryptedMediaVersionFfi.v1.wireValue, allowedLocatorKinds: ["blossom-v1"],
            defaultBlobEndpoints: [AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net")]
        ),
        archived: false, pendingConfirmation: false, welcomerAccountIdHex: nil, viaWelcomeMessageIdHex: nil
    )
}
