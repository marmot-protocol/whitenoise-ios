import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct MessageMutationPolicyTests {
    @Test func forwardingPreservesExactPlaintextAndRejectsControlEvents() {
        let message = appRecord(plaintext: "  exact text\n", kind: MessageSemantics.kindChat)
        #expect(MessageForwardingPolicy.forwardableText(for: message) == "  exact text\n")

        let reaction = appRecord(
            plaintext: "👍",
            kind: MessageSemantics.kindReaction,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, hex("22")])]
        )
        #expect(MessageForwardingPolicy.forwardableText(for: reaction) == nil)
        #expect(MessageForwardingPolicy.forwardableText(for: appRecord(plaintext: "   ")) == nil)
    }

    @Test func editingIsLimitedToOwnDurableUserMessages() {
        let own = appRecord(direction: "sent")
        #expect(MessageEditingPolicy.canEdit(own, isDeleted: false, canSendMessages: true, myAccountId: nil))
        #expect(!MessageEditingPolicy.canEdit(own, isDeleted: true, canSendMessages: true, myAccountId: nil))
        #expect(!MessageEditingPolicy.canEdit(own, isDeleted: false, canSendMessages: false, myAccountId: nil))
        #expect(!MessageEditingPolicy.canEdit(appRecord(direction: "received"), isDeleted: false, canSendMessages: true, myAccountId: nil))

        let editEvent = appRecord(
            direction: "sent",
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, hex("22")])]
        )
        #expect(!MessageEditingPolicy.canEdit(editEvent, isDeleted: false, canSendMessages: true, myAccountId: nil))
        // MDK invalidated it: there is nothing valid left to edit.
        var invalidated = own
        invalidated.invalidated = true
        #expect(!MessageEditingPolicy.canEdit(invalidated, isDeleted: false, canSendMessages: true, myAccountId: nil))
        #expect(MessageEditingPolicy.normalizedContent("  replacement  ") == "replacement")
        #expect(MessageEditingPolicy.normalizedContent(" \n ") == nil)
    }

    /// MDK records what this account sent from another device, live or imported
    /// with chat history, as received; it is still the user's own message.
    @Test func aMessageThisAccountSentFromAnotherDeviceIsOwn() {
        let me = hex("bb")
        #expect(MessageOwnership.isMine(direction: "received", sender: me, myAccountId: me.uppercased()))
        #expect(!MessageOwnership.isMine(direction: "received", sender: me, myAccountId: hex("cc")))
        #expect(!MessageOwnership.isMine(direction: "received", sender: me, myAccountId: nil))
        #expect(MessageOwnership.isMine(direction: "sent", sender: hex("cc"), myAccountId: me))
        let fromOtherDevice = appRecord(direction: "received")
        #expect(MessageEditingPolicy.canEdit(fromOtherDevice, isDeleted: false, canSendMessages: true, myAccountId: me))
    }

    /// #1276: `editMessage` saves only what this admits, so an oversized edit
    /// leaves the original message unchanged instead of saving a shortened copy.
    @Test func editOverMaxMessageLengthIsRejectedInsteadOfShortened() {
        let exact = String(repeating: "x", count: ContentSanitizer.maxMessageLength)
        #expect(MessageEditingPolicy.normalizedContent(exact) == exact)
        #expect(MessageEditingPolicy.normalizedContent(exact + "y") == nil)
    }

    @MainActor
    @Test func forwardingDestinationsIncludeAllExistingChatsExceptCurrentAndPending() {
        let destinations = MessageForwardDestinationPresentation.destinations(
            from: [
                chatListRow(groupIdHex: "beta", title: "beta"),
                chatListRow(groupIdHex: "current", title: "Current"),
                chatListRow(groupIdHex: "alpha", title: "Alpha"),
                chatListRow(groupIdHex: "archived", archived: true, title: "Archived"),
                chatListRow(groupIdHex: "pending", pendingConfirmation: true, title: "Pending"),
                // A forward to a chat the user left, or is leaving, fails at send.
                chatListRow(groupIdHex: "left", title: "Left", selfMembership: .left),
                chatListRow(groupIdHex: "removed", title: "Removed", selfMembership: .removed),
                chatListRow(groupIdHex: "leaving", title: "Leaving", leaveRequestPending: true),
            ].map { presentedRow($0) },
            excludingGroupIdHex: "current",
            nickname: { _ in nil }
        )

        #expect(destinations.map(\.id) == ["alpha", "archived", "beta"])
        #expect(destinations.map(\.title) == ["Alpha", "Archived", "beta"])
    }

    /// As in the chat list: MDK's title and picture, with the user's nickname on top.
    @MainActor
    @Test func forwardingDestinationsLookLikeTheirChatListRows() throws {
        let peer = hex("22")
        // MDK's plain row has no name for a direct chat, only its id.
        let direct = PresentedChatRowFfi(
            row: chatListRow(groupIdHex: "direct", title: "direct", conversationKind: .direct),
            presentation: ConversationPresentationFfi(
                title: .literal(text: "Alice"), avatar: .placeholder(stableSeed: peer, source: .peerFallback),
                titleSource: .peerProfile, avatarSource: .peerFallback, peerId: peer, resolution: .lastKnown),
            avatarAsset: storedAvatarAsset("alice"))
        func destination(nickname: String?) throws -> MessageForwardDestination {
            try #require(MessageForwardDestinationPresentation.destinations(
                from: [direct], excludingGroupIdHex: "other", nickname: { $0 == peer ? nickname : nil }).first)
        }

        #expect(try destination(nickname: nil).title == "Alice")
        #expect(try destination(nickname: "Ali").title == "Ali")
        #expect(try destination(nickname: nil).avatar.asset == storedAvatarAsset("alice"))
    }

    @MainActor
    @Test func forwardingDestinationsReadForAnotherProfileAreDropped() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "first"
        let chat = ConversationViewModel(appState: appState, group: group(name: "Chat"))
        func destinations(switchingTo account: String?) async throws -> [String] {
            try await chat.forwardDestinations(chats: { appState, accountRef in
                if let account { appState.activeAccountRef = account }
                return [presentedRow(chatListRow(groupIdHex: "of-\(accountRef)", title: "Chat"))]
            }).map(\.id)
        }

        #expect(try await destinations(switchingTo: nil) == ["of-first"])
        await #expect(throws: CancellationError.self) { _ = try await destinations(switchingTo: "second") }
    }

    @Test func forwardPickerFiltersTitlesWithoutChangingDestinationOrder() {
        let destinations = [
            MessageForwardDestination(id: "1", title: "Weekend Plans", avatar: ChatAvatar(groupIdHex: "1", seed: "1")),
            MessageForwardDestination(id: "2", title: "Alice", avatar: ChatAvatar(groupIdHex: "2", seed: "2")),
            MessageForwardDestination(id: "3", title: "Work Updates", avatar: ChatAvatar(groupIdHex: "3", seed: "3")),
        ]

        #expect(ForwardMessagePresentation.filtered(destinations, query: "").map(\.id) == ["1", "2", "3"])
        #expect(ForwardMessagePresentation.filtered(destinations, query: "  work ").map(\.id) == ["3"])
        #expect(ForwardMessagePresentation.filtered(destinations, query: "PLANS").map(\.id) == ["1"])
        #expect(ForwardMessagePresentation.maximumDestinationCount == 5)
    }

    private func appRecord(
        messageIdHex: String = hex("11"),
        direction: String = "received",
        plaintext: String = "hello",
        kind: UInt64 = MessageSemantics.kindChat,
        tags: [MessageTagFfi] = []
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: messageIdHex,
            direction: direction,
            groupIdHex: hex("aa"),
            sender: hex("bb"),
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            recordedAt: 1,
            receivedAt: 1
        )
    }
}

