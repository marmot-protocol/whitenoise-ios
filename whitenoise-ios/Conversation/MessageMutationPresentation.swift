import Foundation
import MarmotKit

nonisolated enum MessageForwardingPolicy {
    /// Forwarding intentionally copies only the original plaintext. It carries
    /// no sender attribution, quote relation, attachment, or forwarded marker.
    static func forwardableText(for record: AppMessageRecordFfi) -> String? {
        switch MessageSemantics.classify(record) {
        case .chat, .reply, .media:
            return record.plaintext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : record.plaintext
        case .reaction, .delete, .edit, .poll,
             .agentActivity, .agentOperation, .groupSystem, .unsupportedEvent, .unknown:
            return nil
        }
    }
}

nonisolated enum MessageEditingPolicy {
    static func canEdit(
        _ record: AppMessageRecordFfi,
        isDeleted: Bool,
        canSendMessages: Bool,
        myAccountId: String?
    ) -> Bool {
        guard canSendMessages,
              !isDeleted,
              !record.invalidated,
              !record.messageIdHex.isEmpty,
              MessageOwnership.isMine(direction: record.direction, sender: record.sender, myAccountId: myAccountId)
        else { return false }

        switch MessageSemantics.classify(record) {
        case .chat, .reply, .media:
            return true
        case .reaction, .delete, .edit, .poll,
             .agentActivity, .agentOperation, .groupSystem, .unsupportedEvent, .unknown:
            return false
        }
    }

    /// The trimmed text an edit saves, or nil when it is blank or over the
    /// protocol's max length. An oversized edit is rejected, never shortened (#1276).
    static func normalizedContent(_ content: String) -> String? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, OutgoingSendSizePolicy.admitsText(trimmed) else { return nil }
        return trimmed
    }
}

nonisolated struct MessageDeleteCapability: Equatable, Sendable {
    let canDeleteForMe: Bool
    let canDeleteForEveryone: Bool

    static let unavailable = MessageDeleteCapability(
        canDeleteForMe: false,
        canDeleteForEveryone: false
    )

    var canDelete: Bool {
        canDeleteForMe || canDeleteForEveryone
    }
}

nonisolated enum MessageDeletePolicy {
    /// The single authorization model shared by the actions menu and both
    /// mutation paths. Group-admin status never grants moderation inside a DM.
    static func capability(
        isDirectMessage: Bool,
        isMine: Bool,
        isSelfAdmin: Bool,
        localDeleteSupported: Bool,
        remoteDeleteSupported: Bool,
        isDeleted: Bool,
        isHidden: Bool
    ) -> MessageDeleteCapability {
        guard !isDeleted, !isHidden else { return .unavailable }
        let canModerate = !isDirectMessage && isSelfAdmin
        return MessageDeleteCapability(
            canDeleteForMe: localDeleteSupported,
            canDeleteForEveryone: remoteDeleteSupported && (isMine || canModerate)
        )
    }
}

nonisolated enum MessageDeleteSupportingCopy: Equatable, Sendable {
    case chooseScope
    case localOnly
    case moderation
}

nonisolated enum MessageDeletePresentation {
    static func supportingCopy(
        capability: MessageDeleteCapability,
        isMine: Bool
    ) -> MessageDeleteSupportingCopy {
        if capability.canDeleteForEveryone && !isMine {
            return .moderation
        }
        if capability.canDeleteForEveryone {
            return .chooseScope
        }
        return .localOnly
    }
}

struct MessageForwardDestination: Identifiable, Hashable {
    let id: String
    let title: String
    let avatar: ChatAvatar
}

enum MessageForwardDestinationPresentation {
    static func destinations(
        from rows: [PresentedChatRowFfi],
        excludingGroupIdHex currentGroupIdHex: String,
        nickname: (_ accountIdHex: String) -> String?
    ) -> [MessageForwardDestination] {
        rows
            .filter { prepared in
                prepared.row.groupIdHex != currentGroupIdHex
                    && !prepared.row.pendingConfirmation
                    // Left/removed rows persist in the chat list; a forward
                    // to one fails at send (no membership, no keys).
                    && !prepared.row.leaveRequestPending
                    && GroupManagementPresentation.isActiveChatListMember(prepared.row.selfMembership)
            }
            .map { prepared in
                MessageForwardDestination(
                    id: prepared.row.groupIdHex,
                    title: SelectedChatPresentation.display(
                        prepared.presentation,
                        row: prepared.row,
                        nickname: prepared.presentation.peerId.flatMap(nickname)
                    ).title,
                    avatar: ChatAvatar(prepared)
                )
            }
            .sorted { lhs, rhs in
                let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
            }
    }
}

struct MessageForwardResult: Equatable {
    let successfulGroupIds: Set<String>
    let failedGroupIds: Set<String>

    var succeededCompletely: Bool {
        !successfulGroupIds.isEmpty && failedGroupIds.isEmpty
    }
}
