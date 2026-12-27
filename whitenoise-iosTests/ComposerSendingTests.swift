import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct ComposerSendingTests {
    private let appState: AppState
    private let composer = ConversationComposerState()
    private let viewModel: ConversationViewModel
    private let latest = Counter()

    private final class Counter { var value = 0 }

    init() {
        appState = AppState.test()
        appState.activeAccountRef = "me"
        viewModel = ConversationViewModel(appState: appState, group: group(name: "Chat"))
        viewModel.show()
        composer.didRestorePersistedDraft = true
    }

    private func sending(in chat: ConversationViewModel?) -> ComposerSending {
        ComposerSending.forTests(composer: composer, appState: appState, viewModel: chat, followLatest: { latest.value += 1 })
    }

    private var bubbles: [(text: String, status: MessageStatus)] {
        viewModel.timeline.compactMap {
            if case .message(let record, let status) = $0.kind { return (record.plaintext, status) } else { return nil }
        }
    }

    /// Without a runtime the saved draft can't be claimed.
    @Test func aSendShowsAtOnceAndItsFailureKeepsWhatWasTypedNext() async throws {
        composer.draft = "Hello"
        sending(in: viewModel).send()
        #expect(composer.draft.isEmpty)
        #expect(bubbles.map(\.text) == ["Hello"])
        #expect(bubbles.map(\.status) == [.sending])
        #expect(latest.value == 1)

        composer.draft = "Next"
        try await eventually { bubbles.map(\.status) == [.failed] }
        #expect(composer.draft == "Next")
    }

    @Test func aTooLongMessageStaysInTheComposer() {
        let text = String(repeating: "a", count: ContentSanitizer.maxMessageLength + 1)
        composer.draft = text
        sending(in: viewModel).send()
        #expect(composer.draft == text)
        #expect(bubbles.isEmpty)
        #expect(appState.activeToast?.title == L10n.string("Message too long"))
    }

    /// This chat takes text but no media, so the message can't go out.
    @Test func aMessageTheChatCannotTakeStaysWhole() throws {
        let textOnly = ConversationViewModel(
            appState: appState, group: group(name: "Chat", encryptedMedia: legacyEncryptedMediaComponent()))
        textOnly.show()
        #expect(textOnly.canSendMessages)
        let npub = try #require(NostrProfileReference.npub(fromAccountIdHex: hex("11")))
        let mentions = ComposerMentionDraftState(canonicalText: "Hi @\(npub)", mentionDisplayName: { _ in "Ada" })
        composer.show("Hi @Ada", mentions: mentions, replyingTo: hex("01"), attachments: [MediaDraftAttachment(
            id: "file", fileName: "file.txt", mediaType: "text/plain", data: Data("file".utf8), dim: nil)], in: textOnly)
        sending(in: textOnly).send()

        #expect(composer.draft == "Hi @Ada")
        #expect(textOnly.composerMentionDraftState(for: composer.draft) == mentions)
        #expect(textOnly.replyTargetMessageIdHex == hex("01"))
        #expect(composer.mediaDrafts.map(\.id) == ["file"])
        #expect(textOnly.timeline.isEmpty)
    }

    @Test func nothingIsSentUntilTheWholeMessageIsThere() {
        composer.draft = "Hello"
        sending(in: nil).send()
        composer.didRestorePersistedDraft = false
        sending(in: viewModel).send()
        composer.didRestorePersistedDraft = true
        let finishPreparing = composer.beginAttachmentPreparation()
        sending(in: viewModel).send()
        #expect(composer.draft == "Hello")
        #expect(bubbles.isEmpty)

        finishPreparing()
        sending(in: viewModel).send()
        #expect(bubbles.map(\.text) == ["Hello"])
    }

    @Test func anEditWithoutAChangeIsNotSentAsANewMessage() {
        let sending = sending(in: viewModel)
        sending.editing.begin(message(id: hex("01"), plaintext: "Sent"))
        sending.send()
        #expect(composer.draft == "Sent")
        #expect(composer.editSession != nil)
        #expect(bubbles.isEmpty)
    }

    /// What the + menu sends at once, without the message field.
    enum MenuSend: CaseIterable { case gif, sticker, location, user }

    private func send(_ item: MenuSend, in chat: ConversationViewModel) throws {
        let sending = sending(in: chat)
        switch item {
        case .gif:
            let url = try #require(URL(string: "https://media2.giphy.com/media/wave/giphy.gif"))
            sending.sendGiphyResult(GiphySearchResult(
                id: "wave", title: "Wave", media: RemoteGiphyMedia(url: url, width: 480, height: 270, attribution: nil)))
        case .sticker: sending.sendSticker(sticker("wave"))
        case .location: sending.sendSharedLocation(latitude: 47, longitude: 8)
        case .user: sending.sendSharedUser(name: "Ada", npub: try #require(NostrProfileReference.npub(fromAccountIdHex: hex("11"))))
        }
    }

    /// It lands below everything else, however far up the reader is.
    @Test(arguments: MenuSend.allCases) func aSendFromTheMenuLeadsToTheNewestMessage(_ item: MenuSend) throws {
        try send(item, in: viewModel)
        #expect(latest.value == 1)
    }

    @Test(arguments: MenuSend.allCases) func aMenuSendTheChatCannotTakeKeepsTheReadersPlace(_ item: MenuSend) throws {
        let notOpenYet = ConversationViewModel(appState: appState, group: group(name: "Chat"))
        try send(item, in: notOpenYet)
        #expect(latest.value == 0)
    }

    private let poll = PollDraft.Submission(question: "Which day?", options: ["Monday", "Friday"], pollType: .singleChoice, endsAt: nil)

    /// Without a runtime MDK can't take it.
    @Test func aPollThatIsNotSentKeepsItsSheetAndTheReadersPlace() async throws {
        let sending = sending(in: viewModel)
        sending.openPollComposer()
        let session = try #require(composer.pollComposerSession)
        await #expect(throws: ForegroundRuntimeMutationError.runtimeUnavailable) { try await sending.sendPoll(poll, from: session) }
        #expect(composer.pollComposerSession == session)
        #expect(latest.value == 0)
    }

    @Test(.marmotRuntimeConcurrencyLimit) func aSentPollClosesItsSheetAndLeadsToTheNewestMessage() async throws {
        try await withOwnChat { _, appState, key in
            let chat = ConversationViewModel(appState: appState, group: group(name: "Chat", id: key.groupIdHex))
            await chat.start()
            try await eventually { chat.canSendMessages }
            let sending = ComposerSending.forTests(
                composer: composer, appState: appState, viewModel: chat, followLatest: { latest.value += 1 })
            sending.openPollComposer()
            try await sending.sendPoll(poll, from: try #require(composer.pollComposerSession))
            #expect(composer.pollComposerSession == nil)
            #expect(latest.value == 1)
        }
    }

    /// The whole way through MDK: the saved draft is used up, and what is typed
    /// while the message is on its way becomes the next draft.
    @Test(.marmotRuntimeConcurrencyLimit) func sendingUsesUpTheSavedDraft() async throws {
        try await withOwnChat { client, appState, key in
            let chat = ConversationViewModel(appState: appState, group: group(name: "Chat", id: key.groupIdHex))
            await chat.start()
            try await eventually { chat.canSendMessages }
            let composer = ConversationComposerState()
            let sending = ComposerSending.forTests(composer: composer, appState: appState, viewModel: chat, followLatest: {})
            @MainActor func type(_ text: String) {
                composer.draft = text
                sending.drafts.noteChange()
            }
            @MainActor func savedDraft(becomes text: String?) async throws {
                try await eventually {
                    await appState.conversationDraftStore.flush()
                    return try await client.savedDraftText(key) == text
                }
            }
            await sending.drafts.restore()
            type("Hello")
            try await savedDraft(becomes: "Hello")
            // Nothing else is typed, so only MDK can have used it up.
            sending.send()
            try await savedDraft(becomes: nil)

            type("Again")
            try await savedDraft(becomes: "Again")
            sending.send()
            type("Next")
            try await savedDraft(becomes: "Next")
            #expect(composer.draft == "Next")
            #expect(Set(try await client.sentMessages(key).map(\.plaintext)) == ["Hello", "Again"])
        }
    }

    /// An upload can take minutes, and the photo's send holds the chat's draft
    /// for as long. MDK takes a text meanwhile, and the draft stays the photo's.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [true, false])
    func aTextGoesOutWhileAPhotoUploads(uploadWorks: Bool) async throws {
        let isUploading = TestLatch()
        let mayFinish = TestLatch()
        defer { mayFinish.signal() }
        let photo = MediaDraftAttachment(fileName: "a.jpg", mediaType: "image/jpeg", data: Data("photo".utf8), dim: "10x10")
        let hash = await MediaPlaintextHash.digest(photo.data)
        var calls = ComposerMarmotCalls.live
        calls.uploadMedia = { _, _, _, _, _ in
            isUploading.signal()
            await mayFinish.hold()
            guard uploadWorks else { throw MarmotKitError.Runtime(details: "relay disconnected") }
            let reference = MediaAttachmentReferenceFfi(
                locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/\(hash)")],
                ciphertextSha256: hash, plaintextSha256: hash, nonceHex: String(repeating: "2", count: 24),
                fileName: photo.fileName, mediaType: photo.mediaType, version: .v2, sourceEpoch: 0, dim: photo.dim, thumbhash: nil)
            return MediaUploadSubmissionFfi(
                upload: MediaUploadResultFfi(
                    attachments: [MediaUploadAttachmentResultFfi(reference: reference, encryptedSizeBytes: 64)], sent: nil),
                acceptance: nil)
        }
        var sentPhotos = 0
        calls.sendDraft = { appState, accountRef, revision, _, token in
            // MDK sends only what it uploaded itself. Like its send, this uses
            // up the draft, and throws if the revision isn't the current one.
            _ = try await appState.currentMarmotClient().clearMessageDraftIfRevision(accountRef: accountRef, revision: revision)
            sentPhotos += 1
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("ab"))
        }
        try await withOwnChat { [calls] client, appState, key in
            let chat = ConversationViewModel(
                appState: appState, group: group(name: "Chat", id: key.groupIdHex), composerMarmotCalls: calls)
            await chat.start()
            try await eventually { chat.canSendMessages }
            let composer = ConversationComposerState()
            let sending = ComposerSending.forTests(composer: composer, appState: appState, viewModel: chat, followLatest: {})
            await sending.drafts.restore()
            composer.mediaDrafts = [photo]
            sending.drafts.noteChange()
            sending.send()
            try await isUploading.wait()

            composer.draft = "Look"
            sending.drafts.noteChange()
            sending.send()
            sending.drafts.noteChange()
            try await eventually { try await client.sentMessages(key).map(\.plaintext) == ["Look"] }

            mayFinish.signal()
            let bubbles = {
                chat.timeline.compactMap { if case .message(let record, let status) = $0.kind { (record.plaintext, status) } else { nil } }
            }
            if uploadWorks {
                try await eventually { sentPhotos == 1 }
                #expect(!bubbles().contains { $0.1 == .failed })
            } else {
                try await eventually { bubbles().contains { $0 == ("", .failed) } }
            }
            await appState.conversationDraftStore.flush()
            let draft = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex).draft
            #expect(draft?.mediaAttachments.map(\.id) == (uploadWorks ? nil : [photo.id]))
        }
    }
}

