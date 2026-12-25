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
            await sending.drafts.restore()
            type("Hello")
            await appState.conversationDraftStore.flush()
            #expect(try await client.savedDraftText(key) == "Hello")

            sending.send()
            type("Next")
            try await eventually {
                await appState.conversationDraftStore.flush()
                return try await client.savedDraftText(key) == "Next"
            }
            #expect(composer.draft == "Next")
            let sent = try await client.timelineMessages(accountRef: key.accountRef, query: TimelineMessageQueryFfi(
                groupIdHex: key.groupIdHex, search: nil, sender: nil, since: nil, until: nil, cursorGroupId: nil,
                before: nil, beforeMessageId: nil, after: nil, afterMessageId: nil, limit: 50
            )).messages.filter { $0.kind == MessageSemantics.kindChat }.map(\.plaintext)
            #expect(sent == ["Hello"])
        }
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