@MainActor
struct ConversationEditProjectionTests {
    @Test func rejectedAuthoritativeEditClearsTheOptimisticOverlay() {
        let cache = ConversationEditProjectionCache()
        let target = appRecord(id: hex("10"), sender: hex("aa"), plaintext: "original", at: 1)
        cache.setOptimistic(
            targetMessageIdHex: target.messageIdHex,
            sender: target.sender,
            plaintext: "rejected edit",
            contentTokens: MarkdownDocumentFfi.emptyDocument
        )

        // The authoritative record for the same edit arrives invalidated:
        // the authority has rejected it, so the overlay must clear instead
        // of rendering the rejected text indefinitely.
        let rejected = editRecord(
            id: hex("20"), target: target.messageIdHex, sender: target.sender, text: "rejected edit", at: 2
        )
        _ = cache.setRecord(rejected, invalidated: true, deleted: false)

        #expect(cache.displayRecord(for: target).plaintext == "original")
    }


    @Test func latestValidEditFromOriginalAuthorWinsAndOptimisticEditCanRollBack() {
        let cache = ConversationEditProjectionCache()
        let target = appRecord(id: hex("10"), sender: hex("aa"), plaintext: "original", at: 1)
        let valid = editRecord(id: hex("20"), target: target.messageIdHex, sender: target.sender, text: "valid", at: 2)
        let wrongAuthor = editRecord(id: hex("30"), target: target.messageIdHex, sender: hex("bb"), text: "wrong", at: 3)
        let invalidated = editRecord(id: hex("40"), target: target.messageIdHex, sender: target.sender, text: "invalid", at: 4)

        _ = cache.setRecord(valid, invalidated: false, deleted: false)
        _ = cache.setRecord(wrongAuthor, invalidated: false, deleted: false)
        _ = cache.setRecord(invalidated, invalidated: true, deleted: false)
        #expect(cache.displayRecord(for: target).plaintext == "valid")
        #expect(cache.isEdited(target))

        cache.setOptimistic(
            targetMessageIdHex: target.messageIdHex,
            sender: target.sender,
            plaintext: "optimistic",
            contentTokens: .emptyDocument
        )
        #expect(cache.displayRecord(for: target).plaintext == "optimistic")
        cache.removeOptimistic(targetMessageIdHex: target.messageIdHex)
        #expect(cache.displayRecord(for: target).plaintext == "valid")

        _ = cache.setRecord(valid, invalidated: false, deleted: true)
        #expect(cache.displayRecord(for: target).plaintext == "original")
        #expect(!cache.isEdited(target))
    }