private extension MarmotClient {
    func sentMessages(_ key: ConversationDraftKey) async throws -> [TimelineMessageRecordFfi] {
        try await timelineMessages(accountRef: key.accountRef, query: TimelineMessageQueryFfi(
            groupIdHex: key.groupIdHex, search: nil, sender: nil, since: nil, until: nil, cursorGroupId: nil,
            before: nil, beforeMessageId: nil, after: nil, afterMessageId: nil, limit: 50
        )).messages.filter { $0.kind == MessageSemantics.kindChat }
    }
}

private extension ComposerSending {
    static func forTests(
        composer: ConversationComposerState, appState: AppState, viewModel: ConversationViewModel?,
        followLatest: @escaping () -> Void
    ) -> ComposerSending {
        ComposerSending(
            composer: composer,
            drafts: ComposerDrafts(
                composer: composer, store: appState.conversationDraftStore, toasts: appState.toastState,
                key: viewModel.map { ConversationDraftKey(accountRef: appState.activeAccountRef ?? "", groupIdHex: $0.group.groupIdHex) },
                chat: { viewModel }, mentionDisplayName: { _ in nil }),
            editing: ComposerEditing(composer: composer, chat: { viewModel }, cancelRecording: {}, requestFocus: {}),
            analytics: ProductAnalyticsRecorder(), viewModel: { viewModel },
            activeAccountRef: { appState.activeAccountRef }, followLatest: followLatest)
    }
}
