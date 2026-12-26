import Foundation
import MarmotKit

extension MarmotClient {
    func sendTextWithClientToken(accountRef: String, groupIdHex: String, text: String,
                                 clientToken: String) async throws -> LocalSendAcceptanceFfi {
        try await marmot.sendTextWithClientToken(accountRef: accountRef, groupIdHex: groupIdHex,
                                                text: text, clientToken: clientToken)
    }

    func replyWithClientToken(accountRef: String, groupIdHex: String, targetMessageId: String,
                              text: String, clientToken: String) async throws -> LocalSendAcceptanceFfi {
        try await marmot.replyToMessageWithClientToken(accountRef: accountRef, groupIdHex: groupIdHex,
            targetMessageId: targetMessageId, text: text, clientToken: clientToken)
    }

    func sendDraftWithClientToken(accountRef: String, revision: MessageDraftRevisionFfi,
                                  attachments: [MediaAttachmentReferenceFfi],
                                  clientToken: String) async throws -> LocalSendAcceptanceFfi {
        try await marmot.sendMessageDraftWithClientToken(accountRef: accountRef, revision: revision,
            attachments: attachments, clientToken: clientToken)
    }

    func uploadWithClientToken(accountRef: String, groupIdHex: String, request: MediaUploadRequestFfi,
                               clientToken: String) async throws -> MediaUploadSubmissionFfi {
        try await marmot.uploadMediaWithClientToken(accountRef: accountRef, groupIdHex: groupIdHex,
            request: request, clientToken: clientToken)
    }

    func uploadFilesWithClientToken(accountRef: String, groupIdHex: String, request: MediaFileUploadRequestFfi,
                                    control: MediaFileTransferControlFfi,
                                    clientToken: String) async throws -> MediaUploadSubmissionFfi {
        try await marmot.uploadMediaFilesWithClientToken(accountRef: accountRef, groupIdHex: groupIdHex,
            request: request, control: control, clientToken: clientToken)
    }

    @concurrent
    func localSendStatus(accountRef: String, groupIdHex: String,
                         clientToken: String) async throws -> LocalSendStatusFfi? {
        try marmot.localSendStatus(accountRef: accountRef, groupIdHex: groupIdHex, clientToken: clientToken)
    }

    /// Returns once MDK has tried to deliver a stored send. A notification
    /// action closes the runtime when it ends, and what is still waiting then
    /// goes out only the next time the app runs.
    func waitForSendAttempt(accountRef: String, groupIdHex: String, clientToken: String) async throws {
        while true {
            switch try await localSendStatus(accountRef: accountRef, groupIdHex: groupIdHex, clientToken: clientToken) {
            case .completed: return
            case .queued, .engineOwned: try await Task.sleep(for: .milliseconds(100))
            case .rejected, .refusedNewMembers, nil: throw NotificationActionError.replyRejected
            }
        }
    }

    /// With `onlyToMembers`, MDK refuses the send if it finds any other account
    /// in the group as it encrypts. That is after this returns, so the refusal
    /// shows only in `localSendStatus`.
    func sendCustomEventWithClientToken(
        accountRef: String,
        groupIdHex: String,
        kind: UInt64,
        tags: [[String]],
        content: String,
        onlyToMembers: [String]? = nil,
        clientToken: String
    ) async throws -> LocalSendAcceptanceFfi {
        if let onlyToMembers {
            return try await marmot.sendCustomEventToMembersWithClientToken(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                kind: kind,
                tags: tags,
                content: content,
                members: onlyToMembers,
                clientToken: clientToken
            )
        }
        return try await marmot.sendCustomEventWithClientToken(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            kind: kind,
            tags: tags,
            content: content,
            clientToken: clientToken
        )
    }

    @concurrent
    func groupMessages(
        accountRef: String,
        groupIdHex: String,
        limit: UInt32? = nil,
        kinds: [UInt64]? = nil
    ) async throws -> [AppMessageRecordFfi] {
        try marmot.messages(accountRef: accountRef, groupIdHex: groupIdHex, limit: limit, kinds: kinds)
    }
}
