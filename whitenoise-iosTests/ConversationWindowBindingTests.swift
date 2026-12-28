import Foundation
import MarmotKit
import Synchronization
import Testing
@testable import whitenoise_ios

@MainActor
@Suite(.serialized, .marmotRuntimeConcurrencyLimit)
struct ConversationWindowBindingTests {
    @Test func draftStorePreservesTypingDuringSendAndRequiresConflictResolution() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftWindowTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start(
                "Draft store send did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let group = try await client.createGroupWithOptionsDetailed(accountRef: account.label,
                name: "Draft store", memberRefs: [], options: CreateGroupOptionsFfi(
                    description: nil, initialImage: nil, disappearingMessageSecs: 0)).requireCreated()
            let key = ConversationDraftKey(accountRef: account.label, groupIdHex: group.groupIdHex)
            func draft(_ text: String) -> ConversationDraftSnapshot {
                ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: [])
            }
            let revision = try await store.prepareSend(draft("send me"), accountRef: account.label, groupIdHex: group.groupIdHex)
            store.setDraft(draft(""), accountRef: account.label, groupIdHex: group.groupIdHex)
            store.setDraft(draft("next message"), accountRef: account.label, groupIdHex: group.groupIdHex)
            await store.flush()
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: group.groupIdHex).draft?.content == "send me")
            // The composer's token-aware send; local admission doesn't wait on the relay.
            _ = try await client.sendDraftWithClientToken(accountRef: account.label, revision: revision,
                attachments: [], clientToken: UUID().uuidString)
            await store.finishSend(accountRef: account.label, groupIdHex: group.groupIdHex, accepted: true)
            await store.flush()
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: group.groupIdHex).draft?.content == "next message")

            let selected = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: group.groupIdHex)
            let externalSelection = try await client.saveMessageDraftIfRevision(accountRef: account.label, revision: selected.revision, snapshot: draft("other editor"))
            store.receiveSelection(externalSelection, accountRef: account.label, groupIdHex: group.groupIdHex)
            store.setDraft(draft("my unsaved text"), accountRef: account.label, groupIdHex: group.groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.contains(key))
            #expect(await store.snapshot(accountRef: account.label, groupIdHex: group.groupIdHex)?.canonicalText == "my unsaved text")
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: group.groupIdHex).draft?.content == "other editor")
            try await store.resolveConflict(accountRef: account.label, groupIdHex: group.groupIdHex, keepLocal: true)
            await store.flush()
            #expect(!store.conflictedKeys.contains(key))
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: group.groupIdHex).draft?.content == "my unsaved text")
        }
    }

    /// A send waits its turn behind the one before it. The next message typed
    /// meanwhile must not be saved over the tapped one: that save would leave
    /// out its large attachment, MDK would delete the file, and the claim
    /// would send the caption alone. The next message is saved afterwards.
    @Test func typingWhileASendWaitsKeepsItsLargeAttachment() async throws {
        try await withLargeAttachmentDraft { client, store, ref, chat, video in
            let tapped = ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [video])
            // Send tap, then the next message while the send waits its turn.
            store.beginQueuedSend(accountRef: ref, groupIdHex: chat)
            store.setDraft(ConversationDraftSnapshot(canonicalText: "", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: ref, groupIdHex: chat)
            store.setDraft(ConversationDraftSnapshot(canonicalText: "next message", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: ref, groupIdHex: chat)
            await store.flush()
            _ = try await store.prepareSend(tapped, accountRef: ref, groupIdHex: chat)

            let claimed = try #require(try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft)
            #expect(claimed.content == "caption")
            #expect(claimed.mediaAttachments.map(\.id) == [video.id])
            await store.finishSend(accountRef: ref, groupIdHex: chat, accepted: false)
            await store.flush()
            #expect(try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft?.content == "next message")
        }
    }

    /// A reopened composer can be edited before it has the saved draft. Those
    /// writes keep the draft's files (MDK would delete one left out), and the
    /// read hands back the edit with the saved attachment. Once the composer has
    /// the draft, removing the attachment removes it.
    @Test func editsBeforeHydrationKeepTheDraftsFiles() async throws {
        let holdReads = TestLatch(), readStarted = TestLatch(), releaseRead = TestLatch()
        try await withLargeAttachmentDraft(readSelectedDraft: { client, ref, selected in
            if holdReads.isSignalled {
                readStarted.signal()
                try await releaseRead.wait()
            }
            return try await client.hydrateSelectedDraft(accountRef: ref, selected: selected)
        }) { client, store, ref, chat, video in
            func text(_ value: String) -> ConversationDraftSnapshot {
                ConversationDraftSnapshot(canonicalText: value, replyToMessageIdHex: nil, mediaAttachments: [])
            }
            func saved() async throws -> SelectedMessageDraftContentFfi? {
                try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            }
            store.setDraft(text("typed early"), accountRef: ref, groupIdHex: chat, keepsSavedFiles: true)
            // Not the stored draft: it leaves out the file it keeps.
            #expect(await store.snapshot(accountRef: ref, groupIdHex: chat)?.mediaAttachments.map(\.id) == [video.id])
            await store.flush()
            let early = try await saved()
            #expect(early?.content == "typed early")
            #expect(early?.mediaAttachments.map(\.id) == [video.id])

            store.setDraft(text(""), accountRef: ref, groupIdHex: chat, keepsSavedFiles: true)
            await store.flush()
            let cleared = try await saved()
            #expect(cleared?.mediaAttachments.map(\.id) == [video.id])

            // An edit lands while the composer's read is between chunks. Its
            // write waits for the read (a new revision would fail the next
            // chunk), and the read returns the edit with the saved attachment.
            holdReads.signal()
            let load = Task { await store.loadSnapshot(accountRef: ref, groupIdHex: chat) }
            try await readStarted.wait()
            store.setDraft(text("typed while loading"), accountRef: ref, groupIdHex: chat, keepsSavedFiles: true)
            let written = TestLatch()
            let writes = Task {
                await store.flush()
                written.signal()
            }
            // Bounded on purpose: the write must still be waiting.
            await #expect(throws: (any Error).self) { try await written.wait(timeout: .seconds(2)) }
            releaseRead.signal()
            guard case .loaded(let restored) = await load.value else {
                Issue.record("The composer's read failed")
                return
            }
            await writes.value
            #expect(restored?.canonicalText == "typed while loading")
            #expect(restored?.mediaAttachments.map(\.id) == [video.id])
            #expect(try await saved()?.mediaAttachments.map(\.id) == [video.id])

            store.setDraft(text("typed while loading"), accountRef: ref, groupIdHex: chat)
            await store.flush()
            let removed = try await saved()
            #expect(removed?.mediaAttachments.isEmpty == true)
        }
    }

    /// Removing a large attachment just as MDK commits its copy removes it:
    /// the copy's commit can't make the removal look like no change.
    @Test func removingAnAttachmentAsItsCopyCommitsRemovesIt() async throws {
        let committed = TestLatch(), releaseCommit = TestLatch()
        try await withLargeAttachmentDraft(staged: false, stageIntoDraft: { client, ref, revision, attachment, path, control in
            let staged = try await client.stageMessageDraftAttachment(accountRef: ref, revision: revision,
                attachment: attachment, sourcePath: path, control: control)
            committed.signal()
            try await releaseCommit.wait()
            return staged
        }) { client, store, ref, chat, video in
            func caption(_ attachments: [MediaDraftAttachment]) -> ConversationDraftSnapshot {
                ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: attachments)
            }
            store.setDraft(caption([video]), accountRef: ref, groupIdHex: chat)
            await store.flush()  // The caption saves before the copy commits.
            try await committed.wait()
            store.setDraft(caption([]), accountRef: ref, groupIdHex: chat)
            releaseCommit.signal()
            await store.flush()
            let draft = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            #expect(draft?.content == "caption")
            #expect(draft?.mediaAttachments.isEmpty == true)
        }
    }

    /// A chat reopened while a large attachment's copy is still being prepared
    /// reads the draft once the copy lands, so the composer shows the file
    /// rather than a later save deleting it. An edit typed and saved meanwhile
    /// neither cancels the copy nor drops the draft's other attachments.
    @Test func aComposerReopenedDuringACopyReadsTheDraftAfterIt() async throws {
        let sourceStarted = TestLatch(), releaseSource = TestLatch(), readCalled = TestLatch()
        try await withLargeAttachmentDraft(staged: false, prepareStagingSource: { attachment in
            sourceStarted.signal()
            try await releaseSource.wait()
            return try await MediaUploadSourceFiles.stage([attachment])
        }, readSelectedDraft: { client, ref, selected in
            readCalled.signal()
            return try await client.hydrateSelectedDraft(accountRef: ref, selected: selected)
        }) { client, store, ref, chat, video in
            let pdf = MediaDraftAttachment(fileName: "notes.pdf", mediaType: "application/pdf", data: Data(count: 1_024), dim: nil)
            store.setDraft(ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [pdf, video]),
                           accountRef: ref, groupIdHex: chat)
            await store.flush()
            try await sourceStarted.wait()

            let reopened = Task { await store.loadSnapshot(accountRef: ref, groupIdHex: chat) }
            store.setDraft(ConversationDraftSnapshot(canonicalText: "caption, edited", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: ref, groupIdHex: chat, keepsSavedFiles: true)
            await store.flush()
            // Bounded on purpose: the read must still be waiting for the copy.
            await #expect(throws: (any Error).self) { try await readCalled.wait(timeout: .seconds(2)) }
            releaseSource.signal()
            guard case .loaded(let restored) = await reopened.value else {
                Issue.record("The composer's read failed")
                return
            }
            #expect(restored?.canonicalText == "caption, edited")
            #expect(restored?.mediaAttachments.map(\.id) == [pdf.id, video.id])
            await store.flush()
            let saved = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            #expect(saved?.content == "caption, edited")
            #expect(saved?.mediaAttachments.map(\.id) == [pdf.id, video.id])
        }
    }

    @Test func largeAttachmentCopyConflictPreservesBaselineAgainstCompetingEdit() async throws {
        let copyEntered = TestLatch(), releaseCopy = TestLatch(), copyFinished = TestLatch()
        let stageCalls = Mutex(0)
        try await withLargeAttachmentDraft(staged: false, stageIntoDraft: { client, ref, revision, attachment, path, control in
            stageCalls.withLock { $0 += 1 }
            copyEntered.signal()
            try await releaseCopy.wait()
            do {
                let staged = try await client.stageMessageDraftAttachment(
                    accountRef: ref,
                    revision: revision,
                    attachment: attachment,
                    sourcePath: path,
                    control: control
                )
                copyFinished.signal()
                return staged
            } catch {
                copyFinished.signal()
                throw error
            }
        }) { client, store, ref, chat, video in
            let secondVideo = MediaDraftAttachment(
                fileName: "clip-2.mov",
                mediaType: "video/quicktime",
                data: Data(count: MediaDraftProcessor.maxDraftAttachmentBytes + 1),
                dim: nil
            )
            let key = ConversationDraftKey(accountRef: ref, groupIdHex: chat)
            store.setDraft(
                ConversationDraftSnapshot(canonicalText: "base draft", replyToMessageIdHex: nil, mediaAttachments: []),
                accountRef: ref,
                groupIdHex: chat
            )
            await store.flush()

            func edit(_ text: String) -> ConversationDraftSnapshot {
                ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: [video, secondVideo])
            }
            store.setDraft(edit("local caption"), accountRef: ref, groupIdHex: chat)
            try await copyEntered.wait()
            // The caption's own save may have run before the copy began. This
            // edit can't save until the copy ends, so it always meets the
            // conflict, and the draft can't change under the revision read here.
            store.setDraft(edit("local caption, edited"), accountRef: ref, groupIdHex: chat)
            let base = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat)

            let competing = try await client.saveMessageDraftIfRevision(
                accountRef: ref,
                revision: base.revision,
                snapshot: ConversationDraftSnapshot(
                    canonicalText: "competing edit",
                    replyToMessageIdHex: nil,
                    mediaAttachments: []
                )
            )
            releaseCopy.signal()
            try await copyFinished.wait()

            // A live selection push must not bypass the deferred pre-conflict baseline.
            store.receiveSelection(competing, accountRef: ref, groupIdHex: chat)

            await store.flush()
            #expect(stageCalls.withLock { $0 } == 1)
            #expect(store.conflictedKeys.contains(key))
            let savedAfterFlush = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            #expect(savedAfterFlush?.content == "competing edit")
            #expect(savedAfterFlush?.mediaAttachments.isEmpty == true)
        }
    }

    @Test func suspensionFlushDoesNotRestartLargeAttachmentStaging() async throws {
        let sourceStarted = TestLatch(), releaseSource = TestLatch()
        let stageSourceCalls = Mutex(0)
        try await withLargeAttachmentDraft(staged: false, prepareStagingSource: { attachment in
            let count = stageSourceCalls.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                sourceStarted.signal()
                try await releaseSource.wait()
            }
            return try await MediaUploadSourceFiles.stage([attachment])
        }) { client, store, ref, chat, video in
            store.setDraft(
                ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [video]),
                accountRef: ref,
                groupIdHex: chat
            )
            try await sourceStarted.wait()

            await store.flush(using: client)
            releaseSource.signal()
            await Task.yield()

            #expect(stageSourceCalls.withLock { $0 } == 1)
            #expect(try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft?.content == "caption")
        }
    }

    @Test func useSavedDraftCancelsInFlightLargeAttachmentStaging() async throws {
        let sourceStarted = TestLatch(), releaseSource = TestLatch(), sourceDone = TestLatch()
        var stageIntoDraftCalls = 0
        try await withLargeAttachmentDraft(staged: false, prepareStagingSource: { attachment in
            sourceStarted.signal()
            try await releaseSource.wait()
            defer { sourceDone.signal() }
            return try await MediaUploadSourceFiles.stage([attachment])
        }, stageIntoDraft: { client, ref, revision, attachment, path, control in
            stageIntoDraftCalls += 1
            return try await client.stageMessageDraftAttachment(
                accountRef: ref,
                revision: revision,
                attachment: attachment,
                sourcePath: path,
                control: control
            )
        }) { client, store, ref, chat, video in
            let key = ConversationDraftKey(accountRef: ref, groupIdHex: chat)
            store.setDraft(
                ConversationDraftSnapshot(canonicalText: "base", replyToMessageIdHex: nil, mediaAttachments: []),
                accountRef: ref,
                groupIdHex: chat
            )
            await store.flush()
            let base = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat)
            _ = try await client.saveMessageDraftIfRevision(
                accountRef: ref,
                revision: base.revision,
                snapshot: ConversationDraftSnapshot(
                    canonicalText: "saved version",
                    replyToMessageIdHex: nil,
                    mediaAttachments: []
                )
            )

            store.setDraft(
                ConversationDraftSnapshot(canonicalText: "discarded local", replyToMessageIdHex: nil, mediaAttachments: [video]),
                accountRef: ref,
                groupIdHex: chat
            )
            try await sourceStarted.wait()
            await store.flush()
            #expect(store.conflictedKeys.contains(key))

            try await store.resolveConflict(accountRef: ref, groupIdHex: chat, keepLocal: false)
            #expect(!store.conflictedKeys.contains(key))
            releaseSource.signal()
            try await sourceDone.wait()
            await Task.yield()

            #expect(stageIntoDraftCalls == 0)
            let saved = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            #expect(saved?.content == "saved version")
            #expect(saved?.mediaAttachments.isEmpty == true)
        }
    }

    /// A chat reopened while its draft is being sent reads the draft only once
    /// the send settles, so the composer can't restore the message MDK is
    /// sending (and send it again).
    @Test func aComposerReopenedDuringASendReadsTheDraftAfterIt() async throws {
        let readCalled = TestLatch()
        try await withLargeAttachmentDraft(staged: false, readSelectedDraft: { client, ref, selected in
            readCalled.signal()
            return try await client.hydrateSelectedDraft(accountRef: ref, selected: selected)
        }) { client, store, ref, chat, _ in
            let message = ConversationDraftSnapshot(canonicalText: "sent", replyToMessageIdHex: nil, mediaAttachments: [])
            store.setDraft(message, accountRef: ref, groupIdHex: chat)
            await store.flush()
            store.beginQueuedSend(accountRef: ref, groupIdHex: chat)
            store.setDraft(ConversationDraftSnapshot(canonicalText: "", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: ref, groupIdHex: chat)
            let revision = try await store.prepareSend(message, accountRef: ref, groupIdHex: chat)

            let reopened = Task { await store.loadSnapshot(accountRef: ref, groupIdHex: chat) }
            // Bounded on purpose: the read must still be waiting for the send.
            await #expect(throws: (any Error).self) { try await readCalled.wait(timeout: .seconds(2)) }
            _ = try await client.sendDraftWithClientToken(accountRef: ref, revision: revision,
                attachments: [], clientToken: UUID().uuidString)
            await store.finishSend(accountRef: ref, groupIdHex: chat, accepted: true)
            #expect(await reopened.value == .loaded(nil))
        }
    }

    /// Suspension cancels a composer's read; storage closing under a chunk
    /// already in flight is still a cancelled read (retried on resume), not a
    /// failed one, which would stop keeping the draft's files.
    @Test func aReadCancelledBySuspensionIsNotAFailure() async throws {
        let readStarted = TestLatch()
        try await withLargeAttachmentDraft(readSelectedDraft: { _, _, _ in
            readStarted.signal()
            // The chunk in flight returns once storage closes.
            try? await eventually { Task.isCancelled }
            throw MarmotKitError.StorageClosed(details: "closed")
        }) { client, store, ref, chat, _ in
            let reopened = Task { await store.loadSnapshot(accountRef: ref, groupIdHex: chat) }
            try await readStarted.wait()
            await store.flush(using: client)
            #expect(await reopened.value == .cancelled)
        }
    }

    /// Suspension also cancels a composer's read that is still waiting for a
    /// send to settle: it ends as cancelled (retried on resume), not failed, so
    /// a later edit still keeps the draft's file.
    @Test func aReadStillWaitingWhenSuspendedIsCancelled() async throws {
        try await withLargeAttachmentDraft { client, store, ref, chat, video in
            let tapped = ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [video])
            store.beginQueuedSend(accountRef: ref, groupIdHex: chat)
            _ = try await store.prepareSend(tapped, accountRef: ref, groupIdHex: chat)

            // The read starts first and waits for the send; the suspension
            // comes while it waits.
            let reopened = Task { await store.loadSnapshot(accountRef: ref, groupIdHex: chat) }
            let suspended = Task {
                await store.flush(using: client)
                await store.finishSend(accountRef: ref, groupIdHex: chat, accepted: false)
            }
            await suspended.value
            #expect(await reopened.value == .cancelled)

            store.setDraft(ConversationDraftSnapshot(canonicalText: "typed", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: ref, groupIdHex: chat, keepsSavedFiles: true)
            await store.flush()
            let draft = try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft
            #expect(draft?.mediaAttachments.map(\.id) == [video.id])
        }
    }

    /// Suspending the runtime doesn't wait for a large attachment's copy into
    /// the draft, even while the host copy MDK reads from is still being
    /// written: the caption is saved, and the next edit copies it again.
    @Test func suspendingSavesTheCaptionWithoutWaitingForADraftCopy() async throws {
        let sourceStarted = TestLatch(), releaseSource = TestLatch()
        try await withLargeAttachmentDraft(staged: false, prepareStagingSource: { attachment in
            sourceStarted.signal()
            // Outlasts the wait below, so a save held behind it fails the test.
            try await releaseSource.wait(timeout: .seconds(300))
            return try await MediaUploadSourceFiles.stage([attachment])
        }) { client, store, ref, chat, video in
            store.setDraft(ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [video]),
                           accountRef: ref, groupIdHex: chat)
            try await sourceStarted.wait()
            let saved = TestLatch()
            let suspension = Task {
                await store.flush(using: client)
                saved.signal()
            }
            try await saved.wait()
            await suspension.value
            #expect(try await client.selectedMessageDraft(accountRef: ref, groupIdHex: chat).draft?.content == "caption")
            #expect(!store.sendsThroughDraft([video], accountRef: ref, groupIdHex: chat))

            releaseSource.signal()
            store.setDraft(ConversationDraftSnapshot(canonicalText: "caption, edited", replyToMessageIdHex: nil, mediaAttachments: [video]),
                           accountRef: ref, groupIdHex: chat)
            try await eventually { store.sendsThroughDraft([video], accountRef: ref, groupIdHex: chat) }
        }
    }

    /// A runtime with one chat whose draft holds `video` (over the inline
    /// draft limit) as a file, unless `staged` is false.
    private func withLargeAttachmentDraft(
        staged: Bool = true,
        prepareStagingSource: @escaping @Sendable (MediaDraftAttachment) async throws -> MediaUploadSourceFiles = {
            try await MediaUploadSourceFiles.stage([$0])
        },
        readSelectedDraft: @escaping @MainActor (MarmotClient, String, SelectedMessageDraftFfi) async throws -> MessageDraftFfi? = {
            try await $0.hydrateSelectedDraft(accountRef: $1, selected: $2)
        },
        stageIntoDraft: @escaping @MainActor (
            MarmotClient, String, MessageDraftRevisionFfi, MediaDraftAttachment, String, MediaFileTransferControlFfi
        ) async throws -> SelectedMessageDraftFfi = {
            try await $0.stageMessageDraftAttachment(accountRef: $1, revision: $2, attachment: $3, sourcePath: $4, control: $5)
        },
        _ body: (MarmotClient, ConversationDraftStore, String, String, MediaDraftAttachment) async throws -> Void
    ) async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftClaimTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                               prepareStagingSource: prepareStagingSource, readSelectedDraft: readSelectedDraft,
                                               stageIntoDraft: stageIntoDraft)
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Large attachment draft did not settle", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let group = try await client.createGroupWithOptionsDetailed(accountRef: account.label,
                name: "Large draft", memberRefs: [], options: CreateGroupOptionsFfi(
                    description: nil, initialImage: nil, disappearingMessageSecs: 0)).requireCreated()
            let video = MediaDraftAttachment(fileName: "clip.mov", mediaType: "video/quicktime",
                data: Data(count: MediaDraftProcessor.maxDraftAttachmentBytes + 1), dim: nil)
            if staged {
                store.setDraft(ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [video]),
                               accountRef: account.label, groupIdHex: group.groupIdHex)
                try await eventually { store.sendsThroughDraft([video], accountRef: account.label, groupIdHex: group.groupIdHex) }
                await store.flush()
            }
            try await body(client, store, account.label, group.groupIdHex, video)
        }
    }

    @Test(arguments: [false, true])
    func draftSendStatusDistinguishesAcceptedFromRejectedAdmission(accepted: Bool) async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftSendFailureTests.\(UUID())"))
            let drafts = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: drafts,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Draft send recovery did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let group = try await client.createGroupWithOptionsDetailed(accountRef: account.label,
                name: "Send recovery", memberRefs: [], options: CreateGroupOptionsFfi(
                    description: nil, initialImage: nil, disappearingMessageSecs: 0)).requireCreated()
            state.activeAccountRef = account.label
            let timeline = TimelineStore(appState: state, groupIdHex: group.groupIdHex)
            var calls = ComposerMarmotCalls.live
            calls.sendDraft = { _, _, revision, _, token in
                if accepted {
                    _ = try await client.sendDraftWithClientToken(accountRef: account.label, revision: revision, attachments: [], clientToken: token)
                }
                throw MarmotKitError.Runtime(details: "delivery failed")
            }
            let composer = ComposerModel(appState: state, groupIdHex: group.groupIdHex, timelineStore: timeline,
                                         marmotCalls: calls)
            composer.canSendMessages = { true }
            let snapshot = ConversationDraftSnapshot(canonicalText: "send once", replyToMessageIdHex: nil, mediaAttachments: [])
            let revision = try await drafts.prepareSend(snapshot, accountRef: account.label, groupIdHex: group.groupIdHex)
            await composer.send("send once", draftRevision: revision) { refresh in
                #expect(refresh == accepted)
                await drafts.finishSend(accountRef: account.label, groupIdHex: group.groupIdHex, accepted: refresh)
            }
            let row = try #require(timeline.timeline.first)
            #expect(timeline.localSendPhase(rowID: row.id) == (accepted ? .accepted : .failed))
            #expect((timeline.failedTransientRecord(rowId: row.id) == nil) == accepted)
            let recovered = await drafts.snapshot(accountRef: account.label, groupIdHex: group.groupIdHex)
            #expect(recovered?.canonicalText == (accepted ? nil : "send once"))
        }
    }

    @Test func preparedWindowConfirmsReactionAndRemovalOnSentMessage() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "PreparedReactionTests.\(UUID())"))
            let state = AppState.test(client: client, accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Prepared reaction test did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.accountStore.accounts = [account]
            state.activeAccountRef = account.label
            let created = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Reactions",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated()
            _ = try await client.sendText(accountRef: account.label, groupIdHex: created.groupIdHex, text: "hello")

            let model = ConversationViewModel(appState: state, group: group(name: "Reactions", id: created.groupIdHex))
            do {
                await model.start()
                @MainActor func sentMessage() -> AppMessageRecordFfi? {
                    for item in model.timeline {
                        if case .message(let record, _) = item.kind,
                           record.direction == "sent", record.plaintext == "hello",
                           !record.messageIdHex.isEmpty, model.windowReactions[record.messageIdHex] != nil {
                            return record
                        }
                    }
                    return nil
                }
                try await eventually { model.canSendMessages && sentMessage() != nil }
                let message = try #require(sentMessage())
                let id = message.messageIdHex
                #expect(model.projectedReactionDetails(for: id)?.groups.isEmpty == true)

                await model.toggleReaction("👍", on: message)
                try await eventually {
                    model.windowReactions[id]?.items.contains { $0.emoji == "👍" && $0.viewerReacted } == true
                        && model.projectedReactionDetails(for: id)?.groups.contains { $0.emoji == "👍" && $0.mine } == true
                }
                await model.removeOwnReactions(from: message)
                try await eventually {
                    model.windowReactions[id]?.items.isEmpty == true
                        && model.projectedReactionDetails(for: id)?.groups.isEmpty == true
                }
                await model.prepareForLocalGroupRemoval()

                // This window is behind: it lists a reaction MDK no longer has.
                let behind = ConversationViewModel(appState: state, group: model.group)
                @MainActor func show(_ reactions: [TimelineReactionEmojiFfi]) {
                    behind.show(TimelinePageFfi(messages: [timelineRecord(
                        messageIdHex: id, groupIdHex: created.groupIdHex, timelineAt: 1,
                        reactions: TimelineReactionSummaryFfi(byEmoji: reactions, userReactions: []))],
                        hasMoreBefore: false, hasMoreAfter: false))
                }
                show([TimelineReactionEmojiFfi(emoji: "👍", count: 1, senders: [account.accountIdHex])])
                await behind.toggleReaction("👍", on: message)
                #expect(behind.reactions(for: id).isEmpty)
                #expect(state.activeToast == nil)
                show([])
                #expect(!behind.timelineStore.reactionProjections.hasOptimistic)
            } catch {
                await model.prepareForLocalGroupRemoval()
                throw error
            }
        }
    }

    /// The one message that can be shown is further back than the 200 rows MDK
    /// keeps loaded. Until it is reached, the chat has to follow new messages.
    @Test func aChatWhoseRecentMessagesAreAllHiddenShowsOlderOnes() async throws {
        try await withTestClient { client in
            let state = AppState.test(client: client)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Looking for older messages did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.accountStore.accounts = [account]
            state.activeAccountRef = account.label
            let chat = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label, name: "Hidden", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            func send(_ text: String) async throws -> String {
                try await ComposerMarmotCalls.live.sendText(state, account.label, chat, text, text).messageIdHex
            }
            /// Messages of the same second have no set order.
            func waitForTheNextSecond() async throws {
                let second = Int(Date().timeIntervalSince1970)
                try await eventually { Int(Date().timeIntervalSince1970) > second }
            }
            _ = try await send("still here")
            try await waitForTheNextSecond()
            defer { MessageHideStore.clearAll(accountRef: account.label) }
            for index in 0..<230 {
                MessageHideStore.hideMessage(
                    accountRef: account.label, groupIdHex: chat, messageIdHex: try await send("hidden \(index)"))
            }

            let model = ConversationViewModel(appState: state, group: group(name: "Hidden", id: chat))
            @MainActor func shown() -> [String] { model.timeline.compactMap(\.sentText) }
            @MainActor func deleteShownMessagesForMe() async {
                for case .message(let record, _) in model.timeline.map(\.kind) { await model.moderation.deleteForMe(record) }
            }
            /// What the screen shows, and does then, while there are no rows.
            @MainActor func emptyState() -> ConversationEmptyState? {
                guard model.timeline.isEmpty else { return nil }
                return .resolve(
                    hasError: model.error != nil, isLoading: model.isLoading, isRuntimeWarmingUp: false,
                    hasMoreBefore: model.hasMoreBefore, hasMoreAfter: model.hasMoreAfter,
                    olderSearch: model.olderSearch.phase)
            }
            do {
                await model.start()
                try await eventually { emptyState() == .lookingForOlder }

                await model.lookForOlderVisibleMessage(pages: 1)
                #expect(emptyState() == .olderLeft)
                try await waitForTheNextSecond()
                _ = try await send("new")
                try await eventually { shown() == ["new"] }
                await deleteShownMessagesForMe()
                #expect(emptyState() == .olderLeft)

                // One page is only enough from where the search stopped.
                model.olderSearch.resume()
                #expect(emptyState() == .lookingForOlder)
                await model.lookForOlderVisibleMessage(pages: 1)
                #expect(shown().contains("still here"))

                await deleteShownMessagesForMe()
                #expect(!model.hasMoreBefore && model.hasMoreAfter)
                #expect(emptyState() == .lookingForOlder)
                await model.lookForOlderVisibleMessage()
                #expect(emptyState() == .empty)
                try await waitForTheNextSecond()
                _ = try await send("newest")
                try await eventually { shown() == ["newest"] }

                model.applyBlockedAuthors([])
                #expect(model.olderSearch.phase == .finished)
                model.applyBlockedAuthors([hex("ff")])
                #expect(model.olderSearch.phase == .looking)

                await deleteShownMessagesForMe()
                await model.jumpToConversationMessage(hex("ff"))
                try await eventually { emptyState() == .error }
                // What Retry does.
                await model.start()
                try await eventually { emptyState() == .lookingForOlder }
                await model.prepareForLocalGroupRemoval()
            } catch {
                await model.prepareForLocalGroupRemoval()
                throw error
            }
        }
    }
}

