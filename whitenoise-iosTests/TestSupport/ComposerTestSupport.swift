@testable import whitenoise_ios
import Foundation
import MarmotKit
import Testing

/// Stands in for the Marmot calls a `ComposerModel` makes. Tests replace any call
/// at any point; a call the test didn't set records an issue.
@MainActor
final class ComposerMarmotDouble {
    var sendDraft: @MainActor (
        _ accountRef: String, _ revision: MessageDraftRevisionFfi,
        _ attachments: [MediaAttachmentReferenceFfi], _ clientToken: String
    ) async throws -> LocalSendAcceptanceFfi = { _, _, _, clientToken in
        Issue.record("unexpected draft send")
        return LocalSendAcceptanceFfi(clientToken: clientToken, messageIdHex: "")
    }

    var uploadMedia: @MainActor (
        _ accountRef: String, _ groupIdHex: String, _ request: MediaUploadRequestFfi, _ clientToken: String
    ) async throws -> MediaUploadSubmissionFfi = { _, _, _, _ in
        Issue.record("unexpected media upload")
        throw CancellationError()
    }

    var reply: @MainActor (
        _ accountRef: String, _ groupIdHex: String, _ targetMessageId: String, _ text: String, _ clientToken: String
    ) async throws -> LocalSendAcceptanceFfi = { _, _, _, _, clientToken in
        Issue.record("unexpected reply send")
        return LocalSendAcceptanceFfi(clientToken: clientToken, messageIdHex: "")
    }

    var sendText: @MainActor (
        _ accountRef: String, _ groupIdHex: String, _ text: String, _ clientToken: String
    ) async throws -> LocalSendAcceptanceFfi = { _, _, _, clientToken in
        Issue.record("unexpected text send")
        return LocalSendAcceptanceFfi(clientToken: clientToken, messageIdHex: "")
    }

    var localSendStatus: @MainActor (
        _ accountRef: String, _ groupIdHex: String, _ clientToken: String
    ) async throws -> LocalSendStatusFfi? = { _, _, _ in
        Issue.record("unexpected local send status read")
        return nil
    }

    /// Composer calls that go to this double's current closures.
    var calls: ComposerMarmotCalls {
        ComposerMarmotCalls(
            sendDraft: { _, accountRef, revision, attachments, clientToken in
                try await self.sendDraft(accountRef, revision, attachments, clientToken)
            },
            uploadMedia: { _, accountRef, groupIdHex, request, clientToken in
                try await self.uploadMedia(accountRef, groupIdHex, request, clientToken)
            },
            reply: { _, accountRef, groupIdHex, targetMessageId, text, clientToken in
                try await self.reply(accountRef, groupIdHex, targetMessageId, text, clientToken)
            },
            sendText: { _, accountRef, groupIdHex, text, clientToken in
                try await self.sendText(accountRef, groupIdHex, text, clientToken)
            },
            localSendStatus: { _, accountRef, groupIdHex, clientToken in
                try await self.localSendStatus(accountRef, groupIdHex, clientToken)
            }
        )
    }
}

/// Stands in for the chat of a message being written.
@MainActor
final class ComposerChatDouble: ComposerChat {
    var isLocallyReset = false
    /// Runs while an edit is being saved, and says whether MDK takes it.
    var takesEdit: () async -> Bool = { true }
    private(set) var edits: [String] = []
    private(set) var replyTargetMessageIdHex: String?
    private(set) var mentions: ComposerMentionDraftState?

    func restoreReplyTarget(messageIdHex: String?) { replyTargetMessageIdHex = messageIdHex }
    func restoreComposerMentionDraftState(_ state: ComposerMentionDraftState) { mentions = state }
    func composerMentionDraftState(for draft: String) -> ComposerMentionDraftState {
        ComposerMentionDraftState(draft: draft, selectedMentions: [])
    }
    func preparedComposerText(_ text: String) -> String? { text }
    func editingText(for message: AppMessageRecordFfi) -> String { message.plaintext }
    func editMessage(_ message: AppMessageRecordFfi, content: String) async -> Bool {
        edits.append(content)
        return await takesEdit()
    }
}

/// Runs `body` with a chat in a real MDK that has only this account in it.
@MainActor
func withOwnChat(
    _ body: (_ client: MarmotClient, _ appState: AppState, _ key: ConversationDraftKey) async throws -> Void
) async throws {
    try await withTestClient { client in
        let watchdog = MarmotFixtureWatchdog.start("The chat's test did not complete", breaking: client)
        defer { watchdog.cancel() }
        let appState = AppState.test(client: client)
        appState.setPhase(.ready)
        try await client.startRuntime()
        let account = try await client.marmot.createIdentityWithProfile(
            defaultRelays: MarmotClient.unreachableTestRelays, bootstrapRelays: MarmotClient.unreachableTestRelays
        ).account
        appState.accountStore.accounts = [account]
        appState.activeAccountRef = account.label
        let groupIdHex = try await client.createGroupWithOptionsDetailed(
            accountRef: account.label, name: "Chat", memberRefs: [],
            options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
        ).requireCreated().groupIdHex
        try await body(client, appState, ConversationDraftKey(accountRef: account.label, groupIdHex: groupIdHex))
    }
}

extension MarmotClient {
    func savedDraftText(_ key: ConversationDraftKey) async throws -> String? {
        try await selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex).draft?.content
    }
}
