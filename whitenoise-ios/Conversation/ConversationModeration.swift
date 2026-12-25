import Foundation
import MarmotKit

/// What this account may do about a message in one chat, and the deleting:
/// delete, report and block.
@MainActor
final class ConversationModeration {
    typealias DeleteMessageOperation = @MainActor (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ messageIdHex: String
    ) async throws -> SendSummaryFfi

    /// The chat the messages are in, read whenever it's needed.
    struct Chat {
        let groupIdHex: () -> String
        let isDirectMessage: () -> Bool
        let isSelfAdmin: () -> Bool
        let canSendMessages: () -> Bool
    }

    private weak var appState: AppState?
    private let timelineStore: TimelineStore
    private let chat: Chat
    private let deleteMessage: DeleteMessageOperation
    /// The account that opened the chat. Another one may do nothing here.
    private let openedAccountRef: String?

    init(
        appState: AppState?, timelineStore: TimelineStore, openedAccountRef: String?, chat: Chat,
        deleteMessage: @escaping DeleteMessageOperation = { client, accountRef, groupIdHex, messageIdHex in
            try await client.deleteMessage(
                accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: messageIdHex)
        }
    ) {
        self.appState = appState
        self.timelineStore = timelineStore
        self.openedAccountRef = openedAccountRef
        self.chat = chat
        self.deleteMessage = deleteMessage
    }

    private var myAccountId: String? { appState?.activeAccount?.accountIdHex }

    var canReadReports: Bool {
        openedAccountRef != nil && appState?.activeAccountRef == openedAccountRef
            && !chat.isDirectMessage()
    }

    /// Shows Report in the message menu: a group report, a report to the
    /// White Noise team, or both.
    func canReport(_ message: AppMessageRecordFfi) -> Bool {
        canReportToGroup(message) || canReportToDeveloper(message)
    }

    /// Group members see a group report, so a direct chat has none: it would
    /// go only to the person being reported.
    func canReportToGroup(_ message: AppMessageRecordFfi) -> Bool {
        openedAccountRef != nil && appState?.activeAccountRef == openedAccountRef
            && chat.canSendMessages() && !chat.isDirectMessage()
            && canonicalDeleteRecord(for: message) != nil
            && !timelineStore.isDeleted(message.messageIdHex)
    }

    func canReportToDeveloper(_ message: AppMessageRecordFfi) -> Bool {
        ModerationReportSender.isAvailable(appState)
            && openedAccountRef != nil && appState?.activeAccountRef == openedAccountRef
            && MessageModerationPolicy.isOtherAuthor(
                direction: message.direction,
                sender: message.sender,
                myAccountId: myAccountId,
                isDeleted: timelineStore.isDeleted(message.messageIdHex)
            )
    }

    /// Blocking needs no report destination; only "Block and Report" does.
    func canBlockAuthor(of message: AppMessageRecordFfi) -> Bool {
        openedAccountRef != nil && appState?.activeAccountRef == openedAccountRef
            && MessageModerationPolicy.isOtherAuthor(
                direction: message.direction,
                sender: message.sender,
                myAccountId: myAccountId,
                isDeleted: timelineStore.isDeleted(message.messageIdHex)
            )
    }

    var canBlockAndReport: Bool { ModerationReportSender.isAvailable(appState) }

    var canModerateReports: Bool {
        openedAccountRef != nil && appState?.activeAccountRef == openedAccountRef
            && chat.canSendMessages() && chat.isSelfAdmin() && !chat.isDirectMessage()
    }

    func deleteCapability(for message: AppMessageRecordFfi) -> MessageDeleteCapability {
        guard let canonical = canonicalDeleteRecord(for: message) else {
            return .unavailable
        }
        let hasActiveAccount = appState?.activeAccountRef?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty == false
        return MessageDeletePolicy.capability(
            isDirectMessage: chat.isDirectMessage(),
            isMine: MessageOwnership.isMine(
                direction: canonical.direction, sender: canonical.sender, myAccountId: myAccountId
            ),
            isSelfAdmin: chat.isSelfAdmin(),
            localDeleteSupported: hasActiveAccount,
            remoteDeleteSupported: hasActiveAccount && chat.canSendMessages(),
            isDeleted: timelineStore.isDeleted(canonical.messageIdHex),
            isHidden: timelineStore.isHidden(canonical.messageIdHex)
        )
    }

    private func canonicalDeleteRecord(for message: AppMessageRecordFfi) -> AppMessageRecordFfi? {
        // Message ids are 32-byte nostr event ids and stay strictly
        // validated; group ids are opaque engine hex (16 bytes today) and
        // must not be forced through the 32-byte gate.
        guard let messageId = Hex.normalized32Bytes(message.messageIdHex),
              let canonical = timelineStore.record(for: messageId),
              let canonicalGroupId = Hex.normalizedGroupIdHex(canonical.groupIdHex),
              let currentGroupId = Hex.normalizedGroupIdHex(chat.groupIdHex()),
              canonicalGroupId == currentGroupId
        else { return nil }
        return canonical
    }

    /// Hides a message only in this account's local timeline. This path never
    /// invokes Marmot and therefore cannot publish a delete event.
    @discardableResult
    func deleteForMe(_ message: AppMessageRecordFfi) async -> Bool {
        guard let canonical = canonicalDeleteRecord(for: message),
              deleteCapability(for: canonical).canDeleteForMe,
              let accountRef = appState?.activeAccountRef
        else { return false }

        let hidden = MessageHideStore.hideMessage(
            accountRef: accountRef,
            groupIdHex: chat.groupIdHex(),
            messageIdHex: canonical.messageIdHex
        )
        guard !hidden.isEmpty else { return false }
        timelineStore.setHiddenMessageIds(hidden)
        guard timelineStore.isHidden(canonical.messageIdHex) else { return false }
        await purgeCachedMedia(for: canonical)
        Haptics.warning()
        return true
    }

    /// Deleting a message also removes its decrypted plaintext from the
    /// media caches — hiding or tombstoning the record while its attachments
    /// stay readable on disk would contradict what "delete" promises.
    private func purgeCachedMedia(for record: AppMessageRecordFfi) async {
        let references = timelineStore.mediaItems(for: record).compactMap(\.reference)
        guard !references.isEmpty else { return }
        let hashes = Set(references.map { $0.ciphertextSha256.lowercased() })
        await MessageMediaCache.removeCachedData(forCiphertextHashes: hashes, in: references)
    }

    /// Tombstones a message for every participant. Authorization is rechecked
    /// here so stale UI state cannot request a broader delete scope.
    @discardableResult
    func deleteForEveryone(_ message: AppMessageRecordFfi) async -> Bool {
        guard let canonical = canonicalDeleteRecord(for: message),
              deleteCapability(for: canonical).canDeleteForEveryone,
              let appState, let accountRef = appState.activeAccountRef
        else { return false }
        timelineStore.applyOptimisticDelete(canonical.messageIdHex)
        do {
            let client = try appState.currentMarmotClient()
            _ = try await deleteMessage(
                client,
                accountRef,
                chat.groupIdHex(),
                canonical.messageIdHex
            )
            await purgeCachedMedia(for: canonical)
            Haptics.warning()
            return true
        } catch {
            timelineStore.rollbackOptimisticDelete(canonical.messageIdHex)
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't delete message"), error: error))
            return false
        }
    }
}
