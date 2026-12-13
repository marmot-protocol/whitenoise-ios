import Foundation
import MarmotKit

/// Shared rules for turning a message record into a one-line chat-list preview.
///
/// The conversation screen filters control events and renders structured
/// payloads; the chats list must do the same so it never shows a bare
/// reaction/delete as the preview.
enum MessagePreview {
    // Reply-preview media JSON is peer-controlled. Keep the raw byte budget
    // small because JSONSerialization materializes the whole blob before the
    // tag/field scan budgets apply.
    nonisolated static let timelineMediaPreviewMaxJsonBytes = 64 * 1024
    // Match the app's normal outgoing attachment ceiling so legitimate media
    // messages keep accurate reply-preview counts while hostile extras clip.
    static let timelineMediaPreviewMaxTags = MediaDraftProcessor.maxAttachmentCount + 2
    static let timelineMediaPreviewMaxFieldsPerTag = 16
    static let timelineMediaPreviewMaxFileNames = MediaDraftProcessor.maxAttachmentCount

    static var stickerLabel: String { L10n.string("Sticker") }
    /// An event of a kind the app can't render; its content is never shown as text.
    static var unsupportedEventLabel: String { L10n.string("Unsupported event") }

    /// Whether a record should drive the chat-list preview. Skips non-textual
    /// events (reactions, deletes, edits) and typed agent/system chrome.
    static func isPreviewable(_ record: AppMessageRecordFfi) -> Bool {
        switch MessageSemantics.classify(record) {
        case .reaction, .delete, .edit, .agentActivity, .agentOperation, .groupSystem, .unknown:
            return false
        case .chat, .reply, .media, .poll, .unsupportedEvent:
            return true
        }
    }

    /// The display text for a previewable record: reply text, a media caption /
    /// filename, or the plaintext for a plain message.
    static func body(
        _ record: AppMessageRecordFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities
    ) -> String {
        // A sticker message's content is empty; its `sticker` tag is the message.
        if record.sticker != nil, record.plaintext.isEmpty { return stickerLabel }
        switch MessageSemantics.classify(record) {
        case .media(let attachments):
            if !record.plaintext.isEmpty {
                return flattenedBody(
                    plaintext: record.plaintext,
                    tokens: record.contentTokens,
                    mentionDisplayName: mentionDisplayName
                )
            }
            return mediaFallback(attachments)
        case .agentActivity:
            return AgentEventPresentation.previewText(from: record.plaintext)
                ?? ContentSanitizer.compactSingleLine(
                    record.plaintext,
                    maxLength: AgentEventPresentation.maxPrimaryTextLength
                )
                ?? ""
        case .agentOperation:
            return AgentEventPresentation.previewText(from: record.plaintext) ?? ""
        case .poll:
            return pollPreview(question: record.plaintext)
        case .unsupportedEvent:
            return unsupportedEventLabel
        case .groupSystem:
            return GroupSystemEventPresentation.displayText(
                from: record.plaintext,
                sender: record.sender,
                currentAccountIdHex: systemEventNaming.currentAccountIdHex,
                displayName: systemEventNaming.displayName
            ) ?? ""
        case .chat, .reply:
            // Reply text and plain chat both live in plaintext.
            if let label = RemoteGiphyMedia.envelopePreviewText(for: record.plaintext) {
                return label
            }
            return flattenedBody(
                plaintext: record.plaintext,
                tokens: record.contentTokens,
                mentionDisplayName: mentionDisplayName
            )
        case .reaction, .delete, .edit, .unknown:
            // Not previewable/displayable text: a reaction's emoji or a delete
            // tombstone must never surface as message body. Mirrors
            // `isPreviewable(_:)` so the previewable/displayable classification
            // has a single source of truth and never renders a bare reaction
            // as a preview.
            return ""
        }
    }