@MainActor
struct OlderMessageSearchRestartTests {
    private let blocked = hex("22")
    private let model = ConversationViewModel(appState: AppState.test(), group: group(name: "Chat"))

    /// Ten messages of someone blocked, and these.
    private func install(_ shown: [String]) {
        let hidden = (0..<10).map { timelineRecord(messageIdHex: hex("a\($0)"), sender: blocked, timelineAt: UInt64($0)) }
        let others = shown.map { timelineRecord(messageIdHex: hex($0), timelineAt: 50) }
        model.installConversationWindow(conversationWindowSnapshot(messages: (hidden + others).map { conversationMessage($0) }))
    }

    /// A search that found nothing doesn't count anymore once the window has
    /// moved past a message that arrived since.
    @Test func aShownMessageThatLeavesTheWindowStartsTheSearchOver() async {
        model.applyBlockedAuthors([blocked])
        install([])
        await model.lookForOlderVisibleMessage()
        #expect(model.olderSearch.phase == .finished)

        install(["bb"])
        #expect(model.timeline.count == 1 && model.olderSearch.phase == .finished)
        let generation = model.olderSearch.generation
        install([])
        #expect(model.timeline.isEmpty && model.olderSearch.phase == .looking)
        #expect(model.olderSearch.generation != generation)
    }

    /// Going on where the search ended saves reading everything again.
    @Test func aMessageHiddenByTheUserKeepsTheSearchsPlace() async {
        model.applyBlockedAuthors([blocked])
        install([])
        await model.lookForOlderVisibleMessage()
        install(["bb"])

        model.timelineStore.setHiddenMessageIds([hex("bb")])
        #expect(model.timeline.isEmpty)
        install(["bb"])
        #expect(model.olderSearch.phase == .finished)
    }
}

private extension TimelineItem {
    var sentText: String? {
        guard case .message(let record, _) = kind else { return nil }
        return record.plaintext
    }
}
