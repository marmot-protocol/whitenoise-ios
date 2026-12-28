import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct ConversationDraftStoreTests {
    @Test func groupResetDrainsWritesAndBlocksLateComposerPersistence() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        var release: CheckedContinuation<Void, Never>?
        persistence.beforePersist = { await withCheckedContinuation { release = $0 } }
        store.setDraft(textSnapshot("before reset"), accountRef: "account", groupIdHex: "group")
        let write = Task { await store.flush() }
        try await eventually { release != nil }
        var prepared = false
        let reset = Task {
            await store.pauseForGroupReset(accountRef: "account", groupIdHex: "group")
            prepared = true
        }
        await Task.yield()
        #expect(!prepared)
        store.setDraft(textSnapshot("late view callback"), accountRef: "account", groupIdHex: "group")
        release?.resume()
        await write.value
        await reset.value
        #expect(prepared)
        store.finishGroupReset(accountRef: "account", groupIdHex: "group", succeeded: true)
        #expect(store.summary(accountRef: "account", groupIdHex: "group") == nil)
        #expect(await store.snapshot(accountRef: "account", groupIdHex: "group") == nil)
        #expect(persistence.persistCount == 1)
        // A newly opened, freshly joined group can draft again.
        persistence.beforePersist = nil
        store.setDraft(textSnapshot("after rejoin"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "after rejoin")
    }

    @Test func runtimeUnavailableDraftLoadIsTransientAndSilent() async {
        let persistence = DraftPersistenceProbe()
        persistence.loadError = ForegroundRuntimeMutationError.runtimeUnavailable
        let store = ConversationDraftStore(persistence: persistence)
        #expect(await store.loadSnapshot(accountRef: "account", groupIdHex: "group") == .runtimeUnavailable)
        #expect(store.loadErrorKeys.isEmpty)

        persistence.loadError = nil
        store.setDraft(textSnapshot("saved"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        let retried = ConversationDraftStore(persistence: persistence)
        #expect(
            await retried.loadSnapshot(accountRef: "account", groupIdHex: "group")
                == .loaded(textSnapshot("saved"))
        )
    }

    @Test func otherDraftLoadFailuresAreRecordedAsErrors() async {
        let persistence = DraftPersistenceProbe()
        persistence.loadError = URLError(.cannotOpenFile)
        let store = ConversationDraftStore(persistence: persistence)
        #expect(await store.loadSnapshot(accountRef: "account", groupIdHex: "group") == .failed)
        #expect(store.loadErrorKeys == [ConversationDraftKey(accountRef: "account", groupIdHex: "group")])
        #expect(ConversationDraftLoadResult.classify(CancellationError()) == .cancelled)
    }

    @Test func anUntouchedEmptyComposerIsNotAChangeBeforeHydration() {
        // Ending a message edit restores the empty pre-hydration composer.
        #expect(!ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: false, alreadyChanged: false, composerIsEmpty: true
        ))
        #expect(ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: false, alreadyChanged: false, composerIsEmpty: false
        ))
        // Clearing text the user typed before hydration is still their edit.
        #expect(ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: false, alreadyChanged: true, composerIsEmpty: true
        ))
        #expect(ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: true, alreadyChanged: false, composerIsEmpty: true
        ))
    }

    /// Typing while the draft loads keeps the typed content and every saved
    /// attachment it doesn't already have.
    @Test func aComposerEditedWhileItsDraftLoadsKeepsTheSavedAttachments() {
        func file(_ name: String) -> MediaDraftAttachment {
            MediaDraftAttachment(fileName: name, mediaType: "application/pdf", data: Data(count: 1), dim: nil)
        }
        let saved = file("saved.pdf"), shared = file("both.pdf"), picked = file("picked.pdf")
        let merged = ConversationDraftHydrationGate.attachments(composer: [shared, picked], loaded: [saved, shared])
        #expect(merged.map(\.id) == [saved.id, shared.id, picked.id])

        let full = (0..<MediaDraftProcessor.maxAttachmentCount).map { file("\($0).pdf") }
        #expect(ConversationDraftHydrationGate.attachments(composer: full, loaded: [saved]).count
                <= MediaDraftProcessor.maxAttachmentCount)
    }

    /// A composer keeps the saved draft's files until it has received them,
    /// unless they couldn't be read.
    @Test func onlyAComposerStillWaitingForItsDraftKeepsTheSavedFiles() {
        #expect(ConversationDraftHydrationGate.keepsSavedFiles(isHydrated: false, hydrationFailed: false))
        #expect(!ConversationDraftHydrationGate.keepsSavedFiles(isHydrated: true, hydrationFailed: false))
        #expect(!ConversationDraftHydrationGate.keepsSavedFiles(isHydrated: false, hydrationFailed: true))
    }

    @Test func onlyAnAuthoritativeReadHydratesTheComposer() {
        #expect(ConversationDraftLoadResult.loaded(nil).hydratesComposer)
        #expect(ConversationDraftLoadResult.loaded(textSnapshot("saved")).hydratesComposer)
        #expect(!ConversationDraftLoadResult.failed.hydratesComposer)
        #expect(!ConversationDraftLoadResult.runtimeUnavailable.hydratesComposer)
        #expect(!ConversationDraftLoadResult.cancelled.hydratesComposer)
    }

    @Test func startupReadinessFailuresStaySilentUntilTheFinalAttempt() async {
        let persistence = DraftPersistenceProbe()
        persistence.loadError = MarmotKitError.RuntimeBusy
        let store = ConversationDraftStore(persistence: persistence)
        #expect(await store.loadSnapshot(accountRef: "account", groupIdHex: "group") == .runtimeUnavailable)
        #expect(store.loadErrorKeys.isEmpty)
        // Surfaced on the final attempt, but still transient: the composer keeps
        // the draft's files until a read succeeds.
        #expect(
            await store.loadSnapshot(accountRef: "account", groupIdHex: "group", surfacesTransientFailures: true)
                == .runtimeUnavailable
        )
        #expect(store.loadErrorKeys == [ConversationDraftKey(accountRef: "account", groupIdHex: "group")])

        // A missing client is left to the readiness gate even on the final attempt.
        persistence.loadError = ForegroundRuntimeMutationError.runtimeUnavailable
        #expect(
            await store.loadSnapshot(accountRef: "account", groupIdHex: "group", surfacesTransientFailures: true)
                == .runtimeUnavailable
        )
    }

    @Test func draftLoadRetryIsBoundedAndFlagsTheFinalAttempt() async {
        var finalFlags: [Bool] = []
        var sleeps: [Duration] = []
        let exhausted = await ConversationDraftLoadRetry.run(
            delays: [.milliseconds(1), .milliseconds(2)],
            sleep: { sleeps.append($0) },
            attempt: { isFinal in
                finalFlags.append(isFinal)
                return .runtimeUnavailable
            }
        )
        #expect(exhausted == .runtimeUnavailable)
        #expect(finalFlags == [false, false, true])
        #expect(sleeps == [.milliseconds(1), .milliseconds(2)])

        var attempts = 0
        let recovered = await ConversationDraftLoadRetry.run(
            delays: [.milliseconds(1), .milliseconds(2)],
            sleep: { _ in },
            attempt: { _ in
                attempts += 1
                return attempts == 2 ? .loaded(nil) : .runtimeUnavailable
            }
        )
        #expect(recovered == .loaded(nil))
        #expect(attempts == 2)

        let cancelled = await ConversationDraftLoadRetry.run(
            delays: [.milliseconds(1)],
            sleep: { _ in throw CancellationError() },
            attempt: { _ in .runtimeUnavailable }
        )
        #expect(cancelled == .cancelled)

        var ineligibleAttempts = 0
        let ineligible = await ConversationDraftLoadRetry.run(
            delays: [.milliseconds(1)],
            sleep: { _ in },
            attempt: { _ in
                ineligibleAttempts += 1
                return nil
            }
        )
        #expect(ineligible == nil)
        #expect(ineligibleAttempts == 1)
    }

    @Test func failedGroupResetResumesTheUnsavedDraft() async {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        store.setDraft(textSnapshot("keep this"), accountRef: "account", groupIdHex: "group")
        await store.pauseForGroupReset(accountRef: "account", groupIdHex: "group")
        store.finishGroupReset(accountRef: "account", groupIdHex: "group", succeeded: false)
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "keep this")
    }

    @Test func draftsPersistAcrossStoreInstancesAndStayAccountGroupScoped() async {
        let persistence = DraftPersistenceProbe()
        let first = ConversationDraftStore(persistence: persistence)
        first.setDraft(
            textSnapshot("first account, first group"),
            accountRef: "account-a",
            groupIdHex: "group-a"
        )
        first.setDraft(
            textSnapshot("first account, second group"),
            accountRef: "account-a",
            groupIdHex: "group-b"
        )
        first.setDraft(
            textSnapshot("second account"),
            accountRef: "account-b",
            groupIdHex: "group-a"
        )
        await first.flush()

        let restored = ConversationDraftStore(persistence: persistence)
        await restored.loadIfNeeded(accountRef: "account-a")
        await restored.loadIfNeeded(accountRef: "account-b")

        #expect(
            await restored.snapshot(accountRef: "account-a", groupIdHex: "group-a")
                == textSnapshot("first account, first group")
        )
        #expect(
            await restored.snapshot(accountRef: "account-a", groupIdHex: "group-b")
                == textSnapshot("first account, second group")
        )
        #expect(
            await restored.snapshot(accountRef: "account-b", groupIdHex: "group-a")
                == textSnapshot("second account")
        )
        #expect(await restored.snapshot(accountRef: "account-b", groupIdHex: "group-b") == nil)
    }

    @Test func bindingRoundTripPreservesReplyAndAttachmentPlaintext() async throws {
        let persistence = DraftPersistenceProbe()
        let attachment = MediaDraftAttachment(
            id: UUID().uuidString,
            fileName: "notes.txt",
            mediaType: "text/plain",
            data: Data("private attachment".utf8),
            dim: nil,
            thumbhash: "thumbhash",
            durationSeconds: 1.5,
            waveformSamples: [0.1, 0.4, 0.2]
        )
        let snapshot = ConversationDraftSnapshot(
            canonicalText: "reply with a file",
            replyToMessageIdHex: hex("ab"),
            mediaAttachments: [attachment]
        )

        let first = ConversationDraftStore(persistence: persistence)
        first.setDraft(snapshot, accountRef: "account", groupIdHex: "group")
        await first.flush()

        let restored = ConversationDraftStore(persistence: persistence)
        let hydrated = try #require(
            await restored.snapshot(accountRef: "account", groupIdHex: "group")
        )
        #expect(hydrated == snapshot)
        #expect(restored.summary(accountRef: "account", groupIdHex: "group")?.mediaAttachments.first?
            .plaintextSize == UInt64(attachment.data.count))
    }

    @Test func attachmentsTooLargeForDraftsAreLeftOutOfTheSavedDraft() async throws {
        let persistence = DraftPersistenceProbe()
        let small = MediaDraftAttachment(fileName: "notes.txt", mediaType: "text/plain", data: Data("kept".utf8), dim: nil)
        let atLimit = MediaDraftAttachment(fileName: "short.mov", mediaType: "video/quicktime",
                                           data: Data(count: MediaDraftProcessor.maxDraftAttachmentBytes), dim: nil)
        let large = MediaDraftAttachment(fileName: "long.mov", mediaType: "video/quicktime",
                                         data: Data(count: MediaDraftProcessor.maxDraftAttachmentBytes + 1), dim: nil)
        let store = ConversationDraftStore(persistence: persistence)

        store.setDraft(
            ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil,
                                      mediaAttachments: [small, large, atLimit]),
            accountRef: "account",
            groupIdHex: "group"
        )
        await store.flush()

        let saved = try #require(persistence.draft(accountRef: "account", groupIdHex: "group"))
        #expect(saved.content == "caption")
        #expect(saved.mediaAttachments.map(\.id) == [small.id, atLimit.id])
    }

    @Test func mentionIdentityRoundTripsThroughCanonicalBindingText() throws {
        let npub = try #require(NostrProfileReference.npub(
            fromAccountIdHex: hex("11")
        ))
        let displayState = ComposerMentionDraftState(
            draft: "ask @Alex",
            selectedMentions: [
                ComposerMentionSelection(
                    utf16Location: "ask ".utf16.count,
                    utf16Length: "@Alex".utf16.count,
                    displayName: "Alex",
                    npub: npub
                ),
            ]
        )

        #expect(displayState.canonicalText == "ask @\(npub)")

        let restored = ComposerMentionDraftState(
            canonicalText: displayState.canonicalText,
            mentionDisplayName: { _ in "Alex" }
        )
        #expect(restored == displayState)
    }

    @Test func legacyJSONIsImportedIntoTheBindingAndRemoved() async throws {
        let fixture = makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let npub = try #require(NostrProfileReference.npub(fromAccountIdHex: hex("22")))
        let legacyDocument = """
        {
          "version": 1,
          "entries": [
            {
              "key": { "accountRef": "account", "groupIdHex": "group" },
              "text": "ask @Alex",
              "mentions": [
                {
                  "utf16Location": 4,
                  "utf16Length": 5,
                  "displayName": "Alex",
                  "npub": "\(npub)"
                }
              ],
              "updatedAt": 1
            }
          ]
        }
        """
        try #require(legacyDocument.data(using: .utf8)).write(to: fixture.file)
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(
            persistence: persistence,
            legacyFileURL: fixture.file
        )

        async let firstLoad: Void = store.loadIfNeeded(accountRef: "account")
        async let secondLoad: Void = store.loadIfNeeded(accountRef: "account")
        _ = await (firstLoad, secondLoad)

        #expect(persistence.summaryLoadCount == 1)
        #expect(persistence.persistCount == 1)
        #expect(
            await store.snapshot(accountRef: "account", groupIdHex: "group")?.canonicalText
                == "ask @\(npub)"
        )
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    /// The file also holds the drafts of profiles that haven't been opened since.
    @Test func anOldDraftFileThatCannotBeReadIsNotDeleted() async throws {
        let fixture = makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let entries = ["account", "other"].map {
            #"{"key":{"accountRef":"\#($0)","groupIdHex":"group"},"text":"old","mentions":[],"updatedAt":1}"#
        }
        let legacyDocument = Data(#"{"version":1,"entries":[\#(entries.joined(separator: ","))]}"#.utf8)
        try legacyDocument.write(to: fixture.file)
        func setPermissions(_ permissions: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: fixture.file.path)
        }
        let persistence = DraftPersistenceProbe()
        persistence.beforePersist = { try? setPermissions(0) }
        let store = ConversationDraftStore(persistence: persistence, legacyFileURL: fixture.file)

        await store.loadIfNeeded(accountRef: "account")

        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "old")
        try setPermissions(0o600)
        #expect(try Data(contentsOf: fixture.file) == legacyDocument)
    }

    @Test func blankDraftDeletesTheBindingRowWhileReplyOnlyDraftPersists() async {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        store.setDraft(
            ConversationDraftSnapshot(
                canonicalText: "",
                replyToMessageIdHex: hex("cd"),
                mediaAttachments: []
            ),
            accountRef: "account",
            groupIdHex: "group"
        )
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group") != nil)

        store.setDraft(
            ConversationDraftSnapshot(
                canonicalText: " \n\t ",
                replyToMessageIdHex: nil,
                mediaAttachments: []
            ),
            accountRef: "account",
            groupIdHex: "group"
        )
        await store.flush()

        #expect(persistence.draft(accountRef: "account", groupIdHex: "group") == nil)
        #expect(persistence.deleteCount == 1)
    }

    @Test func flushPersistsTheLatestDebouncedRevisionImmediately() async {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        store.setDraft(textSnapshot("first"), accountRef: "account", groupIdHex: "group")
        store.setDraft(textSnapshot("last keystrokes"), accountRef: "account", groupIdHex: "group")

        await store.flush()

        #expect(
            persistence.draft(accountRef: "account", groupIdHex: "group")?.content
                == "last keystrokes"
        )
        #expect(persistence.persistCount == 1)
    }

    @Test func chatListPreviewProjectsCanonicalMentionsAndSanitizesText() throws {
        let npub = try #require(NostrProfileReference.npub(fromAccountIdHex: hex("33")))
        let preview = ConversationDraftPreview.text(
            from: MessageDraftSummaryFfi(
                groupIdHex: "group",
                content: "  First @\(npub)\u{202E}\nsecond\u{200B}  ",
                replyToMessageIdHex: nil,
                mediaAttachments: [],
                createdAtMs: 1,
                updatedAtMs: 1
            ),
            mentionDisplayName: { _ in "Alice" }
        )

        #expect(preview == "First @Alice second")
    }

    @Test func preparedDraftIsBoundedAndDoesNotExposeAttachmentNames() {
        let draft = ChatListDraftPreviewFfi(text: "  Hello\nworld  ", textTruncated: false, attachmentCount: 2, attachmentKind: .mixed)
        #expect(ConversationDraftPreview.preparedText(draft) == "Hello world")
        let photo = ChatListDraftPreviewFfi(text: "", textTruncated: false, attachmentCount: 1, attachmentKind: .photo)
        #expect(ConversationDraftPreview.preparedText(photo) == L10n.string("Photo"))
        let large = ChatListDraftPreviewFfi(text: String(repeating: "a", count: 1024), textTruncated: true, attachmentCount: 0, attachmentKind: nil)
        #expect(ConversationDraftPreview.preparedText(large).count <= ConversationDraftPreview.maximumLength + 1)
    }

    @Test func aSendTapClearsTheComposerWithoutDeletingTheDraftItStillHasToClaim() async {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        store.setDraft(textSnapshot("first message"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "first message")

        // Send tap: the slot is claimed synchronously, then the composer clears
        // so its bubble can be staged before the draft round-trip runs.
        store.beginQueuedSend(accountRef: "account", groupIdHex: "group")
        store.setDraft(textSnapshot(""), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "first message")

        // The next message typed while that send is still queued waits for
        // its claim, then becomes the draft.
        store.setDraft(textSnapshot("second message"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "first message")
        #expect(await store.snapshot(accountRef: "account", groupIdHex: "group")?.canonicalText == "second message")
        // No MDK selection here, so the claim itself is refused after the write.
        _ = try? await store.prepareSend(textSnapshot("first message"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "second message")
    }

    /// Send waits for a running write (a large attachment's copy can take a
    /// while). Text typed meanwhile is the next message: the write Send claims
    /// holds what was tapped, and the typed text stays a draft.
    @Test func textTypedWhileSendWaitsIsNotSentInPlaceOfTheSubmission() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        var release: CheckedContinuation<Void, Never>?
        persistence.beforePersist = { await withCheckedContinuation { release = $0 } }
        store.setDraft(textSnapshot("earlier"), accountRef: "account", groupIdHex: "group")
        let running = Task { await store.flush() }
        try await eventually { release != nil }
        persistence.beforePersist = nil

        store.beginQueuedSend(accountRef: "account", groupIdHex: "group")
        store.setDraft(textSnapshot(""), accountRef: "account", groupIdHex: "group")
        store.setDraft(textSnapshot("next message"), accountRef: "account", groupIdHex: "group")
        let send = Task {
            try await store.prepareSend(textSnapshot("submitted"), accountRef: "account", groupIdHex: "group")
        }
        release?.resume()
        await running.value
        // No MDK selection here, so the claim itself is refused after the write.
        _ = try? await send.value

        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "submitted")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "next message")
    }

    @Test func textRestoredAfterAnAttachmentRejectionSurvivesReopeningTheConversation() async {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        let rejected = MediaDraftAttachment(fileName: "big.pdf", mediaType: "application/pdf", data: Data(count: 1_024), dim: nil)
        store.setDraft(
            ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [rejected]),
            accountRef: "account",
            groupIdHex: "group"
        )
        await store.flush()

        store.beginQueuedSend(accountRef: "account", groupIdHex: "group")
        store.setDraft(textSnapshot(""), accountRef: "account", groupIdHex: "group")
        _ = try? await store.prepareSend(
            ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil, mediaAttachments: [rejected]),
            accountRef: "account", groupIdHex: "group"
        )
        await store.finishSend(accountRef: "account", groupIdHex: "group", accepted: false)
        store.setDraft(textSnapshot("caption"), accountRef: "account", groupIdHex: "group")
        await store.flush()

        let reopened = await ConversationDraftStore(persistence: persistence)
            .snapshot(accountRef: "account", groupIdHex: "group")
        #expect(reopened?.canonicalText == "caption")
        #expect(reopened?.mediaAttachments.isEmpty == true)
    }

    // MARK: Custom emoji sends (no draft revision)

    /// One conversation screen's submitter; every screen for the chat shares
    /// the store's claim.
    private func customEmojiSubmitter(
        store: ConversationDraftStore,
        sent: @escaping () -> Void = {},
        release: @escaping (CheckedContinuation<Void, Never>) -> Void
    ) -> CustomEmojiComposerSubmitter {
        CustomEmojiComposerSubmitter(
            send: { _, _, _ in
                sent()
                await withCheckedContinuation { release($0) }
                return []
            },
            claim: { submitted in
                store.beginUnrevisionedSend(submitted.draft, accountRef: submitted.accountRef,
                                            groupIdHex: submitted.groupIdHex)
            },
            finish: { claim, submitted, accepted in
                await store.finishUnrevisionedSend(claim, accepted: accepted, accountRef: submitted.accountRef,
                                                   groupIdHex: submitted.groupIdHex)
            },
            storeSentBytes: { _, _ in },
            cacheGeneration: { 0 }
        )
    }

    private func customEmojiSubmission(_ draft: ConversationDraftSnapshot) -> CustomEmojiSubmittedDraft {
        CustomEmojiSubmittedDraft(accountRef: "account", groupIdHex: "group", text: draft.canonicalText,
                                  replyTargetId: draft.replyToMessageIdHex, draft: draft)
    }

    @Test func acceptedCustomEmojiSendClearsTheSavedDraftEvenAfterTheChatClosed() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        let typed = textSnapshot("yay :party: ")
        store.setDraft(typed, accountRef: "account", groupIdHex: "group")
        var release: CheckedContinuation<Void, Never>?
        let submitter = customEmojiSubmitter(store: store) { release = $0 }
        let send = Task { await submitter.submit(customEmojiSubmission(typed), emoji: []) }
        try await eventually { release != nil }
        // Leaving the chat mid-upload persists the still-visible draft.
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "yay :party: ")
        release?.resume()
        #expect(await send.value)

        // Nothing observes the closed view, yet the accepted text is gone.
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group") == nil)
        let reopened = ConversationDraftStore(persistence: persistence)
        #expect(await reopened.snapshot(accountRef: "account", groupIdHex: "group") == nil)
    }

    @Test func aChatReopenedMidSendCannotSendAgainAndDoesNotResaveTheAcceptedText() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        let typed = textSnapshot("yay :party:")
        store.setDraft(typed, accountRef: "account", groupIdHex: "group")
        await store.flush()
        var sends = 0
        var release: CheckedContinuation<Void, Never>?
        let first = customEmojiSubmitter(store: store, sent: { sends += 1 }) { release = $0 }
        let send = Task { await first.submit(customEmojiSubmission(typed), emoji: []) }
        try await eventually { release != nil }

        // The chat was closed and reopened: a new screen restores the draft
        // while the first send is still uploading.
        #expect(await store.snapshot(accountRef: "account", groupIdHex: "group") == typed)
        #expect(store.isUnrevisionedSendInFlight(accountRef: "account", groupIdHex: "group"))
        let reopened = customEmojiSubmitter(store: store, sent: { sends += 1 }) { _ in }
        #expect(!(await reopened.submit(customEmojiSubmission(typed), emoji: [])))
        #expect(sends == 1)

        release?.resume()
        #expect(await send.value)
        #expect(!store.isUnrevisionedSendInFlight(accountRef: "account", groupIdHex: "group"))
        // The reopened composer learns what was accepted so it can clear itself.
        #expect(store.acceptedUnrevisionedSend(accountRef: "account", groupIdHex: "group")?.submitted == typed)
        #expect(store.isAcceptedUnrevisionedSend(typed, accountRef: "account", groupIdHex: "group"))

        // If it disappears still showing the sent text, that text is not saved back.
        store.setDraft(typed, accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group") == nil)

        // Typing something else afterwards is an ordinary draft again.
        store.setDraft(textSnapshot("new"), accountRef: "account", groupIdHex: "group")
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "new")
        #expect(store.acceptedUnrevisionedSend(accountRef: "account", groupIdHex: "group") == nil)
    }

    @Test func draftEditedAfterACustomEmojiSubmitSurvivesAcceptance() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        let typed = textSnapshot("yay :party:")
        store.setDraft(typed, accountRef: "account", groupIdHex: "group")
        await store.flush()
        var release: CheckedContinuation<Void, Never>?
        let submitter = customEmojiSubmitter(store: store) { release = $0 }
        let send = Task { await submitter.submit(customEmojiSubmission(typed), emoji: []) }
        try await eventually { release != nil }
        store.setDraft(textSnapshot("yay :party: and more"), accountRef: "account", groupIdHex: "group")
        release?.resume()
        #expect(await send.value)
        await store.flush()
        #expect(persistence.draft(accountRef: "account", groupIdHex: "group")?.content == "yay :party: and more")
    }

    @Test func replyChangedDuringACustomEmojiSendKeepsTheSavedDraft() async throws {
        let persistence = DraftPersistenceProbe()
        let store = ConversationDraftStore(persistence: persistence)
        let parent = String(repeating: "ab", count: 32)
        let typed = ConversationDraftSnapshot(canonicalText: "yay :party:", replyToMessageIdHex: parent, mediaAttachments: [])
        store.setDraft(typed, accountRef: "account", groupIdHex: "group")
        await store.flush()
        var release: CheckedContinuation<Void, Never>?
        let submitter = customEmojiSubmitter(store: store) { release = $0 }
        let send = Task { await submitter.submit(customEmojiSubmission(typed), emoji: []) }
        try await eventually { release != nil }
        // The reply was cancelled while uploading; the text is unchanged.
        store.setDraft(textSnapshot("yay :party:"), accountRef: "account", groupIdHex: "group")
        release?.resume()
        #expect(await send.value)
        await store.flush()
        let saved = persistence.draft(accountRef: "account", groupIdHex: "group")
        #expect(saved?.content == "yay :party:")
        #expect(saved?.replyToMessageIdHex == nil)
    }

    private func textSnapshot(_ text: String) -> ConversationDraftSnapshot {
        ConversationDraftSnapshot(
            canonicalText: text,
            replyToMessageIdHex: nil,
            mediaAttachments: []
        )
    }

    private func makeFixture() -> (root: URL, file: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "ConversationDraftStoreTests-\(UUID().uuidString)",
                isDirectory: true
            )
        return (root, root.appendingPathComponent("drafts.json"))
    }
}

