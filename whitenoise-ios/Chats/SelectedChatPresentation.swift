import Foundation
import MarmotKit

struct PresentedChatListCursor: Equatable {
    private var generation: String?
    private var sequence: UInt64 = 0
    private var storeEpoch: Data?

    init() {}
    init(initial: PresentedChatListUpdateFfi) {
        generation = initial.subscriptionGeneration
        sequence = initial.sequence
        storeEpoch = initial.snapshot.presentationVersion.accountStoreEpoch
    }

    func requiresReopen(_ update: PresentedChatListUpdateFfi) -> Bool {
        update.subscriptionGeneration != generation
            || update.snapshot.presentationVersion.accountStoreEpoch != storeEpoch
    }

    mutating func accept(_ update: PresentedChatListUpdateFfi) -> Bool {
        guard update.subscriptionGeneration == generation, update.sequence > sequence,
              !requiresReopen(update) else { return false }
        sequence = update.sequence
        return true
    }
}

@MainActor
enum SelectedChatPresentation {
    static func display(
        _ selected: ConversationPresentationFfi,
        row: ChatListRowFfi,
        nickname: String? = nil
    ) -> ChatsListViewModel.Display {
        let title: String
        var isTitleFallback = false
        switch selected.title {
        case .literal(let text):
            let localTitle = row.conversationKind == .direct
                ? nicknameTitle(for: selected, nickname: nickname)
                : nil
            if let localTitle {
                title = localTitle
            } else if selected.titleSource == .peerFallback {
                title = L10n.string("Unknown user")
                isTitleFallback = true
            } else {
                title = ContentSanitizer.groupName(text) ?? L10n.string("Unnamed group")
            }
        case .unnamedGroup:
            title = L10n.string("Unnamed group")
        case .unavailableConversation:
            title = L10n.string("Conversation unavailable")
        }
        let avatarURL: URL?
        if case .remoteImage(let url, _) = selected.avatar {
            avatarURL = ContentSanitizer.imageURL(url)
        } else {
            avatarURL = nil
        }
        return ChatsListViewModel.Display(
            title: title, isTitleFallback: isTitleFallback,
            avatarURL: avatarURL, avatarSeed: avatarSeed(for: selected),
            isDirectMessage: row.conversationKind == .direct,
            directPeerAccountIdHex: selected.peerId
        )
    }

    /// Whether MDK resolved the title from the direct peer rather than a group
    /// name or fallback placeholder. A named 2-member group still reports a
    /// `peerId`, but its own name wins (#1259).
    static func usesPeerTitle(_ selected: ConversationPresentationFfi) -> Bool {
        guard case .literal = selected.title, selected.peerId != nil else { return false }
        return selected.titleSource == .peerProfile || selected.titleSource == .peerFallback
    }

    /// A local nickname replaces only a title MDK took from the peer. A named
    /// 2-member group still reports a `peerId`, but its own name wins (#1259).
    static func nicknameTitle(for selected: ConversationPresentationFfi, nickname: String?) -> String? {
        guard usesPeerTitle(selected) else { return nil }
        return ContentSanitizer.displayName(nickname)
    }

    /// Conversation header title from MDK's selected presentation.
    static func headerTitle(for selected: ConversationPresentationFfi, nickname: String?) -> String {
        switch selected.title {
        case .literal(let title):
            return nicknameTitle(for: selected, nickname: nickname)
                ?? ContentSanitizer.groupName(title) ?? L10n.string("Unnamed group")
        case .unnamedGroup: return L10n.string("Unnamed group")
        case .unavailableConversation: return L10n.string("Conversation unavailable")
        }
    }

    /// The person whose profile picture is the chat's avatar, if it is one.
    /// MDK holds that picture while they are blocked.
    nonisolated static func avatarPeer(for selected: ConversationPresentationFfi) -> String? {
        guard selected.avatarSource == .peerProfile || selected.avatarSource == .peerFallback else { return nil }
        return selected.peerId
    }

    nonisolated static func avatarSeed(for selected: ConversationPresentationFfi) -> String {
        // Match profile/member colors without replacing MDK's selected avatar or cache key.
        if selected.avatarSource == .peerProfile || selected.avatarSource == .peerFallback,
           let peerId = selected.peerId {
            return peerId
        }
        switch selected.avatar {
        case .remoteImage(_, let seed), .encryptedGroupImage(_, let seed), .placeholder(let seed, _):
            return seed
        }
    }
}

/// What a row outside the chat list needs to draw a chat's picture.
nonisolated struct ChatAvatar: Hashable {
    let groupIdHex: String
    let seed: String
    /// Whose profile picture it is. Nil for a group's own.
    var ownerAccountIdHex: String?
    var asset: AvatarAssetFfi?
    /// Loaded once the user asks for a picture MDK holds back.
    var remoteURL: URL?
    var imageHashHex: String?
}

nonisolated extension ChatAvatar {
    init(_ prepared: PresentedChatRowFfi) {
        let selected = prepared.presentation
        self.init(
            groupIdHex: prepared.row.groupIdHex,
            seed: SelectedChatPresentation.avatarSeed(for: selected),
            ownerAccountIdHex: SelectedChatPresentation.avatarPeer(for: selected)
        )
        // An invitation shows no picture until the user accepts it.
        guard !prepared.row.pendingConfirmation else { return }
        asset = prepared.avatarAsset
        switch selected.avatar {
        case .remoteImage(let url, _): remoteURL = ContentSanitizer.imageURL(url)
        case .encryptedGroupImage(let image, _): imageHashHex = image.imageHashHex
        case .placeholder: break
        }
    }
}
