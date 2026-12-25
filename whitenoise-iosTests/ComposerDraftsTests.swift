import Foundation
import MarmotKit
import SwiftUI
import Testing
@testable import whitenoise_ios

@MainActor
struct ComposerDraftsTests {
    private let composer = ConversationComposerState()
    private let chat = ComposerChatDouble()
    private let persistence = DraftPersistenceProbe()
    private let store: ConversationDraftStore
    private let key = ConversationDraftKey(accountRef: "me", groupIdHex: hex("aa"))

    init() {
        store = ConversationDraftStore(persistence: persistence)
    }

    private var drafts: ComposerDrafts {
        ComposerDrafts(
            composer: composer, store: store, toasts: ToastState(), key: key, chat: { chat },
            mentionDisplayName: { _ in "Ada" })
    }

    private func file(_ name: String) -> MediaDraftAttachment {
        MediaDraftAttachment(id: name, fileName: name, mediaType: "text/plain", data: Data(name.utf8), dim: nil)
    }

    private func save(_ text: String, replyingTo message: String? = nil, files: [String] = []) async throws {
        _ = try await persistence.persistMessageDraft(
            accountRef: key.accountRef, groupIdHex: key.groupIdHex,
            snapshot: ConversationDraftSnapshot(
                canonicalText: text, replyToMessageIdHex: message, mediaAttachments: files.map(file)))
        // As the chat list does.
        await store.loadIfNeeded(accountRef: key.accountRef)
    }

    private func savedText() async -> String? {
        await store.flush()
        return persistence.draft(accountRef: key.accountRef, groupIdHex: key.groupIdHex)?.content
    }

    /// What the user has in the composer stays when the saved draft changes.
    @Test func onlyAnEmptyComposerReadsTheDraftAgain() {
        func readsAgain(replyTarget: String? = nil, _ change: (ConversationComposerState) -> Void) -> Bool {
            let composer = ConversationComposerState()
            composer.didRestorePersistedDraft = true
            composer.composerChangedBeforeDraftRestore = true
            change(composer)
            composer.readDraftAgainIfEmpty(replyTarget: replyTarget)
            return !composer.didRestorePersistedDraft && !composer.composerChangedBeforeDraftRestore
        }
        func edit(keeping draft: String) -> ConversationComposerState.EditSession {
            .init(
                message: message(id: "edited"), preservedDraft: draft, preservedMediaDrafts: [],
                preservedMentionState: .init(draft: draft, selectedMentions: []), preservedReplyTargetMessageIdHex: nil)
        }

        #expect(readsAgain { _ in })
        #expect(!readsAgain { $0.draft = "typed" })
        #expect(!readsAgain { $0.mediaDrafts = [file("a")] })
        #expect(!readsAgain(replyTarget: "message") { _ in })
        // While a message is edited, the composer shows its text instead of the draft.
        #expect(readsAgain { $0.draft = "edited"; $0.editSession = edit(keeping: "") })
        #expect(!readsAgain { $0.draft = "edited"; $0.editSession = edit(keeping: "typed") })
    }

    /// A chat can still be open when a reply to it comes back unsent, and its
    /// composer can be reading the draft right then.
    @Test(arguments: [true, false])
    func anOpenChatReadsItsDraftAgainWhenAReplyComesBack(whileReading: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let replies = ConversationDraftStore(legacyFileURL: directory.appendingPathComponent("drafts.json"))
        let mayFinish = TestLatch()
        defer { mayFinish.signal() }
        if !whileReading { mayFinish.signal() }
        var reads = 0
        let observer = ConversationComposerDraftObserver(
            composer: composer, appState: AppState.test(conversationDraftStore: replies),
            draftAccountRef: key.accountRef, groupIdHex: key.groupIdHex,
            isViewModelReady: true, isRuntimeReadyForDraftLoad: true,
            onDraftChange: { _ in }, onMediaDraftIDsChange: {}, onFileBackedGenerationChange: {},
            onUnsentReply: { composer.readDraftAgainIfEmpty(replyTarget: nil) },
            onRestoreDraft: { _ in
                reads += 1
                if reads == 1 { await mayFinish.hold() }
                guard !Task.isCancelled else { return .cancelled }
                composer.didRestorePersistedDraft = true
                return .loaded(nil)
            })
        try await withHostedWindow(UIHostingController(rootView: observer)) { _ in
            try await eventually { whileReading ? reads == 1 : composer.didRestorePersistedDraft }
            await replies.endReply(replies.beginReply("reply", accountRef: key.accountRef, groupIdHex: key.groupIdHex))
            try await eventually { reads == 2 }
            mayFinish.signal()
            try await eventually { composer.didRestorePersistedDraft }
        }
        #expect(reads == 2)
    }

