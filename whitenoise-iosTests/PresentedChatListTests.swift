import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct PresentedChatListTests {
    @Test func expiringPreviewDisappearsWithoutAnMDKUpdate() async throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        var preview = chatListPreview(messageIdHex: "expiring", plaintext: "Secret preview")
        preview.retentionSeconds = 60
        // Whole-second expiry: round up so the visible check below starts at
        // least 2 s before expiry, whatever the fractional second.
        preview.retentionExpiresAt = UInt64(Date().timeIntervalSince1970.rounded(.up)) + 2
        let row = chatListRow(groupIdHex: "expiry", title: "Chat", lastMessage: preview)
        model.applyPresentedSnapshot(presentedChatSnapshot([row]))
        #expect(model.items.first?.searchHaystack.contains("secret preview") == true)
        try await eventually { model.items.first?.previewExpired == true }
        let expired = try #require(model.items.first)
        #expect(expired.previewExpired)
        #expect(expired.lastMessage == nil)
        #expect(!expired.searchHaystack.contains("secret preview"))
        #expect(ChatRow.previewPresentation(for: expired, activeAccountIdHex: nil,
            senderName: { _ in "Sender" }).body == L10n.string("Message expired"))
    }

    @Test func pendingLeaveOverridesCachedPreparedLeaveAction() throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        let row = chatListRow(groupIdHex: "pending-leave", title: "Chat")
        var snapshot = presentedChatSnapshot([row])
        snapshot.rows[0].actions = PresentedChatRowFfi.testActions(leave: true)
        model.applyPresentedSnapshot(snapshot)
        #expect(model.items.first?.departureAction == .leave)

        model.markGroupLeavePending(groupIdHex: row.groupIdHex)

        let pending = try #require(model.items.first)
        #expect(snapshot.rows[0].actions.canStartLeave)
        #expect(pending.actions?.canStartLeave == false)
        #expect(pending.departureStatus == .leaving)
        #expect(pending.departureAction == nil)
        #expect(!ChatListSwipeActionsPresentation.trailingActions(
            try #require(pending.actions), isMuted: false
        ).contains(.leave))

        snapshot.rows[0].row.selfMembership = .left
        snapshot.rows[0].row.leaveRequestPending = true
        snapshot.rows[0].actions = PresentedChatRowFfi.testActions(delete: true)
        model.applyPresentedSnapshot(snapshot)
        #expect(model.items.first?.departureAction == .deleteLocally)
    }

    @Test func preparedDraftChangesRefreshWithoutIdentityRevisionOrUnreadChanges() throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        let row = chatListRow(groupIdHex: "draft", title: "Chat", lastMessage: chatListPreview(messageIdHex: "last"), unreadCount: 3)
        var snapshot = presentedChatSnapshot([row])
        model.applyPresentedSnapshot(snapshot)
        #expect(model.items.first?.draftPreview == nil)
        snapshot.rows[0].preview = .draft(draft: ChatListDraftPreviewFfi(
            text: "Unsent text", textTruncated: false, attachmentCount: 0, attachmentKind: nil))
        model.applyPresentedSnapshot(snapshot)
        let draft = try #require(model.items.first)
        #expect(draft.draftPreview == "Unsent text")
        #expect(draft.row == row)
        #expect(draft.searchHaystack.contains("unsent text"))
        #expect(ChatRow.previewPresentation(for: draft, activeAccountIdHex: nil, senderName: { _ in "Sender" }).body == L10n.formatted("Draft: %@", "Unsent text"))
        snapshot.rows[0].preview = .message
        snapshot.rows[0].actions = PresentedChatRowFfi.testActions(read: true, leave: true)
        model.applyPresentedSnapshot(snapshot)
        #expect(model.items.first?.draftPreview == nil)
        #expect(model.items.first?.actions?.canMarkRead == true)
        #expect(model.items.first?.departureAction == .leave)
        #expect(model.items.first?.unreadCount == 3)
    }

    @Test func invitationCanShowSelectedMessageWithoutLosingInviteState() throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        let row = chatListRow(groupIdHex: "invite", pendingConfirmation: true, title: "Chat", lastMessage: chatListPreview(messageIdHex: "last", plaintext: "Invitation message"))
        model.applyPresentedSnapshot(presentedChatSnapshot([row]))
        let item = try #require(model.items.first)
        #expect(item.row.pendingConfirmation)
        #expect(ChatRow.previewPresentation(for: item, activeAccountIdHex: nil, senderName: { _ in "Sender" }).body == "Invitation message")
        var empty = presentedChatSnapshot([row])
        empty.rows[0].preview = .empty
        model.applyPresentedSnapshot(empty)
        let emptyItem = try #require(model.items.first)
        #expect(ChatRow.previewPresentation(for: emptyItem, activeAccountIdHex: nil, senderName: { _ in "Sender" }).body == L10n.string("No messages yet"))
    }

    @Test func avatarOnlySnapshotRefreshesPixelsWithoutChangingChatState() throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        let row = chatListRow(groupIdHex: "avatar", title: "Selected")
        var snapshot = presentedChatSnapshot([row])
        model.applyPresentedSnapshot(snapshot)
        let original = try #require(model.items.first)
        snapshot.rows[0].avatarAsset = AvatarAssetFfi(target: "opaque-target", reference: "opaque-reference",
            availability: .ready, acquisition: nil, contentRevision: 2, byteCount: 40)
        model.applyPresentedSnapshot(snapshot)
        let refreshed = try #require(model.items.first)
        #expect(refreshed.avatarAsset?.contentRevision == 2)
        #expect(refreshed.row == original.row)
        #expect(refreshed.title == original.title)
        #expect(refreshed.unreadCount == original.unreadCount)
        #expect(refreshed.isPinned == original.isPinned)
        snapshot.rows[0].avatarAsset = nil
        model.applyPresentedSnapshot(snapshot)
        #expect(model.items.first?.avatarAsset == nil)
    }

    @Test func boundedReplacementEvictsRowsWithoutDroppingTheOpenDestinationOrChangingBadges() async throws {
        let appState = AppState.test()
        let account = AccountSummaryFfi(label: "account", accountIdHex: "owner", localSigning: true, signedOut: false, running: true)
        appState.accountStore.accounts = [account]
        appState.applyAccountAttention(AccountAttentionSnapshotFfi(
            subscriptionGeneration: "attention", sequence: 0, accounts: [
                AccountAttentionEntryFfi(accountIdHex: "owner", state: .ready(total: AccountAttentionTotalFfi(
                    unreadCount: 500, unreadMentionCount: 0, unreadConversations: 5, attentionOnlyConversations: 1
                )))
            ]
        ))
        func snapshot(_ range: Range<Int>, sequence: UInt64, generation: String = "window") -> ChatListWindowSnapshotFfi {
            ChatListWindowSnapshotFfi(
                subscriptionGeneration: generation, sequence: sequence, view: .chats,
                rows: presentedChatSnapshot(range.map { chatListRow(groupIdHex: String($0), title: "Chat \($0)") }).rows,
                hasMoreBefore: range.lowerBound > 0, hasMoreAfter: true,
                anchor: .retained(groupIdHex: String(range.lowerBound), index: 0)
            )
        }
        let feed = ChatListWindowFeedDouble(initial: snapshot(0..<200, sequence: 0))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.items.count == 200 }
        model.retainDestination(groupIdHex: "0")
        feed.send(snapshot(50..<250, sequence: 1))
        try await eventually { model.item(groupIdHex: "249") != nil }
        #expect(model.items.count == 200)
        #expect(!model.items.contains { $0.id == "0" })
        #expect(model.item(groupIdHex: "0")?.title == "Chat 0")
        #expect(model.item(groupIdHex: "1") == nil)
        // A stale sequence and an old handle's generation are both ignored.
        feed.enqueueCommandResult(snapshot(0..<50, sequence: 0))
        await model.returnWindowToTop()
        feed.enqueueCommandResult(snapshot(0..<50, sequence: 99, generation: "old-handle"))
        await model.returnWindowToTop()
        #expect(feed.unusedCommandResults == 0)
        #expect(model.items.count == 200)
        #expect(model.item(groupIdHex: "249") != nil)
        #expect(appState.accountUnreadBadgeCount(forAccountIdHex: "owner") == 501)
        model.removeChatListRow(groupIdHex: "0")
        #expect(model.item(groupIdHex: "0") == nil)
        await model.bind(accountRef: nil)
    }

    @Test func openingAChatClearsItsManualUnreadReminderOnly() async throws {
        let appState = AppState.test()
        let reminded = chatListRow(groupIdHex: "reminded", title: "Reminded", manuallyMarkedUnread: true)
        let read = chatListRow(groupIdHex: "read", title: "Read")
        let remindedWithUnread = chatListRow(
            groupIdHex: "unread", title: "Unread", unreadCount: 2, manuallyMarkedUnread: true
        )
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: presentedChatSnapshot([reminded, read, remindedWithUnread]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        var cleared: [(accountRef: String, groupIdHex: String, manuallyUnread: Bool)] = []
        projection.setManuallyUnread = { accountRef, groupIdHex, manuallyUnread in
            cleared.append((accountRef, groupIdHex, manuallyUnread))
            return chatListRow(groupIdHex: groupIdHex, title: "Reminded")
        }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == true }

        // No call for a chat without a reminder, nor for one whose unread
        // messages the read marker will mark (which clears the reminder too).
        await model.clearManualUnreadReminderOnOpen(groupIdHex: "read")
        await model.clearManualUnreadReminderOnOpen(groupIdHex: "unread")
        #expect(cleared.isEmpty)

        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")
        #expect(cleared.count == 1)
        #expect(cleared.first?.accountRef == "owner")
        #expect(cleared.first?.groupIdHex == "reminded")
        #expect(cleared.first?.manuallyUnread == false)
        #expect(model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == false)
        #expect(model.item(groupIdHex: "reminded")?.hasUnread == false)
        await model.bind(accountRef: nil)
    }

    @Test func manualUnreadClearAfterAnAccountSwitchIsNotApplied() async throws {
        let appState = AppState.test()
        let reminded = chatListRow(groupIdHex: "reminded", title: "Reminded", manuallyMarkedUnread: true)
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: presentedChatSnapshot([reminded]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        projection.setManuallyUnread = { _, groupIdHex, _ in
            await model.bind(accountRef: nil)
            return chatListRow(groupIdHex: groupIdHex, title: "Reminded")
        }
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == true }

        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")

        #expect(model.item(groupIdHex: "reminded") == nil)
    }

    @Test func aRetainedChatKeepsItsClearedReminderAfterTheWindowDropsIt() async throws {
        let appState = AppState.test()
        let reminded = chatListRow(groupIdHex: "reminded", title: "Reminded", manuallyMarkedUnread: true)
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: presentedChatSnapshot([reminded]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        var calls: [(accountRef: String, groupIdHex: String, manuallyUnread: Bool)] = []
        projection.setManuallyUnread = { accountRef, groupIdHex, manuallyUnread in
            calls.append((accountRef, groupIdHex, manuallyUnread))
            return chatListRow(groupIdHex: groupIdHex, title: "Reminded")
        }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == true }
        model.retainDestination(groupIdHex: "reminded")

        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")
        #expect(calls.count == 1)

        // The window drops the chat, as the Unread filter does once it is read.
        feed.send(ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 1, view: .chats,
            rows: presentedChatSnapshot([]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        try await eventually { !model.items.contains { $0.id == "reminded" } }

        // A foreground resume runs the open-time clear again.
        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")

        #expect(calls.count == 1)
        #expect(model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == false)
        await model.bind(accountRef: nil)
    }

    @Test func aSwipedManualUnreadSetAppliesTheReturnedRow() async throws {
        let (model, projection, appState) = try await boundChatList(rows: [chatListRow(groupIdHex: "read", title: "Read")])
        var calls: [(accountRef: String, groupIdHex: String, manuallyUnread: Bool)] = []
        projection.setManuallyUnread = { accountRef, groupIdHex, manuallyUnread in
            calls.append((accountRef, groupIdHex, manuallyUnread))
            return chatListRow(groupIdHex: groupIdHex, title: "Read", manuallyMarkedUnread: manuallyUnread)
        }

        let outcome = await model.setManuallyUnread(groupIdHex: "read", manuallyUnread: true)

        #expect(outcome == .applied)
        #expect(calls.count == 1)
        #expect(calls.first?.accountRef == "owner")
        #expect(calls.first?.groupIdHex == "read")
        #expect(calls.first?.manuallyUnread == true)
        #expect(model.item(groupIdHex: "read")?.row.manuallyMarkedUnread == true)
        await model.bind(accountRef: nil)
        withExtendedLifetime(appState) {}
    }

    @Test func aManualUnreadSetThatFailsReportsFailureAndKeepsTheRow() async throws {
        let reminded = chatListRow(groupIdHex: "reminded", title: "Reminded", manuallyMarkedUnread: true)
        let (model, projection, appState) = try await boundChatList(rows: [reminded])
        projection.setManuallyUnread = { _, _, _ in throw MarmotKitError.Runtime(details: "offline") }

        let outcome = await model.setManuallyUnread(groupIdHex: "reminded", manuallyUnread: false)

        #expect(outcome == .failed)
        #expect(model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == true)
        await model.bind(accountRef: nil)
        withExtendedLifetime(appState) {}
    }

    @Test func aSwipedManualUnreadSetAfterAnAccountSwitchIsSuperseded() async throws {
        let (model, projection, appState) = try await boundChatList(rows: [chatListRow(groupIdHex: "read", title: "Read")])
        projection.setManuallyUnread = { _, groupIdHex, _ in
            await model.bind(accountRef: nil)
            return chatListRow(groupIdHex: groupIdHex, title: "Read", manuallyMarkedUnread: true)
        }

        let outcome = await model.setManuallyUnread(groupIdHex: "read", manuallyUnread: true)

        #expect(outcome == .superseded)
        // The stale answer's row is not stored after the switch.
        #expect(model.item(groupIdHex: "read") == nil)
        withExtendedLifetime(appState) {}
    }

    @Test func aManualUnreadSetKeepsANewerRowThatArrivedDuringTheCall() async throws {
        let appState = AppState.test()
        let read = chatListRow(groupIdHex: "read", title: "Read")
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: presentedChatSnapshot([read]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        projection.setManuallyUnread = { _, groupIdHex, manuallyUnread in
            // The subscription delivers a newer row while the call is in flight.
            feed.send(ChatListWindowSnapshotFfi(
                subscriptionGeneration: "window", sequence: 1, view: .chats,
                rows: presentedChatSnapshot([chatListRow(groupIdHex: "read", title: "Read", unreadCount: 1)]).rows,
                hasMoreBefore: false, hasMoreAfter: false, anchor: .top
            ))
            try await eventually { model.item(groupIdHex: "read")?.row.unreadCount == 1 }
            return chatListRow(groupIdHex: groupIdHex, title: "Read", manuallyMarkedUnread: manuallyUnread)
        }
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "read") != nil }

        let outcome = await model.setManuallyUnread(groupIdHex: "read", manuallyUnread: true)

        #expect(outcome == .superseded)
        #expect(model.item(groupIdHex: "read")?.row.unreadCount == 1)
        await model.bind(accountRef: nil)
        withExtendedLifetime(appState) {}
    }

    @Test func aManualUnreadSetStillAppliesWhenOnlyADerivedValueChangedDuringTheCall() async throws {
        let appState = AppState.test()
        var preview = chatListPreview(messageIdHex: "expiring", plaintext: "Secret preview")
        preview.retentionSeconds = 60
        // Whole-second expiry: round up so the preview is still live when the call starts.
        preview.retentionExpiresAt = UInt64(Date().timeIntervalSince1970.rounded(.up)) + 2
        let row = chatListRow(groupIdHex: "expiry", title: "Chat", lastMessage: preview)
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: presentedChatSnapshot([row]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        projection.setManuallyUnread = { _, _, _ in
            // The preview expires during the call; the Marmot row itself does not change.
            try await eventually { model.item(groupIdHex: "expiry")?.previewExpired == true }
            return row
        }
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "expiry") != nil }

        let outcome = await model.setManuallyUnread(groupIdHex: "expiry", manuallyUnread: true)

        #expect(outcome == .applied)
        #expect(model.item(groupIdHex: "expiry")?.previewExpired == true)
        await model.bind(accountRef: nil)
        withExtendedLifetime(appState) {}
    }

    /// A chat this account left, or a direct chat with a blocked peer, shows
    /// only avatars MDK already stored: MDK holds them, and a request from
    /// the row would end the hold. So does a group whose picture is a blocked
    /// person's, and every row waits for its own account's block list.
    @Test func endedChatsAndBlockedDirectPeersHoldTheirAvatars() async throws {
        let appState = AppState.test()
        let peer = hex("22")
        func presented(
            _ row: ChatListRowFfi, peerId: String? = nil, avatarSource: PresentationSourceFfi = .groupFallback
        ) -> PresentedChatRowFfi {
            PresentedChatRowFfi(
                row: row,
                presentation: ConversationPresentationFfi(
                    title: .literal(text: row.title),
                    avatar: .placeholder(stableSeed: row.groupIdHex, source: avatarSource),
                    titleSource: .group, avatarSource: avatarSource, peerId: peerId, resolution: .lastKnown
                ),
                avatarAsset: nil
            )
        }
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats,
            rows: [
                presented(chatListRow(groupIdHex: "active", title: "Active")),
                presented(chatListRow(groupIdHex: "ended", title: "Ended", selfMembership: .left)),
                presented(chatListRow(groupIdHex: "direct", title: "Direct", conversationKind: .direct), peerId: peer),
                presented(chatListRow(groupIdHex: "pictured", title: "Pictured"), peerId: peer, avatarSource: .peerProfile)
            ],
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "direct") != nil }

        // Before the block list loads, no row can tell whether its peer is blocked.
        #expect(model.item(groupIdHex: "active")?.avatarsHeld == true)
        model.applyBlockedAccounts([], account: "owner")
        #expect(model.item(groupIdHex: "active")?.avatarsHeld == false)
        #expect(model.item(groupIdHex: "ended")?.avatarsHeld == true)
        #expect(model.item(groupIdHex: "direct")?.avatarsHeld == false)
        #expect(model.item(groupIdHex: "pictured")?.avatarsHeld == false)
        // MDK names a peer for both groups of two, but only one shows their picture.
        #expect(model.item(groupIdHex: "direct")?.directPeerAccountIdHex == peer)
        #expect(model.item(groupIdHex: "direct")?.avatarOwnerAccountIdHex == nil)
        #expect(model.item(groupIdHex: "pictured")?.avatarOwnerAccountIdHex == peer)
        model.applyBlockedAccounts([peer], account: "owner")
        #expect(model.item(groupIdHex: "direct")?.avatarsHeld == true)
        #expect(model.item(groupIdHex: "pictured")?.avatarsHeld == true)
        #expect(model.item(groupIdHex: "active")?.avatarsHeld == false)

        // Another profile's rows wait for that profile's own list.
        await model.bind(accountRef: "second", mode: .window(.chats))
        try await eventually { model.currentAccount == "second" && model.item(groupIdHex: "active") != nil }
        #expect(model.item(groupIdHex: "active")?.avatarsHeld == true)
        await model.bind(accountRef: nil)
    }

    @Test func aLocalRebuildDuringTheClearKeepsTheClearedRowForTheRetainedChat() async throws {
        let appState = AppState.test()
        let peer = hex("22")
        let reminded = chatListRow(
            groupIdHex: "reminded", title: "Reminded", manuallyMarkedUnread: true, conversationKind: .direct
        )
        let presented = PresentedChatRowFfi(
            row: reminded,
            presentation: ConversationPresentationFfi(
                title: .literal(text: reminded.title),
                avatar: .placeholder(stableSeed: reminded.groupIdHex, source: .groupFallback),
                titleSource: .group, avatarSource: .groupFallback, peerId: peer, resolution: .lastKnown
            ),
            avatarAsset: nil
        )
        let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 0, view: .chats, rows: [presented],
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        var calls = 0
        projection.setManuallyUnread = { _, groupIdHex, _ in
            calls += 1
            model.applyBlockedAccounts([peer], account: "owner")
            return chatListRow(groupIdHex: groupIdHex, title: "Reminded", conversationKind: .direct)
        }
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == true }
        model.retainDestination(groupIdHex: "reminded")

        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")
        #expect(calls == 1)
        #expect(model.item(groupIdHex: "reminded")?.previewText == L10n.string("You blocked this user"))

        feed.send(ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window", sequence: 1, view: .chats,
            rows: presentedChatSnapshot([]).rows,
            hasMoreBefore: false, hasMoreAfter: false, anchor: .top
        ))
        try await eventually { !model.items.contains { $0.id == "reminded" } }

        await model.clearManualUnreadReminderOnOpen(groupIdHex: "reminded")

        #expect(calls == 1)
        #expect(model.item(groupIdHex: "reminded")?.row.manuallyMarkedUnread == false)
        await model.bind(accountRef: nil)
    }

    @Test func transientInactivePreservesWindowSnapshotAndLiveSubscription() async throws {
        let appState = AppState.test()
        let account = AccountSummaryFfi(label: "account", accountIdHex: "owner", localSigning: true, signedOut: false, running: true)
        appState.accountStore.accounts = [account]
        func snapshot(_ ids: [String], sequence: UInt64) -> ChatListWindowSnapshotFfi {
            ChatListWindowSnapshotFfi(
                subscriptionGeneration: "window",
                sequence: sequence,
                view: .chats,
                rows: presentedChatSnapshot(ids.map { chatListRow(groupIdHex: $0, title: "Chat \($0)") }).rows,
                hasMoreBefore: false,
                hasMoreAfter: false,
                anchor: .top
            )
        }
        let feed = ChatListWindowFeedDouble(initial: snapshot(["a", "b"], sequence: 0))
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }
        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.windowSnapshot?.rows.count == 2 }

        // Transient `.inactive` (Face ID / Control Center / App Switcher) must
        // keep the runtime usable for live list subscriptions and never wipe
        // `windowSnapshot` to empty.
        appState.setAppSceneActive(false)
        #expect(!appState.isAppSceneActive)
        #expect(appState.canUseLiveRuntimeWork)
        #expect(model.windowSnapshot?.rows.count == 2)
        #expect(model.items.map(\.id) == ["a", "b"])

        // Live updates continue to flow while transiently inactive.
        feed.send(snapshot(["a", "b", "c"], sequence: 1))
        try await eventually { model.windowSnapshot?.rows.count == 3 }
        #expect(model.items.map(\.id) == ["a", "b", "c"])

        // Rebinding the same account and mode while inactive preserves the
        // window snapshot rather than blanking the list to "No Chats".
        await model.bind(accountRef: "owner", force: true, mode: .window(.chats))
        #expect(model.windowSnapshot?.rows.count == 3)

        // Switching modes or accounts still clears the previous window snapshot.
        await model.bind(accountRef: nil)
        #expect(model.windowSnapshot == nil)
    }

    @Test func snapshotTimingWaitsForDeferredPresentationAndRequiresConsent() async throws {
        let appState = AppState.test()
        let model = ChatsListViewModel(appState: appState)
        let snapshot = presentedChatSnapshot([chatListRow(groupIdHex: "timed", title: "Selected")])
        model.applyPresentedSnapshot(snapshot)
        let stages = Mutex<[ProductTimingStage]>([])
        appState.productAnalytics.activateSink(timing: { stage, _, _ in stages.withLock { $0.append(stage) } }) { _ in }
        let transition = model.beginPinOrderUITransition()
        model.applyPresentedSnapshot(snapshot)
        #expect(stages.withLock { $0.isEmpty })
        #expect(model.finishPinOrderUITransition(transitionID: transition, orderedGroupIds: nil))
        try await eventually { stages.withLock { $0.contains(.inboxSnapshot) } }
        #expect(stages.withLock { $0.filter { $0 == .inboxSnapshot }.count } == 1)
        appState.productAnalytics.replaceSink(nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func createdChatResolvesBeforeAndAfterMissingPresentedRowRead() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            let projection = ChatListProjectionDouble()
            let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
            await model.bind(accountRef: "account")
            let row = chatListRow(groupIdHex: "created", title: "Created chat")
            appState.noteCreatedChatListRow(accountRef: "account", row: row)
            var reads = 0
            projection.presentedRow = { [weak model] account, group in
                reads += 1
                #expect(account == "account" && group == "created")
                #expect(model?.item(groupIdHex: group)?.title == "Created chat")
                return nil
            }
            appState.presentChat(groupIdHex: row.groupIdHex)
            await model.refreshRow(groupIdHex: row.groupIdHex)
            #expect(reads > 0)
            #expect(model.item(groupIdHex: row.groupIdHex)?.title == "Created chat")
            await model.bind(accountRef: nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func targetedReadSurvivesUnrelatedRowsButPreservesNewerTarget(targetChanges: Bool) async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            let projection = ChatListProjectionDouble()
            let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
            await model.bind(accountRef: "account")
            let selected = ConversationPresentationFfi(
                title: .literal(text: "Selected title"), avatar: .placeholder(stableSeed: "stable", source: .groupFallback),
                titleSource: .group, avatarSource: .groupFallback, peerId: nil, resolution: .lastKnown
            )
            let row = chatListRow(groupIdHex: "target", title: "Old title")
            projection.presentedRow = { [weak model] _, _ in
                model?.applyChatListRow(chatListRow(groupIdHex: "unrelated", title: "Other chat"))
                if targetChanges { model?.applyChatListRow(chatListRow(groupIdHex: "target", title: "Newer title")) }
                return PresentedChatRowFfi(row: row, presentation: selected, avatarAsset: nil)
            }
            await model.refreshRow(groupIdHex: row.groupIdHex)
            #expect(model.item(groupIdHex: row.groupIdHex)?.title == (targetChanges ? "Newer title" : "Selected title"))
            #expect(model.item(groupIdHex: "unrelated") != nil)
            await model.bind(accountRef: nil)
        }
    }

    @Test func selectedPresentationWinsOverLegacyFieldsAndPreservesUnreadChanges() throws {
        var row = chatListRow(groupIdHex: "presented", title: "Legacy title", avatarUrl: "https://legacy.example/avatar")
        let selected = ConversationPresentationFfi(
            title: .literal(text: "Selected title"),
            avatar: .placeholder(stableSeed: "stable", source: .groupFallback),
            titleSource: .group, avatarSource: .groupFallback, peerId: nil, resolution: .lastKnown
        )
        let appState = AppState.test()
        let model = ChatsListViewModel(appState: appState)
        let version = PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 1)
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: row, presentation: selected, avatarAsset: nil)], presentationVersion: version
        ))
        #expect(model.items.first?.title == "Selected title")
        #expect(model.items.first?.avatarURL == nil)
        #expect(model.items.first?.avatarSeed == "stable")
        row.unreadCount = 4
        row.hasUnread = true
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: row, presentation: selected, avatarAsset: nil)], presentationVersion: version
        ))
        #expect(model.items.first?.unreadCount == 4)
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(rows: [], presentationVersion: version))
        #expect(model.items.isEmpty)
    }

    @Test(arguments: [false, true])
    func localNicknameOverridesSelectedDirectTitleAndRefreshesWithoutHydration(archived: Bool) async throws {
        let appState = AppState.test()
        let suite = "PresentedChatNicknames.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        appState.profileStore.contactNicknameDefaults = defaults
        let owner = String(repeating: "aa", count: 32)
        let secondOwner = String(repeating: "bb", count: 32)
        let peer = String(repeating: "cc", count: 32)
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "first", accountIdHex: owner, localSigning: true, signedOut: false, running: false),
            AccountSummaryFfi(label: "second", accountIdHex: secondOwner, localSigning: true, signedOut: false, running: false)
        ]
        appState.activeAccountRef = "first"
        appState.setContactNickname("Bestie", forAccountIdHex: peer)
        let model = ChatsListViewModel(appState: appState)
        let row = chatListRow(groupIdHex: "nickname-chat", archived: archived, title: "Legacy", conversationKind: .direct)
        let selected = ConversationPresentationFfi(
            title: .literal(text: "Public name"),
            avatar: .remoteImage(url: "https://example.com/selected.png", cacheKey: "selected-avatar"),
            titleSource: .peerProfile, avatarSource: .peerProfile, peerId: peer, resolution: .lastKnown
        )
        let snapshot = PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: row, presentation: selected, avatarAsset: nil)],
            presentationVersion: PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 1)
        )
        model.applyPresentedSnapshot(snapshot)
        #expect((archived ? model.archivedItems : model.items).first?.title == "Bestie")
        #expect(model.item(groupIdHex: row.groupIdHex)?.selectedAvatar == selected.avatar)
        #expect(model.item(groupIdHex: row.groupIdHex)?.avatarSeed == peer)
        #expect(model.item(groupIdHex: row.groupIdHex)?.searchHaystack.contains("bestie") == true)
        let unchangedRevision = model.visibleRowsRevision
        model.refreshDisplayProjections()
        #expect(model.visibleRowsRevision == unchangedRevision)

        appState.setContactNickname("Buddy", forAccountIdHex: peer)
        model.refreshDisplayProjections()
        #expect(model.item(groupIdHex: row.groupIdHex)?.title == "Buddy")
        #expect(model.item(groupIdHex: row.groupIdHex)?.searchHaystack.contains("bestie") == false)
        model.applyPresentedSnapshot(snapshot)
        #expect(model.item(groupIdHex: row.groupIdHex)?.title == "Buddy")

        appState.activeAccountRef = "second"
        model.refreshDisplayProjections()
        #expect(model.item(groupIdHex: row.groupIdHex)?.title == "Public name")
        appState.activeAccountRef = "first"
        appState.setContactNickname(nil, forAccountIdHex: peer)
        model.refreshDisplayProjections()
        #expect(model.item(groupIdHex: row.groupIdHex)?.title == "Public name")
        #expect(appState.profileStore.queuedProfileProjectionLoadIDs.isEmpty)
        #expect(appState.profileStore.queuedProfileFetchIDs.isEmpty)
    }

    @Test func nicknameDoesNotReplaceGroupTitlesOrUnavailableConversation() {
        var row = chatListRow(groupIdHex: "group", title: "Legacy", conversationKind: .group)
        var selected = ConversationPresentationFfi(
            title: .literal(text: "Project room"), avatar: .placeholder(stableSeed: "group", source: .groupFallback),
            titleSource: .group, avatarSource: .groupFallback, peerId: "peer", resolution: .lastKnown
        )
        #expect(SelectedChatPresentation.display(selected, row: row, nickname: "Bestie").title == "Project room")
        row.conversationKind = .direct
        selected.title = .unavailableConversation
        #expect(SelectedChatPresentation.display(selected, row: row, nickname: "Bestie").title
            == L10n.string("Conversation unavailable"))
        selected.title = .literal(text: "Public name")
        selected.peerId = nil
        #expect(SelectedChatPresentation.display(selected, row: row, nickname: "Bestie").title == "Public name")
    }

    @Test func namedTwoMemberGroupKeepsItsNameOverPeerNickname() {
        // MDK reports a peer for a named 2-member group; only a peer-sourced title takes the nickname.
        let row = chatListRow(groupIdHex: "pair", title: "Legacy", conversationKind: .direct)
        var selected = ConversationPresentationFfi(
            title: .literal(text: "Project room"), avatar: .placeholder(stableSeed: "pair", source: .groupFallback),
            titleSource: .group, avatarSource: .groupFallback, peerId: "peer", resolution: .lastKnown
        )
        #expect(SelectedChatPresentation.headerTitle(for: selected, nickname: "Bestie") == "Project room")
        #expect(SelectedChatPresentation.display(selected, row: row, nickname: "Bestie").title == "Project room")

        selected.title = .literal(text: "Public name")
        for source in [PresentationSourceFfi.peerProfile, .peerFallback] {
            selected.titleSource = source
            #expect(SelectedChatPresentation.headerTitle(for: selected, nickname: "Bestie") == "Bestie")
            #expect(SelectedChatPresentation.display(selected, row: row, nickname: "Bestie").title == "Bestie")
        }
        selected.titleSource = .peerProfile
        #expect(SelectedChatPresentation.headerTitle(for: selected, nickname: nil) == "Public name")
    }

    @Test func selectedAvatarRejectsPrivateURLsAndUsesLocalizableFallbacks() {
        let row = chatListRow(groupIdHex: "presented", title: "Legacy title")
        let selected = ConversationPresentationFfi(
            title: .unavailableConversation, avatar: .remoteImage(url: "https://127.0.0.1/private", cacheKey: "selected"),
            titleSource: .unknownFallback, avatarSource: .peerProfile, peerId: "peer", resolution: .fallback
        )
        let display = SelectedChatPresentation.display(selected, row: row)
        #expect(display.avatarURL == nil)
        #expect(display.title == L10n.string("Conversation unavailable"))
        #expect(display.avatarSeed == "peer")
    }

    @Test func inviteAcceptanceEnablesAvatarAndUpdatesAcrossRevisionsAndRemoval() throws {
        let state = AppState.test()
        let model = ChatsListViewModel(appState: state)
        let peer = hex("aa")
        let pendingRow = chatListRow(
            groupIdHex: "invite-avatar",
            pendingConfirmation: true,
            title: "Alice",
            conversationKind: .direct
        )
        let selected = ConversationPresentationFfi(
            title: .literal(text: "Alice"),
            avatar: .remoteImage(url: "https://example.com/alice.png", cacheKey: "alice-v1"),
            titleSource: .peerProfile,
            avatarSource: .peerProfile,
            peerId: peer,
            resolution: .lastKnown
        )
        let pendingAsset = AvatarAssetFfi(
            target: "peer-target",
            reference: nil,
            availability: .missing,
            acquisition: nil,
            contentRevision: 0,
            byteCount: 0
        )
        let version = PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 1)
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: pendingRow, presentation: selected, avatarAsset: pendingAsset)],
            presentationVersion: version
        ))
        let inviteItem = try #require(model.items.first)
        #expect(inviteItem.row.pendingConfirmation)
        #expect(!state.pendingInviteAvatarReveals.showsAvatars(
            pendingInvite: inviteItem.row.pendingConfirmation,
            account: state.activeAccountRef,
            groupIdHex: inviteItem.id
        ))

        // Accepting the invite makes the delivered avatar asset eligible and
        // subsequent content-revision updates and deliberate removals converge cleanly.
        var acceptedRow = pendingRow
        acceptedRow.pendingConfirmation = false
        let rev1 = AvatarAssetFfi(
            target: "peer-target",
            reference: "ref-alice",
            availability: .ready,
            acquisition: nil,
            contentRevision: 1,
            byteCount: 80
        )
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: acceptedRow, presentation: selected, avatarAsset: rev1)],
            presentationVersion: PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 2)
        ))
        let accepted = try #require(model.items.first)
        #expect(!accepted.row.pendingConfirmation)
        #expect(accepted.avatarAsset?.contentRevision == 1)
        #expect(state.pendingInviteAvatarReveals.showsAvatars(
            pendingInvite: accepted.row.pendingConfirmation,
            account: state.activeAccountRef,
            groupIdHex: accepted.id
        ))

        let rev2 = AvatarAssetFfi(
            target: "peer-target",
            reference: "ref-alice",
            availability: .ready,
            acquisition: nil,
            contentRevision: 2,
            byteCount: 95
        )
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: acceptedRow, presentation: selected, avatarAsset: rev2)],
            presentationVersion: PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 3)
        ))
        #expect(model.items.first?.avatarAsset?.contentRevision == 2)

        let removedPresentation = ConversationPresentationFfi(
            title: .literal(text: "Alice"),
            avatar: .placeholder(stableSeed: peer, source: .peerFallback),
            titleSource: .peerProfile,
            avatarSource: .peerFallback,
            peerId: peer,
            resolution: .lastKnown
        )
        model.applyPresentedSnapshot(PresentedChatListSnapshotFfi(
            rows: [PresentedChatRowFfi(row: acceptedRow, presentation: removedPresentation, avatarAsset: nil)],
            presentationVersion: PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 4)
        ))
        #expect(model.items.first?.avatarAsset == nil)
        #expect(model.items.first?.avatarURL == nil)
    }
}