@MainActor
@Suite(.serialized, .marmotRuntimeConcurrencyLimit)
struct ConversationDraftStoreBindingTests {
    /// MDK keeps what a save leaves out, so an attachment removed from the
    /// composer must leave the saved draft, while the others stay.
    @Test func anAttachmentRemovedInTheComposerLeavesTheSavedDraft() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftRemovalTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Draft removal did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(accountRef: account.label, name: "Drafts",
                memberRefs: [], options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0))
                .requireCreated().groupIdHex
            let kept = MediaDraftAttachment(fileName: "kept.txt", mediaType: "text/plain", data: Data("kept".utf8), dim: nil)
            let removed = MediaDraftAttachment(fileName: "removed.txt", mediaType: "text/plain", data: Data("gone".utf8), dim: nil)
            @MainActor func save(_ attachments: [MediaDraftAttachment]) async {
                store.setDraft(ConversationDraftSnapshot(canonicalText: "caption", replyToMessageIdHex: nil,
                                                         mediaAttachments: attachments),
                               accountRef: account.label, groupIdHex: groupIdHex)
                await store.flush()
            }
            func savedIDs() async throws -> [String]? {
                try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
                    .draft?.mediaAttachments.map(\.id)
            }

            await save([kept, removed])
            #expect(try await savedIDs() == [kept.id, removed.id])
            await save([kept])
            #expect(try await savedIDs() == [kept.id])
        }
    }

    /// Where `withRepliedChat` has its stores keep replies.
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func repliesMDKDidNotStoreBecomeTheChatsDraftOnce() async throws {
        try await withRepliedChat { client, launch, chat in
            let store = launch()
            for text in ["first", "second"] {
                await store.endReply(store.beginReply(text, accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))
            }

            #expect(await text(in: store, of: chat) == "first\nsecond")
            let saved = try await client.selectedMessageDraft(accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)
            #expect(saved.draft?.content == "first\nsecond")

            // Once the user deletes it, it doesn't come back.
            setDraft("", in: store, of: chat)
            await store.flush()
            #expect(await text(in: launch(), of: chat) == nil)
        }
    }

    /// The chat can be opened while its reply is still being sent.
    @Test func aReplyBeingSentIsNotADraftYet() async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            let reply = store.beginReply("reply", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)
            #expect(await text(in: store, of: chat) == nil)

            let generation = store.unsentReplyGeneration
            await store.endReply(reply)
            #expect(store.unsentReplyGeneration != generation)
            #expect(await text(in: store, of: chat) == "reply")
        }
    }

    @Test func aReplyMDKDidNotStoreLeavesTheChatsDraftAlone() async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            setDraft("draft", in: store, of: chat)
            await store.flush()
            await store.endReply(store.beginReply("reply", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))

            #expect(await text(in: launch(), of: chat) == "draft")
        }
    }

    /// The user can have deleted the chat's draft a moment ago.
    @Test func aReplyTakesThePlaceOfADraftBeingDeleted() async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            setDraft("draft", in: store, of: chat)
            await store.flush()
            setDraft("", in: store, of: chat)
            await store.endReply(store.beginReply("reply", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))

            #expect(await text(in: store, of: chat) == "reply")
            #expect(await text(in: launch(), of: chat) == "reply")
        }
    }

    /// iOS can end the app between MDK storing a reply and its copy being removed.
    @Test func aReplyMDKStoredIsNotOfferedAgain() async throws {
        try await withRepliedChat { client, launch, chat in
            let reply = launch().beginReply("sent", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)
            _ = try await client.sendTextWithClientToken(
                accountRef: chat.accountRef, groupIdHex: chat.groupIdHex, text: "sent", clientToken: reply.clientToken)

            #expect(await text(in: launch(), of: chat) == nil)
        }
    }

    /// As when the drafts are read while the phone is still locked.
    @Test(arguments: [true, false])
    func aReplyThatCannotBeReadYetIsReadLater(hidesItsDirectory: Bool) async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            await store.endReply(store.beginReply("reply", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))
            let file = try #require(replyFiles().first)
            let hidden = hidesItsDirectory ? file.deletingLastPathComponent() : file
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: hidden.path)
            #expect(await text(in: store, of: chat) == nil)

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hidden.path)
            #expect(await text(in: store, of: chat) == "reply")
        }
    }

    /// Its notifications can still be there after a profile was removed.
    @Test func aReplyForARemovedProfileIsNotKept() async throws {
        try await withRepliedChat { client, launch, chat in
            let store = launch()
            let state = AppState.test(
                client: client, notifications: .test(notificationRequestScheduler: { _ in }),
                conversationDraftStore: store)
            state.setPhase(.ready)
            state.setAppSceneActive(true)
            let route = LocalNotificationRoute(
                accountRef: "removed", groupIdHex: chat.groupIdHex, notificationKey: "removed", messageIdHex: nil)

            await state.performNotificationAction(.reply(route, text: "private"))
            #expect(replyFiles().isEmpty)
        }
    }

    /// It may also never be sent, or be left by a wipe that couldn't remove it.
    @Test func readingTheProfilesRemovesTheRepliesOfThoseThatAreGone() async throws {
        try await withRepliedChat { client, launch, chat in
            let store = launch()
            for account in ["removed", chat.accountRef] {
                await store.endReply(store.beginReply("reply", accountRef: account, groupIdHex: chat.groupIdHex))
            }
            let state = AppState.test(client: client, conversationDraftStore: store)
            state.setPhase(.ready)
            state.setAppSceneActive(true)

            try await state.refreshAccounts(refreshUnreadSummaries: false)
            #expect(replyFiles().count == 1)
            #expect(await text(in: launch(), of: chat) == "reply")
        }
    }

    @Test func aReplyLongerThanADraftCanBeIsCut() async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            let typed = String(repeating: "x", count: ContentSanitizer.maxMessageLength * 65)
            await store.endReply(store.beginReply(typed, accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))

            let kept = try #require(await text(in: store, of: chat))
            #expect(!kept.isEmpty && kept.count < typed.count)
        }
    }

    @Test func aReplyToADeletedChatDoesNotHoldBackTheOthers() async throws {
        try await withRepliedChat { _, launch, chat in
            let store = launch()
            await store.endReply(store.beginReply("gone", accountRef: chat.accountRef, groupIdHex: hex("ee")))
            await store.endReply(store.beginReply("kept", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex))

            #expect(await text(in: store, of: chat) == "kept")
        }
    }

    @Test func aRemovedProfileLeavesNoReplies() async throws {
        try await withRepliedChat { _, launch, chat in
            _ = launch().beginReply("private", accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)
            #expect(await launch().removeDrafts(accountRef: chat.accountRef))

            #expect(await text(in: launch(), of: chat) == nil)
        }
    }

    private func replyFiles() -> [URL] {
        (FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "json" }
    }

    private func text(in store: ConversationDraftStore, of chat: ConversationDraftKey) async -> String? {
        await store.snapshot(accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)?.canonicalText
    }

    private func setDraft(_ text: String, in store: ConversationDraftStore, of chat: ConversationDraftKey) {
        store.setDraft(
            ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: []),
            accountRef: chat.accountRef, groupIdHex: chat.groupIdHex)
    }

    /// A chat in real MDK. Each `launch` is a store as after a new start of the app.
    private func withRepliedChat(
        _ body: @MainActor (
            _ client: MarmotClient, _ launch: @MainActor () -> ConversationDraftStore, _ chat: ConversationDraftKey
        ) async throws -> Void
    ) async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Keeping a reply did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label, name: "Replies", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            defer { try? FileManager.default.removeItem(at: directory) }
            var states: [AppState] = []
            try await body(client, {
                let store = ConversationDraftStore(legacyFileURL: directory.appendingPathComponent("drafts.json"))
                let state = AppState.test(client: client, conversationDraftStore: store)
                state.setPhase(.ready)
                states.append(state)
                return store
            }, ConversationDraftKey(accountRef: account.label, groupIdHex: groupIdHex))
        }
    }

    /// An id never names other bytes, so different ones here show whether a
    /// save sent them again.
    @Test func typingDoesNotSaveTheAttachmentsAgain() async throws {
        try await withTestClient { client in
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Saving a draft did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(accountRef: account.label, name: "Drafts",
                memberRefs: [], options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0))
                .requireCreated().groupIdHex
            func photo(_ id: String, _ bytes: String) -> MediaDraftAttachment {
                MediaDraftAttachment(id: id, fileName: "\(id).jpg", mediaType: "image/jpeg", data: Data(bytes.utf8), dim: nil)
            }
            /// The caption, then each photo's bytes, as MDK holds them after the save.
            @MainActor func save(_ caption: String, _ photos: [MediaDraftAttachment]) async throws -> [String] {
                store.setDraft(
                    ConversationDraftSnapshot(canonicalText: caption, replyToMessageIdHex: nil, mediaAttachments: photos),
                    accountRef: account.label, groupIdHex: groupIdHex)
                await store.flush()
                let selected = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
                let saved = try #require(try await client.hydrateSelectedDraft(accountRef: account.label, selected: selected))
                return [saved.content] + saved.mediaAttachments.map { String(decoding: $0.plaintext, as: UTF8.self) }
            }

            #expect(try await save("a", [photo("1", "one")]) == ["a", "one"])
            #expect(try await save("ab", [photo("1", "again")]) == ["ab", "one"])
            // A new one still arrives, and in its place.
            #expect(try await save("ab", [photo("2", "two"), photo("1", "again")]) == ["ab", "two", "one"])
        }
    }

    @Test func restoringDraftAttachmentsPreservesExactStoredIDsAcrossCaseAndFormat() async throws {
        let lowercaseUUID = "550e8400-e29b-41d4-a716-446655440000"
        let nonUUID = "external-attachment-1"
        let restored = try await MediaDraftProcessor.restoredDraftAttachments(from: [
            MessageDraftAttachmentFfi(
                id: lowercaseUUID, fileName: "a.txt", mediaType: "text/plain",
                plaintext: Data("alpha".utf8), dim: nil, thumbhash: nil,
                durationSeconds: nil, waveformSamples: []
            ),
            MessageDraftAttachmentFfi(
                id: nonUUID, fileName: "b.txt", mediaType: "text/plain",
                plaintext: Data("beta".utf8), dim: nil, thumbhash: nil,
                durationSeconds: nil, waveformSamples: []
            ),
        ])

        #expect(restored.map(\.messageDraftAttachment.id) == [lowercaseUUID, nonUUID])
        let restoredNonUUID = try #require(restored.first { $0.messageDraftAttachment.id == nonUUID })
        #expect(MediaDraftAttachment(retrying: restoredNonUUID.displayItem)?.messageDraftAttachment.id == nonUUID)
        let inputs = MessageDraftAttachmentInputs.inputs(
            for: restored,
            retainedIDs: [lowercaseUUID, nonUUID],
            removingUnnamed: [lowercaseUUID, nonUUID]
        )
        let retained = inputs.compactMap { input -> String? in
            if case .retained(let id) = input { return id }
            return nil
        }
        #expect(retained == [lowercaseUUID, nonUUID])
        #expect(inputs.count == 2)
    }

    @Test func retryingAFailedDraftSendConsumesOnlyItsUnchangedRevisionAndPreservesNewerIdenticalDraft() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftRetryTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Draft retry did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(accountRef: account.label, name: "Retry",
                memberRefs: [], options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0))
                .requireCreated().groupIdHex

            var failDraftSend = true
            var calls = ComposerMarmotCalls.live
            calls.sendDraft = { appState, accountRef, revision, attachments, token in
                if failDraftSend {
                    throw MarmotKitError.Runtime(details: "relay disconnected")
                }
                return try await ComposerMarmotCalls.live.sendDraft(appState, accountRef, revision, attachments, token)
            }
            var statusIsUnreadable = false
            calls.localSendStatus = { appState, accountRef, groupIdHex, token in
                if statusIsUnreadable { throw MarmotKitError.Runtime(details: "database is locked") }
                return try await ComposerMarmotCalls.live.localSendStatus(appState, accountRef, groupIdHex, token)
            }
            let timelineStore = TimelineStore(appState: state, groupIdHex: groupIdHex)
            let composer = ComposerModel(appState: state, groupIdHex: groupIdHex, timelineStore: timelineStore, marmotCalls: calls)
            composer.canSendMessages = { true }
            composer.canSendMediaAttachments = { true }
            composer.isOnline = { true }

            // Unchanged draft revision: retry claims and atomically consumes it.
            let firstDraft = ConversationDraftSnapshot(canonicalText: "retry this draft", replyToMessageIdHex: nil, mediaAttachments: [])
            let firstRevision = try await store.prepareSend(firstDraft, accountRef: account.label, groupIdHex: groupIdHex)
            let staged = try #require(composer.stage(text: "retry this draft"))
            await composer.submit(staged, draftRevision: firstRevision) { accepted in
                await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
            }
            #expect(timelineStore.failedTransientRecord(rowId: "msg:\(staged.tempId)") != nil)
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft?.content == "retry this draft")

            failDraftSend = false
            #expect(await composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)"))
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft == nil)

            // The same if MDK couldn't say at first whether it took the send.
            // Other text: MDK refuses the same message twice in one second.
            failDraftSend = true
            statusIsUnreadable = true
            let unsettledDraft = ConversationDraftSnapshot(canonicalText: "retry this one too", replyToMessageIdHex: nil, mediaAttachments: [])
            let unsettledRevision = try await store.prepareSend(unsettledDraft, accountRef: account.label, groupIdHex: groupIdHex)
            let unsettled = try #require(composer.stage(text: "retry this one too"))
            await composer.submit(unsettled, draftRevision: unsettledRevision) { accepted in
                await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
            }
            #expect(timelineStore.failedTransientRecord(rowId: "msg:\(unsettled.tempId)") == nil)
            statusIsUnreadable = false
            await composer.settleUnknownSends()
            failDraftSend = false
            #expect(await composer.retryFailedTransientSend(rowId: "msg:\(unsettled.tempId)"))
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft == nil)

            // Newer revision with identical text: after "OK" fails, the user composes and saves
            // another "OK" under a newer revision. Retrying the failed bubble must not consume it.
            failDraftSend = true
            let okDraft = ConversationDraftSnapshot(canonicalText: "OK", replyToMessageIdHex: nil, mediaAttachments: [])
            let okRevision = try await store.prepareSend(okDraft, accountRef: account.label, groupIdHex: groupIdHex)
            let failedOk = try #require(composer.stage(text: "OK"))
            await composer.submit(failedOk, draftRevision: okRevision) { accepted in
                await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
            }
            #expect(timelineStore.failedTransientRecord(rowId: "msg:\(failedOk.tempId)") != nil)

            // Save a newer revision whose content ends up identical ("OK").
            store.setDraft(ConversationDraftSnapshot(canonicalText: "OK!", replyToMessageIdHex: nil, mediaAttachments: []),
                           accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            store.setDraft(okDraft, accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()

            failDraftSend = false
            #expect(await composer.retryFailedTransientSend(rowId: "msg:\(failedOk.tempId)"))
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft?.content == "OK")
        }
    }

    @Test func aNewDraftSendQueuedDuringADraftClaimingRetrySucceedsWithoutConflict() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftRetryQueueTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Queued send during retry did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(accountRef: account.label, name: "Queue",
                memberRefs: [], options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0))
                .requireCreated().groupIdHex
            let groupRecord = group(name: "Queue", id: groupIdHex)

            let retryEntered = TestLatch()
            let releaseRetry = TestLatch()
            var draftAttempt = 0
            var calls = ComposerMarmotCalls.live
            calls.sendDraft = { appState, accountRef, revision, attachments, token in
                draftAttempt += 1
                if draftAttempt == 1 {
                    throw MarmotKitError.Runtime(details: "relay disconnected")
                }
                if draftAttempt == 2 {
                    retryEntered.signal()
                    try await releaseRetry.wait()
                }
                return try await ComposerMarmotCalls.live.sendDraft(appState, accountRef, revision, attachments, token)
            }
            let viewModel = ConversationViewModel(
                appState: state,
                group: groupRecord,
                durableRetryOperations: ConversationViewModel.DurableRetryOperations(
                    isOnline: { true },
                    catchUp: { _ in },
                    converge: { client, accountRef, groupIdHex in
                        try await client.retryGroupConvergence(accountRef: accountRef, groupIdHex: groupIdHex)
                    },
                    sleep: { _ in },
                    readRow: ConversationViewModel.DurableRetryOperations.live.readRow
                ),
                composerMarmotCalls: calls
            )
            viewModel.composer.canSendMessages = { true }

            let firstDraft = ConversationDraftSnapshot(canonicalText: "first", replyToMessageIdHex: nil, mediaAttachments: [])
            let firstRevision = try await store.prepareSend(firstDraft, accountRef: account.label, groupIdHex: groupIdHex)
            let firstStaged = try #require(viewModel.stagePreparedSend(text: "first", attachments: [], replyTargetMessageIdHex: nil))
            _ = await viewModel.submitStagedSend(firstStaged, draftRevision: firstRevision) { accepted in
                await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
            }
            #expect(viewModel.timelineStore.failedTransientRecord(rowId: "msg:\(firstStaged.tempId)") != nil)

            // Start retrying the failed draft send; pause while it holds `sendingKeys`.
            let retryTask = Task { @MainActor in
                await viewModel.retryFailedSend(rowId: "msg:\(firstStaged.tempId)")
            }
            try await retryEntered.wait()

            // While the retry holds the draft lock, queue a new draft send the same way ConversationView does.
            let secondDraft = ConversationDraftSnapshot(canonicalText: "second", replyToMessageIdHex: nil, mediaAttachments: [])
            let secondStaged = try #require(viewModel.stagePreparedSend(text: "second", attachments: [], replyTargetMessageIdHex: nil))
            store.beginQueuedSend(accountRef: account.label, groupIdHex: groupIdHex)
            var secondFailed = false
            let secondTask = viewModel.enqueueStagedSubmission(hasAttachments: false) {
                do {
                    let revision = try await store.prepareSend(secondDraft, accountRef: account.label, groupIdHex: groupIdHex)
                    _ = await viewModel.submitStagedSend(secondStaged, draftRevision: revision) { accepted in
                        await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
                    }
                } catch {
                    secondFailed = true
                    viewModel.failStagedSend(secondStaged)
                }
            }

            releaseRetry.signal()
            await retryTask.value
            await secondTask.value

            #expect(!secondFailed)
            #expect(draftAttempt == 3)
            #expect(viewModel.timelineStore.failedTransientRecord(rowId: "msg:\(firstStaged.tempId)") == nil)
            #expect(viewModel.timelineStore.failedTransientRecord(rowId: "msg:\(secondStaged.tempId)") == nil)
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft == nil)
        }
    }

    @Test func retryingAFailedMultiImageDraftSendClaimsMatchingDraftAndReusesUploadsUntilEpochStale() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "MultiImageRetryTests.\(UUID())"))
            let store = ConversationDraftStore(legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let state = AppState.test(client: client, conversationDraftStore: store,
                accountDefaults: defaults, erasureDefaults: defaults)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Multi-image retry did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(accountRef: account.label, name: "Album Retry",
                memberRefs: [], options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0))
                .requireCreated().groupIdHex
            let mediaVersion = EncryptedMediaVersionFfi.v2

            let photoA = MediaDraftAttachment(fileName: "a.jpg", mediaType: "image/jpeg", data: Data("photo-a".utf8), dim: "10x10")
            let photoB = MediaDraftAttachment(fileName: "b.jpg", mediaType: "image/jpeg", data: Data("photo-b".utf8), dim: "10x10")
            let hashA = await MediaPlaintextHash.digest(photoA.data)
            let hashB = await MediaPlaintextHash.digest(photoB.data)
            func ref(for attachment: MediaDraftAttachment, sha: String) -> MediaAttachmentReferenceFfi {
                MediaAttachmentReferenceFfi(
                    locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/\(sha)")],
                    ciphertextSha256: sha, plaintextSha256: sha,
                    nonceHex: String(repeating: "2", count: 24),
                    fileName: attachment.fileName, mediaType: attachment.mediaType,
                    version: mediaVersion, sourceEpoch: 0, dim: attachment.dim, thumbhash: nil
                )
            }

            var uploadCalls = 0
            var draftTokens: [String] = []
            var sentReferenceSets: [[MediaAttachmentReferenceFfi]] = []
            var draftSendError: Error? = MarmotKitError.Runtime(details: "relay disconnected")
            var calls = ComposerMarmotCalls.live
            calls.uploadMedia = { _, _, _, request, _ in
                uploadCalls += 1
                let refs = request.attachments.map { req in
                    let isA = req.fileName == photoA.fileName
                    return MediaUploadAttachmentResultFfi(
                        reference: ref(for: isA ? photoA : photoB, sha: isA ? hashA : hashB),
                        encryptedSizeBytes: UInt64((isA ? photoA : photoB).data.count + 16)
                    )
                }
                return MediaUploadSubmissionFfi(
                    upload: MediaUploadResultFfi(attachments: refs, sent: nil),
                    acceptance: nil
                )
            }
            calls.sendDraft = { _, _, _, attachments, token in
                draftTokens.append(token)
                sentReferenceSets.append(attachments)
                if let error = draftSendError {
                    throw error
                }
                return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("aa"))
            }

            let timelineStore = TimelineStore(appState: state, groupIdHex: groupIdHex)
            let composer = ComposerModel(appState: state, groupIdHex: groupIdHex, timelineStore: timelineStore, marmotCalls: calls)
            composer.canSendMessages = { true }
            composer.canSendMediaAttachments = { true }
            composer.isOnline = { true }
            composer.currentGroupEpoch = { 0 }

            let album = ConversationDraftSnapshot(canonicalText: "two photos", replyToMessageIdHex: nil, mediaAttachments: [photoA, photoB])
            let revision = try await store.prepareSend(album, accountRef: account.label, groupIdHex: groupIdHex)
            let staged = try #require(composer.stage(text: "two photos", attachments: [photoA, photoB]))
            await composer.submit(staged, draftRevision: revision) { accepted in
                await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: accepted)
            }
            #expect(uploadCalls == 1)
            #expect(draftTokens == [staged.clientToken])
            #expect(timelineStore.failedTransientRecord(rowId: "msg:\(staged.tempId)") != nil)

            // Retry after a transient failure claims the matching saved draft,
            // reuses the already-uploaded references (0 re-uploads), and reuses the client token.
            // Returning MediaReferenceStaleEpoch must invalidate the cached references for the next retry.
            draftSendError = MarmotKitError.MediaReferenceStaleEpoch(sourceEpoch: 0, currentEpoch: 1)
            #expect(await composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)"))
            #expect(uploadCalls == 1)
            #expect(draftTokens == [staged.clientToken, staged.clientToken])
            try #require(sentReferenceSets.count == 2)
            #expect(sentReferenceSets[1] == sentReferenceSets[0])

            // After MediaReferenceStaleEpoch, the next retry must re-upload fresh references instead of reusing stale ones.
            draftSendError = nil
            #expect(await composer.retryFailedTransientSend(rowId: "msg:\(staged.tempId)"))
            #expect(timelineStore.failedTransientRecord(rowId: "msg:\(staged.tempId)") == nil)
            #expect(uploadCalls == 2)
            #expect(draftTokens == [staged.clientToken, staged.clientToken, staged.clientToken])
        }
    }

    @Test func draftConflictReconciliationAllowsSafeRebaseAndPreservesCompetingEdits() {
        func content(
            _ text: String,
            reply: String? = nil,
            attachments: [SelectedMessageDraftAttachmentFfi] = []
        ) -> SelectedMessageDraftContentFfi {
            SelectedMessageDraftContentFfi(
                groupIdHex: "group",
                content: text,
                replyToMessageIdHex: reply,
                mediaAttachments: attachments,
                createdAtMs: 1,
                updatedAtMs: 2
            )
        }
        let file = MediaDraftAttachment(
            id: "att-1",
            fileName: "doc.txt",
            mediaType: "text/plain",
            data: Data("hello".utf8),
            dim: nil
        )
        let storedFile = SelectedMessageDraftAttachmentFfi(
            id: file.id,
            fileName: file.fileName,
            mediaType: file.mediaType,
            plaintextSize: UInt64(file.data.count),
            dim: nil,
            thumbhash: nil,
            durationSeconds: nil,
            waveformSamples: [],
            fileBacked: false
        )
        let localSnapshot = ConversationDraftSnapshot(
            canonicalText: "local edit",
            replyToMessageIdHex: hex("11"),
            mediaAttachments: [file]
        )

        // Authoritatively empty saved draft (e.g. consumed by send): delete is already satisfied, save retries once.
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("before"),
            fresh: nil,
            intent: .delete(keepsSavedFiles: false)
        ) == .alreadySatisfied)
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("before"),
            fresh: nil,
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .retryOnFresh)

        // Identical saved content under a bumped revision: safe single retry.
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base", reply: hex("11"), attachments: [storedFile]),
            fresh: content("base", reply: hex("11"), attachments: [storedFile]),
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .retryOnFresh)

        // Fresh state already matches the pending save exactly (when not keeping unnamed files).
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base"),
            fresh: content("local edit", reply: hex("11"), attachments: [storedFile]),
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .alreadySatisfied)

        // Competing text, reply target, or attachment changes must surface a genuine conflict.
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base"),
            fresh: content("other device edit"),
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .conflict)
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base", reply: hex("11")),
            fresh: content("base", reply: hex("22")),
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .conflict)
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base"),
            fresh: content("base", attachments: [storedFile]),
            intent: .save(localSnapshot, keepsSavedFiles: false)
        ) == .conflict)
        #expect(ConversationDraftConflictReconciliation.decide(
            previous: content("base"),
            fresh: content("other device edit"),
            intent: .delete(keepsSavedFiles: false)
        ) == .conflict)
    }

    /// The composer reports that it was cleared a moment after the tap. The
    /// photo can claim the draft in between.
    @Test(arguments: [true, false])
    func aTextSentBesideAPhotoLeavesThePhotosDraftAlone(isTypedBeforeTheClaim: Bool) async throws {
        try await withOwnChat { client, appState, key in
            let store = appState.conversationDraftStore
            let file = MediaDraftAttachment(fileName: "a.jpg", mediaType: "image/jpeg", data: Data("photo".utf8), dim: nil)
            let photo = ConversationDraftSnapshot(canonicalText: "", replyToMessageIdHex: nil, mediaAttachments: [file])
            @MainActor func setText(_ text: String) {
                store.setDraft(
                    ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: []),
                    accountRef: key.accountRef, groupIdHex: key.groupIdHex)
            }
            @MainActor func sendText() {
                setText("Look")
                #expect(store.isHeldBySend(accountRef: key.accountRef, groupIdHex: key.groupIdHex))
                store.discardTypedDuringSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
            }
            store.beginQueuedSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
            if isTypedBeforeTheClaim { sendText() }
            _ = try await store.prepareSend(photo, accountRef: key.accountRef, groupIdHex: key.groupIdHex)
            if !isTypedBeforeTheClaim { sendText() }
            setText("")

            await store.finishSend(accountRef: key.accountRef, groupIdHex: key.groupIdHex, accepted: false)
            await store.flush()
            let draft = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex).draft
            #expect(draft?.content == "")
            #expect(draft?.mediaAttachments.map(\.id) == [file.id])
        }
    }

    @Test func acceptedSendWithFailedPostSendRefreshClearsStaleRevisionForSequentialSends() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftPostSendRefreshTests.\(UUID())"))
            let store = ConversationDraftStore(
                legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let state = AppState.test(
                client: client,
                conversationDraftStore: store,
                accountDefaults: defaults,
                erasureDefaults: defaults,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Sequential send recovery did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Sequential Sends",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex

            // First message: claim revision and accept in MDK, then suspend the runtime
            // before finishSend runs so post-send selectedMessageDraft refresh fails.
            let first = textSnapshot("first message")
            let firstRevision = try await store.prepareSend(first, accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await ComposerMarmotCalls.live.sendDraft(
                state,
                account.label,
                firstRevision,
                [],
                UUID().uuidString
            )
            await state.runtimeLifecycle.startRuntimeSuspension().value
            await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: true)

            // Runtime resumes: typing and sending the second message must not hit a stale revision conflict.
            await state.runtimeLifecycle.startForegroundActivation().value
            let second = ConversationDraftSnapshot(
                canonicalText: "second message",
                replyToMessageIdHex: hex("aa"),
                mediaAttachments: []
            )
            store.setDraft(second, accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.isEmpty)
            let secondRevision = try await store.prepareSend(second, accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await ComposerMarmotCalls.live.sendDraft(
                state,
                account.label,
                secondRevision,
                [],
                UUID().uuidString
            )
            await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: true)
            #expect(store.conflictedKeys.isEmpty)
            #expect(try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft == nil)
        }
    }

    @Test func staleRevisionReconcilesWhenAuthoritativeDraftIsEmptyAndSurfacesGenuineCompetingEdits() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "DraftReconcileTests.\(UUID())"))
            let store = ConversationDraftStore(
                legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let state = AppState.test(
                client: client,
                conversationDraftStore: store,
                accountDefaults: defaults,
                erasureDefaults: defaults,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Draft reconciliation did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Reconcile",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let key = ConversationDraftKey(accountRef: account.label, groupIdHex: groupIdHex)

            // 1. Seed a saved draft so the store caches its revision, then clear it directly in MDK.
            store.setDraft(textSnapshot("initial"), accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            let current = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await client.clearMessageDraftIfRevision(accountRef: account.label, revision: current.revision)

            // Saving a new draft with reply & inline attachment against the stale cached revision
            // must reconcile silently because MDK's authoritative saved draft is empty.
            let attachment = MediaDraftAttachment(
                id: UUID().uuidString,
                fileName: "note.txt",
                mediaType: "text/plain",
                data: Data("inline".utf8),
                dim: nil
            )
            let next = ConversationDraftSnapshot(
                canonicalText: "fresh draft",
                replyToMessageIdHex: hex("bb"),
                mediaAttachments: [attachment]
            )
            store.setDraft(next, accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.isEmpty)
            let saved = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
            #expect(saved.draft?.content == "fresh draft")
            #expect(saved.draft?.replyToMessageIdHex == hex("bb"))
            #expect(saved.draft?.mediaAttachments.map(\.id) == [attachment.id])

            // Clearing a draft that MDK already cleared must also settle without a conflict.
            _ = try await client.clearMessageDraftIfRevision(accountRef: account.label, revision: saved.revision)
            store.removeDraft(accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.isEmpty)

            // 2. Genuine competing edit: save a competing draft directly in MDK while the store holds an older revision.
            store.setDraft(textSnapshot("base draft"), accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            let base = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await client.saveMessageDraftIfRevision(
                accountRef: account.label,
                revision: base.revision,
                snapshot: textSnapshot("competing edit from another device")
            )

            store.setDraft(textSnapshot("my local edit"), accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.contains(key))
            // Competing draft in MDK must NOT be overwritten.
            #expect(
                try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft?.content
                    == "competing edit from another device"
            )

            // 3. Transient failure during resolveConflict (suspended runtime) keeps the conflict latched and recoverable.
            await state.runtimeLifecycle.startRuntimeSuspension().value
            await #expect(throws: Error.self) {
                try await store.resolveConflict(accountRef: account.label, groupIdHex: groupIdHex, keepLocal: true)
            }
            #expect(store.conflictedKeys.contains(key))

            // 4. Retrying "Keep my draft" once runtime is back clears the conflict, writes local draft,
            // and allows immediate prepareSend without a second conflict.
            await state.runtimeLifecycle.startForegroundActivation().value
            try await store.resolveConflict(accountRef: account.label, groupIdHex: groupIdHex, keepLocal: true)
            #expect(!store.conflictedKeys.contains(key))
            #expect(
                try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft?.content
                    == "my local edit"
            )
            let claimed = try await store.prepareSend(
                textSnapshot("my local edit"),
                accountRef: account.label,
                groupIdHex: groupIdHex
            )
            _ = try await ComposerMarmotCalls.live.sendDraft(
                state,
                account.label,
                claimed,
                [],
                UUID().uuidString
            )
            await store.finishSend(accountRef: account.label, groupIdHex: groupIdHex, accepted: true)
            #expect(store.conflictedKeys.isEmpty)

            // 5. "Use saved draft" discards the pending local edit and adopts the saved version.
            store.setDraft(textSnapshot("second base"), accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            let secondBase = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await client.saveMessageDraftIfRevision(
                accountRef: account.label,
                revision: secondBase.revision,
                snapshot: textSnapshot("saved version wins")
            )
            store.setDraft(textSnapshot("discard me"), accountRef: account.label, groupIdHex: groupIdHex)
            await store.flush()
            #expect(store.conflictedKeys.contains(key))

            try await store.resolveConflict(accountRef: account.label, groupIdHex: groupIdHex, keepLocal: false)
            #expect(!store.conflictedKeys.contains(key))
            #expect(await store.snapshot(accountRef: account.label, groupIdHex: groupIdHex)?.canonicalText == "saved version wins")

            // 6. Send-time conflict (composer emptied, submitted snapshot pending in store):
            // resolving with keepLocal: true must save the submitted draft without clearing it.
            let thirdBase = try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex)
            _ = try await client.saveMessageDraftIfRevision(
                accountRef: account.label,
                revision: thirdBase.revision,
                snapshot: textSnapshot("remote edit before send")
            )
            store.beginQueuedSend(accountRef: account.label, groupIdHex: groupIdHex)
            await #expect(throws: MarmotKitError.MessageDraftRevisionConflict) {
                _ = try await store.prepareSend(
                    textSnapshot("submitted text"),
                    accountRef: account.label,
                    groupIdHex: groupIdHex
                )
            }
            #expect(store.conflictedKeys.contains(key))
            try await store.resolveConflict(accountRef: account.label, groupIdHex: groupIdHex, keepLocal: true)
            #expect(!store.conflictedKeys.contains(key))
            #expect(
                try await client.selectedMessageDraft(accountRef: account.label, groupIdHex: groupIdHex).draft?.content
                    == "submitted text"
            )
        }
    }

    private func textSnapshot(_ text: String) -> ConversationDraftSnapshot {
        ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: [])
    }
}