    @Test func aSavedDraftFillsAnUntouchedComposer() async throws {
        let npub = try #require(NostrProfileReference.npub(fromAccountIdHex: hex("11")))
        try await save("Hi @\(npub)", replyingTo: hex("01"), files: ["a"])
        await drafts.restore()

        #expect(composer.hasSavedDraft)
        #expect(composer.draft == "Hi @Ada")
        #expect(chat.mentions?.canonicalText == "Hi @\(npub)")
        #expect(chat.replyTargetMessageIdHex == hex("01"))
        #expect(composer.mediaDrafts.map(\.id) == ["a"])
    }

    /// Leaving a saved file out would have MDK delete it.
    @Test func whatIsTypedWhileTheDraftLoadsWinsAndTheSavedFilesStay() async throws {
        try await save("Saved", files: ["a", "b"])
        composer.mediaDrafts = [file("a")]
        persistence.beforeLoadEnds = {
            composer.draft = "Typed"
            composer.mediaDrafts = []
        }
        await drafts.restore()

        #expect(composer.draft == "Typed")
        #expect(composer.mediaDrafts.map(\.id) == ["b"])
    }

    @Test func anUntouchedComposerLeavesADraftItHasNotReadAlone() async throws {
        try await save("Saved")
        drafts.noteChange()
        drafts.saveForClosing()
        #expect(await savedText() == "Saved")

        composer.draft = "Typed"
        drafts.noteChange()
        #expect(await savedText() == "Typed")
    }

    @Test func aDraftThatCannotBeReadDoesNotBlockTheComposer() async throws {
        persistence.loadError = CocoaError(.fileReadCorruptFile)
        await drafts.restore()
        #expect(composer.hasSavedDraft)
        #expect(!composer.didRestorePersistedDraft)
    }

    @Test func closingDuringAnEditSavesTheMessageFromBeforeIt() async {
        composer.didRestorePersistedDraft = true
        composer.draft = "The sent message, corrected"
        composer.editSession = .init(
            message: message(id: hex("02")), preservedDraft: "Mine", preservedMediaDrafts: [],
            preservedMentionState: ComposerMentionDraftState(draft: "Mine", selectedMentions: []),
            preservedReplyTargetMessageIdHex: nil)
        drafts.saveForClosing()
        #expect(await savedText() == "Mine")
    }

    @Test(.marmotRuntimeConcurrencyLimit) func aConflictEndsWithTheChosenDraft() async throws {
        try await withOwnChat { client, appState, key in
            let store = appState.conversationDraftStore
            let drafts = ComposerDrafts(
                composer: composer, store: store, toasts: ToastState(), key: key, chat: { chat }, mentionDisplayName: { _ in nil })
            await drafts.restore()
            for keepsMine in [true, false] {
                // Another device changes the draft while this one is typing.
                let saved = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
                store.receiveSelection(
                    try await client.saveMessageDraftIfRevision(
                        accountRef: key.accountRef, revision: saved.revision,
                        snapshot: ConversationDraftSnapshot(
                            canonicalText: "Theirs \(keepsMine)", replyToMessageIdHex: nil, mediaAttachments: [])),
                    accountRef: key.accountRef, groupIdHex: key.groupIdHex)
                composer.draft = "Mine \(keepsMine)"
                drafts.noteChange()
                await store.flush()
                #expect(drafts.isConflicted)

                drafts.resolveConflict(keepLocal: keepsMine)
                let chosen = keepsMine ? "Mine true" : "Theirs false"
                try await eventually {
                    await store.flush()
                    return try await client.savedDraftText(key) == chosen && composer.draft == chosen
                }
                #expect(!drafts.isConflicted)
            }
        }
    }

    @Test func nothingIsSavedForAChatBeingRemoved() async {
        composer.didRestorePersistedDraft = true
        composer.draft = "Mine"
        chat.isLocallyReset = true
        drafts.save()
        #expect(await savedText() == nil)
    }
}