    @Test func timelineRendersOneOriginalRowWithLatestEditBodyAndEditedState() throws {
        let groupId = hex("cc")
        let sender = hex("dd")
        let targetId = hex("10")
        let store = TimelineStore(appState: nil, groupIdHex: groupId)
        let target = timelineRecord(
            id: targetId,
            groupId: groupId,
            sender: sender,
            text: "original",
            kind: MessageSemantics.kindChat,
            at: 1
        )
        let edit = timelineRecord(
            id: hex("20"),
            groupId: groupId,
            sender: sender,
            text: "replacement",
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, targetId])],
            at: 2
        )

        store.applyTimelinePage(
            TimelinePageFfi(messages: [target, edit], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )

        #expect(store.timeline.count == 1)
        let item = try #require(store.timeline.first)
        guard case .message(let rendered, _) = item.kind else {
            Issue.record("Expected an edited message row")
            return
        }
        #expect(rendered.messageIdHex == targetId)
        #expect(rendered.plaintext == "replacement")
        #expect(store.isEdited(targetId))
    }

    @Test func liveEditUpsertRefreshesOriginalRowAndRemovalRestoresIt() throws {
        let groupId = hex("cc")
        let sender = hex("dd")
        let targetId = hex("10")
        let editId = hex("20")
        let store = TimelineStore(appState: nil, groupIdHex: groupId)
        let target = timelineRecord(
            id: targetId,
            groupId: groupId,
            sender: sender,
            text: "original",
            kind: MessageSemantics.kindChat,
            at: 1
        )
        let edit = timelineRecord(
            id: editId,
            groupId: groupId,
            sender: sender,
            text: "replacement",
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, targetId])],
            at: 2
        )

        _ = store.applyTimelineRecord(target, updateTimeline: true)
        _ = store.applyTimelineRecord(edit, updateTimeline: true)
        let editedItem = try #require(store.timeline.first)
        guard case .message(let editedRecord, _) = editedItem.kind else {
            Issue.record("Expected an edited message row")
            return
        }
        #expect(store.timeline.count == 1)
        #expect(editedRecord.plaintext == "replacement")

        _ = store.removeTimelineRecord(messageIdHex: editId, updateTimeline: true)
        let restoredItem = try #require(store.timeline.first)
        guard case .message(let restoredRecord, _) = restoredItem.kind else {
            Issue.record("Expected the original message row")
            return
        }
        #expect(restoredRecord.plaintext == "original")
        #expect(!store.isEdited(targetId))
    }

    private func appRecord(
        id: String,
        sender: String,
        plaintext: String,
        kind: UInt64 = MessageSemantics.kindChat,
        tags: [MessageTagFfi] = [],
        at: UInt64
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: id,
            direction: "sent",
            groupIdHex: hex("cc"),
            sender: sender,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            recordedAt: at,
            receivedAt: at
        )
    }

    private func editRecord(
        id: String,
        target: String,
        sender: String,
        text: String,
        at: UInt64
    ) -> AppMessageRecordFfi {
        appRecord(
            id: id,
            sender: sender,
            plaintext: text,
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, target])],
            at: at
        )
    }

    private func timelineRecord(
        id: String,
        groupId: String,
        sender: String,
        text: String,
        kind: UInt64,
        tags: [MessageTagFfi] = [],
        at: UInt64
    ) -> TimelineMessageRecordFfi {
        TimelineMessageRecordFfi(
            messageIdHex: id,
            sourceMessageIdHex: id,
            direction: "sent",
            groupIdHex: groupId,
            sender: sender,
            plaintext: text,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            timelineAt: at,
            receivedAt: at,
            replyToMessageIdHex: nil,
            replyPreview: nil,
            mediaJson: nil,
            media: [],
            groupSystem: nil,
            reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []),
            edit: nil,
            deleted: false,
            deletedByMessageIdHex: nil,
            invalidationStatus: nil
        )
    }
}
