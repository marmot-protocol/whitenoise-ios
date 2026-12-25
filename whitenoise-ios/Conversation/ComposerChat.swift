import Foundation
import MarmotKit

/// What the message being written shares with its chat: whom its text mentions,
/// and the message it replies to.
@MainActor
protocol ComposerChat: AnyObject {
    /// True once the chat is being removed from this device.
    var isLocallyReset: Bool { get }
    var replyTargetMessageIdHex: String? { get }
    func restoreReplyTarget(messageIdHex: String?)
    func composerMentionDraftState(for draft: String) -> ComposerMentionDraftState
    func restoreComposerMentionDraftState(_ state: ComposerMentionDraftState)
    /// The text as it's sent, with its mentions written out.
    func preparedComposerText(_ text: String) -> String?
    /// A sent message's text as it's edited, with its mentions by name.
    func editingText(for message: AppMessageRecordFfi) -> String
    func editMessage(_ message: AppMessageRecordFfi, content: String) async -> Bool
}

extension ConversationViewModel: ComposerChat {}

extension ConversationComposerState {
    /// Puts a whole message into the composer.
    func show(
        _ text: String,
        mentions: ComposerMentionDraftState,
        replyingTo messageIdHex: String?,
        attachments: [MediaDraftAttachment],
        in chat: any ComposerChat
    ) {
        chat.restoreComposerMentionDraftState(mentions)
        chat.restoreReplyTarget(messageIdHex: messageIdHex)
        mediaDrafts = attachments
        draft = text
        refreshTextOverage(in: chat)
    }

    func refreshTextOverage(in chat: (any ComposerChat)?) {
        let utf8Count = draft.utf8.count
        if utf8Count <= ContentSanitizer.maxMessageLength {
            var atCount = 0
            for byte in draft.utf8 where byte == 0x40 {
                atCount += 1
            }
            // Each @ may gain a 63-character npub when mentions are expanded.
            if atCount <= (ContentSanitizer.maxMessageLength - utf8Count) / 63 {
                if textOverage != nil {
                    textOverage = nil
                }
                return
            }
        }
        let nextOverage = OutgoingSendSizePolicy.textOverage(chat?.preparedComposerText(draft))
        if textOverage != nextOverage {
            textOverage = nextOverage
        }
    }
}
