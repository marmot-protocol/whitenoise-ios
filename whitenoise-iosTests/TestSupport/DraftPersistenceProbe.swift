@testable import whitenoise_ios
import Foundation
import MarmotKit

/// Keeps drafts in memory in place of MDK.
@MainActor
final class DraftPersistenceProbe: ConversationDraftPersistence {
    private var drafts: [ConversationDraftKey: MessageDraftFfi] = [:]
    private(set) var summaryLoadCount = 0
    private(set) var persistCount = 0
    var beforePersist: (() async -> Void)?
    var beforeLoadEnds: (() async -> Void)?
    var loadError: Error?
    private(set) var deleteCount = 0
    private var clock: Int64 = 0

    func loadMessageDraftSummaries(accountRef: String) async throws -> [MessageDraftSummaryFfi] {
        summaryLoadCount += 1
        return drafts.compactMap { key, draft in
            guard key.accountRef == accountRef else { return nil }
            return MessageDraftSummaryFfi(
                groupIdHex: draft.groupIdHex,
                content: draft.content,
                replyToMessageIdHex: draft.replyToMessageIdHex,
                mediaAttachments: draft.mediaAttachments.map {
                    MessageDraftAttachmentSummaryFfi(
                        id: $0.id,
                        fileName: $0.fileName,
                        mediaType: $0.mediaType,
                        plaintextSize: UInt64($0.plaintext.count)
                    )
                },
                createdAtMs: draft.createdAtMs,
                updatedAtMs: draft.updatedAtMs
            )
        }
    }

    func loadMessageDraft(
        accountRef: String,
        groupIdHex: String
    ) async throws -> MessageDraftFfi? {
        if let loadError { throw loadError }
        let draft = draft(accountRef: accountRef, groupIdHex: groupIdHex)
        await beforeLoadEnds?()
        return draft
    }

    func persistMessageDraft(
        accountRef: String,
        groupIdHex: String,
        snapshot: ConversationDraftSnapshot
    ) async throws -> MessageDraftFfi {
        persistCount += 1
        await beforePersist?()
        clock += 1
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        let saved = MessageDraftFfi(
            groupIdHex: groupIdHex,
            content: snapshot.canonicalText,
            replyToMessageIdHex: snapshot.replyToMessageIdHex,
            mediaAttachments: snapshot.mediaAttachments.map(\.messageDraftAttachment),
            createdAtMs: drafts[key]?.createdAtMs ?? clock,
            updatedAtMs: clock
        )
        drafts[key] = saved
        return saved
    }

    func deletePersistedMessageDraft(accountRef: String, groupIdHex: String) async throws {
        deleteCount += 1
        drafts[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)] = nil
    }

    func draft(accountRef: String, groupIdHex: String) -> MessageDraftFfi? {
        drafts[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
    }
}
