import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
private final class SendOrderRecorder {
    var entries: [String] = []
}

@MainActor
struct ComposerSendHandOffTests {
    @Test func admittedTimeoutKeepsAnUnresolvedBubbleWithoutFreshSendRetry() async throws {
        let state = AppState.test()
        state.activeAccountRef = "account-ref"
        let store = TimelineStore(appState: state, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(appState: state, groupIdHex: hex("aa"), timelineStore: store,
                                     marmotCalls: marmot.calls)
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        marmot.sendText = { _, _, _, token in throw MarmotKitError.AccountWorkerResponseTimedOut }
        await composer.send("uncertain send")
        let row = try #require(store.timeline.first)
        #expect(store.localSendPhase(rowID: row.id) == .completionUnknown)
        #expect(store.failedTransientRecord(rowId: row.id) == nil)
        #expect(state.activeToast == nil)
    }

    @Test func lateSendResultAfterTeardownCannotRecreateItsBubble() async throws {
        let state = AppState.test()
        state.activeAccountRef = "account-ref"
        let store = TimelineStore(appState: state, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(appState: state, groupIdHex: hex("aa"), timelineStore: store,
                                     marmotCalls: marmot.calls)
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        marmot.sendText = { _, _, _, token in
            store.resetOptimisticState()
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: "late")
        }
        await composer.send("retired send")
        #expect(store.timeline.isEmpty)
    }

    @Test func queuedSendFailureUsesAReadableMessage() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(appState: appState, groupIdHex: hex("aa"), timelineStore: timelineStore,
                                     marmotCalls: marmot.calls)
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        marmot.sendText = { _, _, _, token in
            throw MarmotKitError.Runtime(details: "relay disconnected")
        }

        await composer.send("hello")

        #expect(appState.activeToast?.title == "Send failed")
        #expect(appState.activeToast?.message == "Relay disconnected")
    }

    @Test func queuedSendsPublishInTheOrderTheyWereEnqueued() async {
        let queue = OutgoingSendQueue()
        let recorder = SendOrderRecorder()

        let first = queue.enqueue(hasAttachments: false) {
            recorder.entries.append("first-begin")
            for _ in 0..<8 { await Task.yield() }
            recorder.entries.append("first-end")
        }
        let second = queue.enqueue(hasAttachments: false) {
            recorder.entries.append("second-begin")
            recorder.entries.append("second-end")
        }

        await first.value
        await second.value

        #expect(recorder.entries == ["first-begin", "first-end", "second-begin", "second-end"])
    }

    /// One slow upload must not hold up the conversation. A photo still never
    /// overtakes what was sent before it.
    @Test func onlyATextOvertakesAttachments() async throws {
        let queue = OutgoingSendQueue()
        let (started, finished) = (SendOrderRecorder(), SendOrderRecorder())
        let firstMayFinish = TestLatch()
        let photoMayFinish = TestLatch()
        func send(_ name: String, hasAttachments: Bool, holding latch: TestLatch? = nil) -> Task<Void, Never> {
            queue.enqueue(hasAttachments: hasAttachments) {
                started.entries.append(name)
                await latch?.hold()
                finished.entries.append(name)
            }
        }

        let first = send("first text", hasAttachments: false, holding: firstMayFinish)
        let photo = send("photo", hasAttachments: true, holding: photoMayFinish)
        let file = send("file", hasAttachments: true)
        let second = send("second text", hasAttachments: false)
        let third = send("third text", hasAttachments: false)
        // Whatever could overtake the first text has its chance here.
        for _ in 0..<20 { await Task.yield() }
        #expect(started.entries == ["first text"])

        firstMayFinish.signal()
        await third.value
        #expect(finished.entries == ["first text", "second text", "third text"])
        #expect(!started.entries.contains("file"))

        photoMayFinish.signal()
        for task in [first, second, photo, file] { await task.value }
        #expect(finished.entries == ["first text", "second text", "third text", "photo", "file"])
    }