    static func canCopyFromMessageMenu(_ record: AppMessageRecordFfi) -> Bool {
        if record.plaintext.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) { return true }
        // Unsupported cards copy the event envelope, even when its content is empty.
        return MessageSemantics.classify(record) == .unsupportedEvent
    }

    /// Copy full authored text, independent of preview and rendering budgets,
    /// resolving canonical mentions to the names shown in the conversation.
    /// Parsed tokens can be incomplete and preview flattening loses line breaks,
    /// Markdown syntax and link destinations. Structured events keep their normal
    /// presentation rather than exposing their internal payloads.
    static func copyBody(
        _ record: AppMessageRecordFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities
    ) -> String {
        switch MessageSemantics.classify(record) {
        case .media:
            if !record.plaintext.isEmpty {
                return copyText(record.plaintext, mentionDisplayName: mentionDisplayName)
            }
        case .chat, .reply:
            if !record.plaintext.isEmpty {
                if let label = RemoteGiphyMedia.envelopePreviewText(for: record.plaintext) { return label }
                return copyText(record.plaintext, mentionDisplayName: mentionDisplayName)
            }
        case .unsupportedEvent:
            // The card's content is the event itself.
            return UnsupportedEventPresentation.eventJSON(for: record)
        default:
            break
        }
        return body(record, mentionDisplayName: mentionDisplayName, systemEventNaming: systemEventNaming)
    }

    private static func copyText(_ text: String, mentionDisplayName: MarkdownMentionResolver?) -> String {
        CanonicalMentionDisplayProjection.project(text) { npub in
            mentionDisplayName?(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
        }.text
    }

    static func body(
        _ preview: TimelineReplyPreviewFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities
    ) -> String {
        if preview.deleted {
            return MessageDeletionPresentation.text(source: preview.deletionSource)
        }
        if MessageSemantics.isUnsupportedEventKind(preview.kind) { return unsupportedEventLabel }
        if preview.sticker != nil, preview.plaintext.isEmpty { return stickerLabel }
        if !preview.plaintext.isEmpty {
            if preview.kind == MessageSemantics.kindGroupSystem {
                return GroupSystemEventPresentation.displayText(
                    from: preview.plaintext,
                    sender: preview.sender,
                    currentAccountIdHex: systemEventNaming.currentAccountIdHex,
                    displayName: systemEventNaming.displayName
                ) ?? ""
            }
            if MessageSemantics.isTypedAgentEventKind(preview.kind) {
                if let parsed = AgentEventPresentation.previewText(from: preview.plaintext) {
                    return parsed
                }
                if preview.kind == MessageSemantics.kindAgentActivity {
                    return ContentSanitizer.compactSingleLine(
                        preview.plaintext,
                        maxLength: AgentEventPresentation.maxPrimaryTextLength
                    ) ?? ""
                }
                return ""
            }
            if preview.kind == MessageSemantics.kindPoll {
                return pollPreview(question: preview.plaintext)
            }
            if let label = RemoteGiphyMedia.envelopePreviewText(for: preview.plaintext) {
                return label
            }
            return flattenedBody(
                plaintext: preview.plaintext,
                tokens: preview.contentTokens,
                mentionDisplayName: mentionDisplayName
            )
        }
        if let mediaJson = preview.mediaJson {
            return mediaFallback(timelineMediaFileNames(from: mediaJson))
        }
        return preview.plaintext
    }

    static func body(
        _ preview: ChatListMessagePreviewFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities
    ) -> String {
        chatListPreviewContent(
            preview,
            mentionDisplayName: mentionDisplayName,
            systemEventNaming: systemEventNaming
        ).display
    }

    /// Computes both the chat-row display preview and the eligible searchable
    /// message body in a single pass so mention resolution runs at most once.
    /// Searchable content excludes synthetic UI labels ("Poll:", "Photo",
    /// "Sticker", "New message", "Unsupported event"), deletion notices,
    /// system/agent chrome, and non-textual wire envelopes while preserving raw
    /// poll questions and eligible plaintext/captions.
    static func chatListPreviewContent(
        _ preview: ChatListMessagePreviewFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil,
        systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities
    ) -> (display: String, searchable: String?) {
        if preview.deleted {
            return (MessageDeletionPresentation.text(source: preview.deletionSource), nil)
        }
        if MessageSemantics.isUnsupportedEventKind(preview.kind) {
            return (unsupportedEventLabel, nil)
        }
        if preview.kind == MessageSemantics.kindGroupSystem {
            guard let event = preview.groupSystem else { return ("", nil) }
            let text = GroupSystemEventPresentation.displayText(
                projected: event,
                sender: preview.sender,
                currentAccountIdHex: systemEventNaming.currentAccountIdHex,
                displayName: systemEventNaming.displayName
            ) ?? ""
            return (text, nil)
        }
        if preview.sticker != nil, preview.plaintext.isEmpty {
            return (stickerLabel, nil)
        }
        if !preview.plaintext.isEmpty {
            if MessageSemantics.isTypedAgentEventKind(preview.kind) {
                if let parsed = AgentEventPresentation.previewText(from: preview.plaintext) {
                    return (parsed, nil)
                }
                if preview.kind == MessageSemantics.kindAgentActivity {
                    let text = ContentSanitizer.compactSingleLine(
                        preview.plaintext,
                        maxLength: AgentEventPresentation.maxPrimaryTextLength
                    ) ?? ""
                    return (text, nil)
                }
                return ("", nil)
            }
            if preview.kind == MessageSemantics.kindPoll {
                return (pollPreview(question: preview.plaintext), preview.plaintext)
            }
            if let label = RemoteGiphyMedia.envelopePreviewText(for: preview.plaintext) {
                return (label, nil)
            }
            let flattened = flattenedBody(
                plaintext: preview.plaintext,
                tokens: preview.contentTokens,
                mentionDisplayName: mentionDisplayName
            )
            let isEligibleKind = preview.groupSystem == nil
                && preview.kind != MessageSemantics.kindReaction
                && preview.kind != MessageSemantics.kindDelete
                && preview.kind != MessageSemantics.kindEdit
                && RemoteGiphyMedia.parse(wireText: preview.plaintext) == nil
                && SharedLocationText.location(from: preview.plaintext) == nil
            return (flattened, isEligibleKind ? flattened : nil)
        }
        if let label = ChatListAttachmentPresentation.label(
            kind: preview.attachmentKind,
            count: preview.attachmentCount
        ) {
            return (label, nil)
        }
        return (L10n.string("New message"), nil)
    }

    /// Previews show markdown stripped of syntax when parsed tokens exist.
    /// Tokenless records preserve plaintext except for known canonical mentions,
    /// which still render with the profile name used by normal chat messages.
    private static func flattenedBody(
        plaintext: String,
        tokens: MarkdownDocumentFfi,
        mentionDisplayName: MarkdownMentionResolver?
    ) -> String {
        guard !tokens.blocks.isEmpty else {
            return CanonicalMentionDisplayProjection.project(plaintext) { npub in
                mentionDisplayName?(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
            }.text
        }
        return MarkdownPlainText.flatten(tokens, mentionDisplayName: mentionDisplayName) ?? plaintext
    }

    /// The question is peer-controlled poll text; keep it to one line.
    static func pollPreview(question: String) -> String {
        "📊 \(pollTitle(question: question))"
    }

    static func pollTitle(question: String) -> String {
        guard let line = ContentSanitizer.messagePreviewLine(question, maxLength: 1_024) else {
            return L10n.string("Poll")
        }
        return L10n.formatted("Poll: %@", line)
    }

    static func mediaFallback(_ attachments: [MediaAttachmentReferenceFfi]) -> String {
        mediaFallback(attachments.map(\.fileName))
    }

    private static func mediaFallback(_ fileNames: [String]) -> String {
        let names = fileNames
            .compactMap {
                ContentSanitizer.compactSingleLine(
                    $0.trimmingCharacters(in: .whitespacesAndNewlines),
                    maxLength: MessageSemantics.maxImetaFileNameBytes
                )
            }
        if names.count == 1 {
            return "📎 \(names[0])"
        }
        if names.count > 1 {
            return L10n.plural("📎 %lld attachments", Int64(names.count))
        }
        return "📎 \(L10n.string("Attachment"))"
    }

    private static func timelineMediaFileNames(from mediaJson: String) -> [String] {
        guard mediaJson.utf8.count <= timelineMediaPreviewMaxJsonBytes,
              let data = mediaJson.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let imeta = root["imeta"] as? [[String]]
        else { return [] }
        var fileNames: [String] = []
        for tag in imeta.prefix(timelineMediaPreviewMaxTags) {
            for field in tag.dropFirst().prefix(timelineMediaPreviewMaxFieldsPerTag) where field.hasPrefix("filename ") {
                let name = String(field.dropFirst("filename ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    fileNames.append(name)
                    if fileNames.count == timelineMediaPreviewMaxFileNames {
                        return fileNames
                    }
                    break
                }
            }
        }
        return fileNames
    }
}

nonisolated enum ChatListAttachmentPresentation {
    static func label(kind: ChatListAttachmentKindFfi?, count: UInt32) -> String? {
        guard kind != nil || count > 0 else { return nil }
        if count > 1 {
            let count = Int64(count)
            switch kind {
            case .photo: return L10n.plural("%lld images", count)
            case .video: return L10n.plural("%lld videos", count)
            case .audio, .file, .mixed, nil: return L10n.plural("%lld media files", count)
            }
        }
        switch kind {
        case .photo: return L10n.string("Image")
        case .video: return L10n.string("Video")
        case .audio: return L10n.string("Audio")
        case .file, .mixed, nil: return L10n.string("Attachment")
        }
    }

    static func systemImageName(kind: ChatListAttachmentKindFfi?, count: UInt32) -> String? {
        guard kind != nil || count > 0 else { return nil }
        switch kind {
        case .photo: return count > 1 ? "photo.on.rectangle" : "photo"
        case .video: return "video"
        case .audio: return "waveform"
        case .file, .mixed, nil: return "paperclip"
        }
    }

    static func systemImageName(for preview: ChatListMessagePreviewFfi) -> String? {
        guard !preview.deleted, preview.kind != MessageSemantics.kindGroupSystem else { return nil }
        return systemImageName(kind: preview.attachmentKind, count: preview.attachmentCount)
    }
}

nonisolated enum MessageDeletionPresentation {
    static func text(source: DeletionSourceFfi) -> String {
        source == .admin
            ? L10n.string("This message was deleted by an admin.")
            : L10n.string("This message was deleted")
    }

    static func bubbleText(source: DeletionSourceFfi, isFromMe: Bool) -> String {
        if source == .admin {
            return L10n.string("This message was deleted by an admin.")
        }
        if source == .author && isFromMe {
            return L10n.string("You deleted this message.")
        }
        return L10n.string("This message was deleted.")
    }
}