    @Test func aFailingSendStillReleasesTheSendQueuedBehindIt() async {
        let queue = OutgoingSendQueue()
        let recorder = SendOrderRecorder()

        let first = queue.enqueue(hasAttachments: false) {
            await Task.yield()
            recorder.entries.append("failed")
        }
        let second = queue.enqueue(hasAttachments: false) {
            recorder.entries.append("delivered")
        }

        await first.value
        await second.value

        #expect(recorder.entries == ["failed", "delivered"])
    }

    @Test func composerIsFreeToStageAgainWhileTheRelayRoundTripIsStillRunning() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        var stagedRowsDuringPublish: [Int] = []
        marmot.sendText = { _, _, text, token in
            if text == "first" {
                // A second Send lands mid round-trip: it must park its own
                // bubble rather than wait behind the first message's publish.
                #expect(composer.stage(text: "second") != nil)
                stagedRowsDuringPublish.append(timelineStore.timeline.count)
            }
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: text)
        }

        await composer.send("first")

        #expect(stagedRowsDuringPublish == [2])
    }

    @Test func overLimitTextIsNeverStagedOrSentShortened() async {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        var sentTexts: [String] = []
        marmot.sendText = { _, _, text, token in
            sentTexts.append(text)
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("bb"))
        }
        let oversized = String(repeating: "x", count: ContentSanitizer.maxMessageLength + 1)
        let exact = String(repeating: "y", count: ContentSanitizer.maxMessageLength)

        #expect(composer.stage(text: oversized) == nil)
        await composer.send(oversized)
        #expect(timelineStore.timeline.isEmpty)
        #expect(sentTexts.isEmpty)

        await composer.send(exact)
        #expect(sentTexts == [exact])
    }

    @Test func aReplyIsSentAsAReplyToItsTarget() async {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        composer.restoreReplyTarget(messageIdHex: hex("cc"), record: nil)
        var replies: [(accountRef: String, groupIdHex: String, target: String, text: String)] = []
        marmot.reply = { accountRef, groupIdHex, target, text, token in
            replies.append((accountRef, groupIdHex, target, text))
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("dd"))
        }

        // The double records an issue if the reply goes out as a plain send.
        await composer.send("thanks")

        #expect(replies.map(\.accountRef) == ["account-ref"])
        #expect(replies.map(\.groupIdHex) == [hex("aa")])
        #expect(replies.map(\.target) == [hex("cc")])
        #expect(replies.map(\.text) == ["thanks"])
    }

    @Test func aDraftSendWinsOverAReplyTarget() async {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        composer.restoreReplyTarget(messageIdHex: hex("cc"), record: nil)
        // Pointerless fake revision: it only reaches the double, never MDK.
        let revision = MessageDraftRevisionFfi(noPointer: .init())
        var draftSends = 0
        marmot.sendDraft = { _, _, _, token in
            draftSends += 1
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("dd"))
        }

        // A saved draft carries its own reply, so its revision is what MDK
        // finalizes; the double records an issue for a reply or plain send.
        await composer.send("from the draft", draftRevision: revision)

        #expect(draftSends == 1)
    }

    @Test func durablyAcceptedComposerOutcomesKeepClockWithoutFailureUI() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        marmot.sendText = { _, _, _, token in
            LocalSendAcceptanceFfi(clientToken: token, messageIdHex: "local")
        }

        await composer.send("durably retained")

        let statuses = timelineStore.timeline.compactMap { item -> MessageStatus? in
            guard case .message(_, let status) = item.kind else { return nil }
            return status
        }
        #expect(statuses == [.sending])
        #expect(appState.activeToast == nil)
    }

    @Test func thrownTransientComposerSendRendersFailedAndSurfacesFailure() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let timelineStore = TimelineStore(appState: appState, groupIdHex: hex("aa"))
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: hex("aa"),
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        marmot.localSendStatus = { _, _, _ in nil }
        marmot.sendText = { _, _, _, _ in
            throw NSError(domain: "ComposerSendTests", code: 1)
        }

        await composer.send("not retained")

        let statuses = timelineStore.timeline.compactMap { item -> MessageStatus? in
            guard case .message(_, let status) = item.kind else { return nil }
            return status
        }
        #expect(statuses == [.failed])
        #expect(appState.activeToast != nil)
    }

    @Test func rewrittenUploadDigestIsPreservedForDraftAndNonDraftSendsWithoutCachingUnstrippedBytes() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let groupId = hex("aa")
        let timelineStore = TimelineStore(appState: appState, groupIdHex: groupId)
        let marmot = ComposerMarmotDouble()
        let composer = ComposerModel(
            appState: appState,
            groupIdHex: groupId,
            timelineStore: timelineStore,
            marmotCalls: marmot.calls
        )
        composer.canSendMessages = { true }
        composer.canSendMediaAttachments = { true }

        let originalPhoto = MediaDraftAttachment(
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            data: Data("jpeg-with-exif".utf8),
            dim: "100x100"
        )
        let draftStrippedSha = String(repeating: "7", count: 64)
        let draftRef = MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/draft")],
            ciphertextSha256: hex("11"),
            plaintextSha256: draftStrippedSha,
            nonceHex: String(repeating: "2", count: 24),
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            version: .v2,
            sourceEpoch: 3,
            dim: "100x100",
            thumbhash: nil
        )
        let directStrippedSha = String(repeating: "8", count: 64)
        let directRef = MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/direct")],
            ciphertextSha256: hex("22"),
            plaintextSha256: directStrippedSha,
            nonceHex: String(repeating: "3", count: 24),
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            version: .v2,
            sourceEpoch: 3,
            dim: "100x100",
            thumbhash: nil
        )
        defer {
            Task {
                await MessageMediaCache.removeCachedData(forPlaintextHashes: [draftStrippedSha, directStrippedSha])
            }
        }

        var draftSentRefs: [MediaAttachmentReferenceFfi] = []
        marmot.uploadMedia = { _, _, request, token in
            let ref = request.send ? directRef : draftRef
            let acceptance = request.send
                ? LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("dd"))
                : nil
            return MediaUploadSubmissionFfi(
                upload: MediaUploadResultFfi(
                    attachments: [MediaUploadAttachmentResultFfi(reference: ref, encryptedSizeBytes: 64)],
                    sent: nil
                ),
                acceptance: acceptance
            )
        }
        marmot.sendDraft = { _, _, attachments, token in
            draftSentRefs = attachments
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("cc"))
        }

        let revision = MessageDraftRevisionFfi(noPointer: .init())
        await composer.submit(try #require(composer.stage(text: "", attachments: [originalPhoto])), draftRevision: revision)
        #expect(draftSentRefs.map(\.plaintextSha256) == [draftStrippedSha])
        #expect(await MessageMediaCache.cachedData(for: draftRef) == nil)

        await composer.submit(try #require(composer.stage(text: "", attachments: [originalPhoto])), draftRevision: nil)
        let directRecord = AppMessageRecordFfi(
            messageIdHex: hex("dd"),
            direction: "sent",
            groupIdHex: groupId,
            sender: hex("11"),
            plaintext: "",
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 1,
            receivedAt: 1
        )
        let directRowRefs = timelineStore.mediaProjections
            .build(for: directRecord, ownerId: "msg:\(hex("dd"))")
            .compactMap(\.reference?.plaintextSha256)
        #expect(directRowRefs == [directStrippedSha])
        let directOverlaid = timelineStore.mediaProjections
            .items(for: directRecord, ownerId: "msg:\(hex("dd"))")
        #expect(directOverlaid.count == 1)
        #expect(directOverlaid.first?.localData == originalPhoto.data)
        #expect(directOverlaid.first?.localDataIsDisplayOnly == true)
        #expect(directOverlaid.first?.exportableLocalData == nil)
        #expect(await MessageMediaCache.cachedData(for: directRef) == nil)
        #expect(appState.activeToast == nil)
    }
}
