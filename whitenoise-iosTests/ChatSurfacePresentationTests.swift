import CoreGraphics
import Foundation
import MarmotKit
import Testing
import SwiftUI
import UIKit
@testable import whitenoise_ios

@MainActor
struct ChatSurfacePresentationTests {
    @Test func reportActionMenuFitsSmallScreensAndRetainsScrollableActions() {
        let count = MessageActionsPresentation.actionCount(canRetry: false, canInteract: true,
            canForward: true, canEdit: true, canViewEditHistory: true, canDelete: true, canReport: true)
        let height = MessageActionsPresentation.visibleActionHeight(actionCount: count,
            containerHeight: 568, showsReactions: true)
        let layout = MessageActionsOverlayLayout.resolve(sourceFrame: CGRect(x: 20, y: 200, width: 200, height: 100),
            containerHeight: 568, actionMenuHeight: height, showsReactions: true)
        #expect(height < MessageActionsPresentation.actionMenuHeight(actionCount: count))
        #expect(layout.groupTop >= 0)
        #expect(layout.groupTop + layout.groupHeight <= 568)
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility3])
    func confirmationKeepsDeliveryFooterSizeStable(dynamicType: DynamicTypeSize) {
        func size(_ status: MessageStatus) -> CGSize {
            let host = UIHostingController(rootView: MessageMetadataFooter(
                caption: .timestamp("12:34"), isEdited: false, status: status, isFromMe: true
            ).environment(\.dynamicTypeSize, dynamicType))
            return host.sizeThatFits(in: CGSize(width: 300, height: 100))
        }
        let pending = size(.sending)
        let confirmed = size(.sent)
        #expect(abs(pending.height - confirmed.height) < 0.1)
        #expect(abs(pending.width - confirmed.width) < 0.1)
    }

    @Test func deliveryFooterDistinguishesPendingAndConfirmedSends() throws {
        let sent = MessageFooterPresentation.value(for: .sent, isFromMe: true)
        let sending = MessageFooterPresentation.value(for: .sending, isFromMe: true)
        let sentImage = try #require(sent.systemImage)
        let sendingImage = try #require(sending.systemImage)
        #expect(sentImage != sendingImage)
        #expect(MessageFooterPresentation.value(for: .failed, isFromMe: true).isFailure)
        #expect(MessageFooterPresentation.value(for: .received, isFromMe: false).systemImage == nil)
    }

    @Test func actionableFailuresKeepASeparateTimeOnlyForEditedOrReportedMessages() throws {
        func notice(
            _ status: MessageStatus = .failed, deleted: Bool = false, edited: Bool = false,
            reported: Bool = false, action: (() -> Void)? = {}
        ) -> MessageFailureNotice? {
            MessageFailureNotice(status: status, isDeleted: deleted, isEdited: edited, hasReports: reported, action: action)
        }
        #expect(try #require(notice()).showsTimestamp == false)
        #expect(try #require(notice(edited: true)).showsTimestamp)
        #expect(try #require(notice(reported: true)).showsTimestamp)
        #expect(notice(deleted: true) == nil)
        #expect(notice(action: nil) == nil)
        #expect(notice(.sent) == nil)
    }

    @Test func durablePendingRowsKeepRetryActionAvailable() {
        #expect(MessageRetryPresentation.isAvailable(status: .sending, hasRetryableSend: true))
        #expect(MessageRetryPresentation.isAvailable(status: .failed, hasRetryableSend: true))
        #expect(!MessageRetryPresentation.isAvailable(status: .sent, hasRetryableSend: true))
        #expect(!MessageRetryPresentation.isAvailable(status: .sending, hasRetryableSend: false))
    }

    @Test func mediaUploadIndicatorOnlyAppearsForPendingLocalMedia() {
        let pending = MessageMediaAttachment(
            id: "pending-image",
            reference: nil,
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            dim: "640x480",
            localData: Data([1])
        )
        let unresolvedRemote = MessageMediaAttachment(
            id: "remote-image",
            reference: nil,
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            dim: "640x480",
            localData: nil
        )

        #expect(MessageMediaUploadPresentation.showsIndicator(status: .sending, items: [pending]))
        #expect(!MessageMediaUploadPresentation.showsIndicator(status: .sent, items: [pending]))
        #expect(!MessageMediaUploadPresentation.showsIndicator(status: .failed, items: [pending]))
        #expect(!MessageMediaUploadPresentation.showsIndicator(status: .sending, items: [unresolvedRemote]))
        #expect(!MessageMediaUploadPresentation.showsIndicator(status: .sending, items: []))
    }

    @Test func pendingAudioShowsUploadInsideItsPillInsteadOfTheMediaOverlay() {
        let pendingAudio = MessageMediaAttachment(
            id: "pending-voice",
            reference: nil,
            fileName: "voice.m4a",
            mediaType: "audio/mp4",
            dim: nil,
            localData: Data([1])
        )
        let pendingImage = MessageMediaAttachment(
            id: "pending-image",
            reference: nil,
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            dim: "640x480",
            localData: Data([1])
        )

        #expect(!MessageMediaUploadPresentation.showsIndicator(status: .sending, items: [pendingAudio]))
        #expect(MessageMediaUploadPresentation.showsIndicator(status: .sending, items: [pendingAudio, pendingImage]))
        #expect(MessageMediaUploadPresentation.isUploading(pendingAudio, status: .sending))
        #expect(!MessageMediaUploadPresentation.isUploading(pendingAudio, status: .sent))
        #expect(!MessageMediaUploadPresentation.isUploading(pendingAudio, status: .failed))
    }

    @Test func reactionSummaryCombinesEmojisAndTotalCount() throws {
        let summary = try #require(ReactionSummaryPresentation.value(from: [
            .init(emoji: "👍", count: 4, mine: false),
            .init(emoji: "❤️", count: 3, mine: true),
            .init(emoji: "😂", count: 2, mine: false),
            .init(emoji: "😮", count: 1, mine: false),
        ]))

        #expect(summary.emojis == ["❤️", "👍", "😂"])
        #expect(summary.totalCount == 10)
        #expect(summary.mine)
        #expect(ReactionSummaryPresentation.value(from: []) == nil)
    }

    @Test func emojiSearchPrefersExactAndPrefixNames() {
        let entries = [
            EmojiCatalogEntry(emoji: "😂", name: "face with tears of joy", group: 0, keywords: ["laugh"]),
            EmojiCatalogEntry(emoji: "😊", name: "smiling face", group: 0, keywords: ["happy"]),
            EmojiCatalogEntry(emoji: "❤️", name: "red heart", group: 7, keywords: ["love"]),
        ]

        #expect(EmojiCatalogSearch.results(in: entries, query: "smiling").map(\.emoji) == ["😊"])
        #expect(EmojiCatalogSearch.results(in: entries, query: "love").map(\.emoji) == ["❤️"])
        #expect(EmojiCatalogSearch.results(in: entries, query: "face joy").map(\.emoji) == ["😂"])
    }

    @Test func emojiCatalogDecodingPrecomputesCaseInsensitiveSearchTerms() throws {
        let data = Data(#"[{"e":"x","n":"Smiling FACE","g":0,"k":["HAPPY","Joy"]}]"#.utf8)
        let entry = try #require(JSONDecoder().decode([EmojiCatalogEntry].self, from: data).first)

        #expect(entry.nameLowercased == "smiling face")
        #expect(entry.keywordsLowercased == ["happy", "joy"])
        #expect(EmojiCatalogSearch.results(in: [entry], query: "FACE joy") == [entry])
    }

    @Test func aFutureRowSharesTodayUntilThatDayArrives() {
        let cache = ConversationDaySectionProjectionCache()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let rows = [
            TimelineItem.systemEvent(id: "today", event: .groupCreated, timestamp: 86_400),
            TimelineItem.systemEvent(id: "future", event: .rosterChanged, timestamp: 172_800)
        ]
        let today = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, now: Date(timeIntervalSince1970: 86_400))
        #expect(today.orderedHeaderIDs == [rows[0].id])
        #expect(today.headerIDByItemID[rows[1].id] == rows[0].id)
        let tomorrow = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, now: Date(timeIntervalSince1970: 172_800))
        #expect(tomorrow.orderedHeaderIDs == [rows[0].id, rows[1].id])
        #expect(tomorrow.headerIDByItemID[rows[1].id] == rows[1].id)
    }

    @Test func timelineDaySectionsReuseGenerationAndInvalidateForCalendarContext() {
        let cache = ConversationDaySectionProjectionCache()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_US")
        let items = [
            TimelineItem.systemEvent(id: "1", event: .groupCreated, timestamp: 86_400),
            TimelineItem.systemEvent(id: "2", event: .rosterChanged, timestamp: 86_401),
            TimelineItem.systemEvent(id: "3", event: .groupArchived, timestamp: 172_800),
        ]

        let first = cache.headingsProjection(for: items, generation: 1, calendar: calendar, locale: locale)
        #expect(first.orderedHeaderIDs == [items[0].id, items[2].id])
        #expect(first.headerIDByItemID[items[1].id] == items[0].id)

        // The generation stands in for the items: the same key returns the cached
        // projection, and any change to the key rebuilds from the items passed.
        #expect(cache.headingsProjection(for: [], generation: 1, calendar: calendar, locale: locale) == first)

        calendar.timeZone = TimeZone(secondsFromGMT: 3_600)!
        #expect(cache.headingsProjection(for: [], generation: 1, calendar: calendar, locale: locale).headings.isEmpty)

        let french = Locale(identifier: "fr_FR")
        let rebuilt = cache.headingsProjection(for: items, generation: 1, calendar: calendar, locale: french)
        #expect(rebuilt.headerIDByItemID.count == items.count)

        #expect(cache.headingsProjection(for: [], generation: 2, calendar: calendar, locale: french).headings.isEmpty)

        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = calendar.timeZone
        #expect(cache.headingsProjection(for: items, generation: 2, calendar: iso, locale: french).headerIDByItemID.count == items.count)
    }

    @Test func compactBubblesReserveReadableOppositeMargin() {
        #expect(ChatBubbleMetrics.compactOppositeInset >= 44)
    }

    @Test func replyPreviewCloseControlClearsTheAppleMinimumTapTarget() {
        #expect(ReplyPreviewLayout.closeHitSize >= 44)
    }

    @Test func singleEmojiMessagesUseStickerPresentation() {
        #expect(SingleEmojiMessagePresentation.emoji(in: "😀") == "😀")
        #expect(SingleEmojiMessagePresentation.emoji(in: "  ❤️\n") == "❤️")
        #expect(SingleEmojiMessagePresentation.emoji(in: "👨‍👩‍👧‍👦") == "👨‍👩‍👧‍👦")
        #expect(SingleEmojiMessagePresentation.emoji(in: "👍🏽") == "👍🏽")
        #expect(SingleEmojiMessagePresentation.emoji(in: "1️⃣") == "1️⃣")
        #expect(SingleEmojiMessagePresentation.emoji(in: "🇮🇹") == "🇮🇹")
        #expect(SingleEmojiMessagePresentation.fontSize >= 56)
    }

    @Test func stickerPresentationRejectsTextAndMultipleEmoji() {
        #expect(SingleEmojiMessagePresentation.emoji(in: "") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "A") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "1") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "©") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "😀😀") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "😀 hello") == nil)
        #expect(SingleEmojiMessagePresentation.emoji(in: "\u{FE0F}") == nil)
    }

    @Test func singleResolvableCustomEmojiStandsAloneAtStickerSize() throws {
        let marmot = try #require(CustomEmojiShortcode("marmot"))
        let wave = try #require(CustomEmojiShortcode("wave"))
        let resolvable: Set = [marmot, wave]
        #expect(SingleCustomEmojiMessagePresentation.shortcode(in: ":marmot:", resolvable: resolvable) == marmot)
        #expect(SingleCustomEmojiMessagePresentation.shortcode(in: "  :wave:\n", resolvable: resolvable) == wave)
        #expect(SingleCustomEmojiMessagePresentation.shortcode(in: "😀", resolvable: resolvable) == nil)
        #expect(SingleCustomEmojiMessagePresentation.side > SingleEmojiMessagePresentation.fontSize)
    }

    @Test func customEmojiWithTextOrUnresolvedStaysInBubble() throws {
        let marmot = try #require(CustomEmojiShortcode("marmot"))
        let present = SingleCustomEmojiMessagePresentation.self
        #expect(present.shortcode(in: ":marmot:", resolvable: []) == nil)
        #expect(present.shortcode(in: ":party:", resolvable: [marmot]) == nil)
        #expect(present.shortcode(in: ":marmot: hi", resolvable: [marmot]) == nil)
        #expect(present.shortcode(in: ":marmot::marmot:", resolvable: [marmot]) == nil)
        #expect(present.shortcode(in: ":marmot: :marmot:", resolvable: [marmot]) == nil)
        #expect(present.shortcode(in: "marmot", resolvable: [marmot]) == nil)
    }

    @Test func disappearingMessageIndicatorRequiresFiniteActiveExpiry() {
        #expect(MessageExpirationPresentation.showsIndicator(
            retentionSeconds: 300,
            expiresAt: 1_700_000_300
        ))
        #expect(!MessageExpirationPresentation.showsIndicator(
            retentionSeconds: nil,
            expiresAt: 1_700_000_300
        ))
        #expect(!MessageExpirationPresentation.showsIndicator(
            retentionSeconds: 0,
            expiresAt: nil
        ))
        #expect(!MessageExpirationPresentation.showsIndicator(
            retentionSeconds: 300,
            expiresAt: nil
        ))
        #expect(MessageExpirationPresentation.systemImage == "timer")
    }

    @Test func expirationDetailUsesRelativeTimeForTheNextDayThenAnExactDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nearDate = now.addingTimeInterval(5 * 60)
        let boundaryDate = now.addingTimeInterval(MessageExpirationPresentation.relativeTimeHorizon)
        let farDate = now.addingTimeInterval(MessageExpirationPresentation.relativeTimeHorizon + 1)

        #expect(MessageExpirationPresentation.detail(expiresAt: nil, now: now) == nil)
        #expect(MessageExpirationPresentation.detail(
            expiresAt: UInt64(now.timeIntervalSince1970),
            now: now
        ) == .expired)
        #expect(MessageExpirationPresentation.detail(
            expiresAt: UInt64(nearDate.timeIntervalSince1970),
            now: now
        ) == .relative(nearDate))
        #expect(MessageExpirationPresentation.detail(
            expiresAt: UInt64(boundaryDate.timeIntervalSince1970),
            now: now
        ) == .relative(boundaryDate))
        #expect(MessageExpirationPresentation.detail(
            expiresAt: UInt64(farDate.timeIntervalSince1970),
            now: now
        ) == .absolute(farDate))
    }

    @Test func multiMessageSelectionUsesSharedForwardLimitAndStrictDeleteCapability() {
        #expect(MessageSelectionPolicy.canForward(selectedCount: 1, anyForwardable: true))
        #expect(MessageSelectionPolicy.canForward(selectedCount: 30, anyForwardable: true))
        #expect(!MessageSelectionPolicy.canForward(selectedCount: 31, anyForwardable: true))
        #expect(!MessageSelectionPolicy.canForward(selectedCount: 2, anyForwardable: false))
        #expect(!MessageSelectionPolicy.canForward(selectedCount: 0, anyForwardable: true))
        #expect(MessageSelectionPolicy.canDelete(selectedCount: 2, allDeletable: true))
        #expect(!MessageSelectionPolicy.canDelete(selectedCount: 2, allDeletable: false))
    }

    @Test func messageActionPanelHeightTracksOnlyVisibleRows() {
        let compactCount = MessageActionsPresentation.actionCount(
            canRetry: false,
            canInteract: false,
            canForward: false,
            canEdit: false,
            canViewEditHistory: false,
            canDelete: false
        )
        let expandedCount = MessageActionsPresentation.actionCount(
            canRetry: true,
            canInteract: true,
            canForward: true,
            canEdit: true,
            canViewEditHistory: true,
            canDelete: true
        )

        #expect(compactCount == 3)
        #expect(expandedCount == 9)
    }

    @Test func reactionSurfaceCanBeWiderThanTheActionPanelWithoutLeavingScreenMargins() {
        let sixReactionsAndMore = MessageActionsPresentation.reactionWidth(
            itemCount: 7,
            maximumWidth: 358
        )
        let selectedReactionPlusMore = MessageActionsPresentation.reactionWidth(
            itemCount: 8,
            maximumWidth: 358
        )

        #expect(sixReactionsAndMore == 320)
        #expect(sixReactionsAndMore > MessageActionsPresentation.menuWidth)
        #expect(selectedReactionPlusMore == 358)
    }

    @Test func messageSendActionsStayOfferedOnlyThroughAReconnectThatCouldSendBefore() {
        func offers(
            canSendNow: Bool = false,
            isSubscribed: Bool = false,
            hasLiveEpoch: Bool = false,
            isLocallyReset: Bool = false,
            isInactive: Bool = false,
            lastLiveCanSend: Bool? = true
        ) -> Bool {
            MessageActionsReconnect.offersSendActions(
                canSendNow: canSendNow,
                isSubscribed: isSubscribed,
                hasLiveEpoch: hasLiveEpoch,
                isLocallyReset: isLocallyReset,
                isInactive: isInactive,
                lastLiveCanSend: lastLiveCanSend
            )
        }

        #expect(offers(canSendNow: true, isSubscribed: true, hasLiveEpoch: true))
        #expect(offers(canSendNow: true, lastLiveCanSend: nil))

        // Reconnecting: unsubscribed, or subscribed with only cached rows so far.
        #expect(offers(isSubscribed: false, hasLiveEpoch: false))
        #expect(offers(isSubscribed: false, hasLiveEpoch: true))
        #expect(offers(isSubscribed: true, hasLiveEpoch: false))
        #expect(!offers(isSubscribed: true, hasLiveEpoch: true))

        for isSubscribed in [false, true] {
            #expect(!offers(isSubscribed: isSubscribed, isLocallyReset: true))
            #expect(!offers(isSubscribed: isSubscribed, isInactive: true))
            #expect(!offers(isSubscribed: isSubscribed, lastLiveCanSend: false))
            #expect(!offers(isSubscribed: isSubscribed, lastLiveCanSend: nil))
        }
    }

    /// A nil `epoch` is a cached window, delivered before send capability is resolved.
    private func sendWindow(sequence: UInt64, epoch: UInt64?, canSend: Bool) -> ConversationWindowSnapshotFfi {
        var snapshot = conversationWindowSnapshot()
        snapshot.revision.sequence = sequence
        snapshot.header.epoch = epoch
        snapshot.header.capabilities.canSend = canSend
        return snapshot
    }

    @Test func conversationKeepsSendActionsThroughACachedWindowAfterUnlock() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let model = ConversationViewModel(appState: appState, group: group(name: "Group"))

        model.installConversationWindow(sendWindow(sequence: 1, epoch: 1, canSend: true))
        model.installConversationWindow(sendWindow(sequence: 2, epoch: nil, canSend: false))

        #expect(model.inactiveGroupMessage == nil)
        #expect(!model.canSendMessages)
        #expect(model.offersSendActions)
    }

    @Test func conversationDropsSendActionsOnceALiveWindowForbidsSending() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-ref"
        let model = ConversationViewModel(appState: appState, group: group(name: "Group"))

        model.installConversationWindow(sendWindow(sequence: 1, epoch: 1, canSend: true))
        model.installConversationWindow(sendWindow(sequence: 2, epoch: 2, canSend: false))
        #expect(!model.offersSendActions)

        model.installConversationWindow(sendWindow(sequence: 3, epoch: nil, canSend: false))
        #expect(model.inactiveGroupMessage == nil)
        #expect(!model.offersSendActions)
    }

    @Test func blockStaysOfferedWhileTheBlockListLoadsWithoutAPendingChange() {
        func offers(canMutate: Bool, isLoaded: Bool, hasPendingChange: Bool) -> Bool {
            MessageActionsReconnect.offersBlock(
                canMutate: canMutate,
                isLoaded: isLoaded,
                hasPendingChange: hasPendingChange
            )
        }

        #expect(offers(canMutate: true, isLoaded: true, hasPendingChange: false))
        #expect(offers(canMutate: false, isLoaded: false, hasPendingChange: false))
        #expect(!offers(canMutate: false, isLoaded: false, hasPendingChange: true))
        #expect(!offers(canMutate: false, isLoaded: true, hasPendingChange: false))
        #expect(!offers(canMutate: false, isLoaded: true, hasPendingChange: true))
    }

    private typealias ActionQueue = PendingMessageActionQueue<String>

    private func pendingAction(
        _ payload: String,
        kind: ActionQueue.Kind = .react(emoji: "👍", adds: true),
        message: String = "message-1",
        account: String? = "account-1",
        deadline: Date = Date(timeIntervalSince1970: 1_000)
    ) -> ActionQueue.Entry {
        ActionQueue.Entry(
            kind: kind,
            messageIdHex: message,
            accountRef: account,
            deadline: deadline,
            payload: payload
        )
    }

    @Test func pendingMessageActionsKeepDistinctActionsInTapOrder() {
        var queue = ActionQueue()
        queue.enqueue(pendingAction("first"))
        queue.enqueue(pendingAction("other message", message: "message-2"))
        queue.enqueue(pendingAction("other emoji", kind: .react(emoji: "🔥", adds: true)))
        queue.enqueue(pendingAction("block", kind: .block))

        let taken = queue.takeReady(activeAccountRef: "account-1") { _ in true }

        #expect(taken.map(\.payload) == ["first", "other message", "other emoji", "block"])
        #expect(queue.entries.isEmpty)
    }

    @Test func pendingMessageActionRepeatReactionReplacesTheEarlierTap() {
        var queue = ActionQueue()
        queue.enqueue(pendingAction("earlier"))
        queue.enqueue(pendingAction("later"))

        #expect(queue.entries.map(\.payload) == ["later"])
    }

    @Test func pendingMessageActionOppositeTapOnTheSameReactionReplacesTheEarlierIntent() {
        var queue = ActionQueue()
        queue.enqueue(pendingAction("add", kind: .react(emoji: "👍", adds: true)))
        queue.enqueue(pendingAction("remove", kind: .react(emoji: "👍", adds: false)))

        #expect(queue.entries.map(\.payload) == ["remove"])
    }

    @Test func pendingMessageActionsKeepOnlyTheLatestBlock() {
        var queue = ActionQueue()
        queue.enqueue(pendingAction("first block", kind: .block))
        queue.enqueue(pendingAction("reaction"))
        queue.enqueue(pendingAction("second block", kind: .block, message: "message-2"))

        let taken = queue.takeReady(activeAccountRef: "account-1") { _ in true }

        #expect(taken.map(\.payload).sorted() == ["reaction", "second block"])
    }

    @Test func pendingMessageActionsRunOnlyReadyKindsAndKeepTheRest() {
        var queue = ActionQueue()
        queue.enqueue(pendingAction("reaction 1"))
        queue.enqueue(pendingAction("block", kind: .block))
        queue.enqueue(pendingAction("reaction 2", message: "message-2"))

        let reactions = queue.takeReady(activeAccountRef: "account-1") { $0 != .block }
        #expect(reactions.map(\.payload) == ["reaction 1", "reaction 2"])
        #expect(queue.entries.map(\.payload) == ["block"])

        let blocks = queue.takeReady(activeAccountRef: "account-1") { _ in true }
        #expect(blocks.map(\.payload) == ["block"])
        #expect(queue.entries.isEmpty)
    }

    @Test func pendingMessageActionsFromAnotherOrNoAccountAreDropped() {
        for isReady in [true, false] {
            var queue = ActionQueue()
            queue.enqueue(pendingAction("other account", message: "message-1", account: "account-2"))
            queue.enqueue(pendingAction("no account", message: "message-2", account: nil))
            queue.enqueue(pendingAction("mine", message: "message-3"))

            let taken = queue.takeReady(activeAccountRef: "account-1") { _ in isReady }

            #expect(taken.map(\.payload) == (isReady ? ["mine"] : []))
            #expect(queue.entries.map(\.payload) == (isReady ? [] : ["mine"]))
        }

        var signedOut = ActionQueue()
        signedOut.enqueue(pendingAction("no account", account: nil))
        #expect(signedOut.takeReady(activeAccountRef: nil) { _ in true }.isEmpty)
        #expect(signedOut.entries.isEmpty)
    }

    @Test func pendingMessageActionsExpireAtTheirOwnDeadline() {
        let tappedAt = Date(timeIntervalSince1970: 1_000)
        var queue = ActionQueue()
        #expect(queue.nextDeadline == nil)
        queue.enqueue(pendingAction("later", message: "message-1", deadline: tappedAt.addingTimeInterval(20)))
        queue.enqueue(pendingAction(
            "timed out",
            message: "message-2",
            deadline: tappedAt.addingTimeInterval(ActionQueue.timeout)
        ))
        #expect(queue.nextDeadline == tappedAt.addingTimeInterval(ActionQueue.timeout))

        #expect(queue.expire(now: tappedAt.addingTimeInterval(ActionQueue.timeout - 0.5)).isEmpty)
        #expect(queue.expire(now: tappedAt.addingTimeInterval(ActionQueue.timeout)).map(\.payload) == ["timed out"])
        #expect(queue.entries.map(\.payload) == ["later"])
        #expect(queue.nextDeadline == tappedAt.addingTimeInterval(20))

        #expect(queue.expire(now: tappedAt.addingTimeInterval(21)).map(\.payload) == ["later"])
        #expect(queue.nextDeadline == nil)
    }

    @Test func pendingReactionRunsOnlyWhileItWouldStillChangeSomething() {
        #expect(PendingReactionIntent.isStillNeeded(adds: true, currentlyMine: false))
        #expect(PendingReactionIntent.isStillNeeded(adds: false, currentlyMine: true))
        #expect(!PendingReactionIntent.isStillNeeded(adds: true, currentlyMine: true))
        #expect(!PendingReactionIntent.isStillNeeded(adds: false, currentlyMine: false))
    }

    @Test func conversationDateHeadersCategorizeTodayYesterdayAndOlderDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_721_174_400)
        let today = UInt64(now.timeIntervalSince1970)
        let yesterday = UInt64(calendar.date(byAdding: .day, value: -1, to: now)!.timeIntervalSince1970)
        let older = UInt64(calendar.date(byAdding: .day, value: -4, to: now)!.timeIntervalSince1970)

        #expect(ConversationDateHeader.label(timestamp: today, now: now, calendar: calendar) == "Today")
        #expect(ConversationDateHeader.label(timestamp: UInt64(now.timeIntervalSince1970 + 86_400), now: now, calendar: calendar) == "Today")
        #expect(ConversationDateHeader.label(timestamp: yesterday, now: now, calendar: calendar) == "Yesterday")
        #expect(ConversationDateHeader.label(timestamp: older, now: now, calendar: calendar) != "Today")
        #expect(ConversationDateHeader.label(timestamp: older, now: now, calendar: calendar) != "Yesterday")
    }

    @Test func dateHeaderSwitchesFromWeekdayToYearAtSixCalendarMonths() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let locale = Locale(identifier: "en_US")
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 18)))
        func label(_ day: Int, hour: Int = 21) throws -> String {
            let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 5, day: day, hour: hour)))
            return ConversationDateHeader.label(timestamp: UInt64(date.timeIntervalSince1970), now: now,
                                                calendar: calendar, locale: locale)
        }
        #expect(try label(17, hour: 18).contains("2026"))
        #expect(try !label(17).contains("2026"))
        let recent = try label(18)
        #expect(recent.contains("Mon") && !recent.contains("2026"))
    }

    @Test func composerShowsExpandedEditorForLongOrMultilineDrafts() {
        #expect(!ComposerExpandedEditorPresentation.shouldShowExpandButton(for: "Short"))
        #expect(!ComposerExpandedEditorPresentation.shouldShowExpandButton(for: ""))
        #expect(ComposerExpandedEditorPresentation.shouldShowExpandButton(for: "Short\n"))
        #expect(ComposerExpandedEditorPresentation.shouldShowExpandButton(for: "\n"))
        #expect(ComposerExpandedEditorPresentation.shouldShowExpandButton(for: "Short\r\nsecond line"))
        #expect(ComposerExpandedEditorPresentation.shouldShowExpandButton(
            for: String(repeating: "a", count: ComposerExpandedEditorPresentation.minimumExpandCharacterCount)
        ))
        #expect(ComposerExpandedEditorPresentation.shouldShowExpandButton(for: "one\ntwo\nthree\nfour"))
        #expect(!ComposerExpandedEditorPresentation.shouldShowExpandButton(
            for: "one\ntwo\nthree\nfour",
            isDictating: true
        ))
    }

    @Test func cappedComposerTextInputEnablesInternalScrollingForLongDrafts() {
        let textView = ImagePasteTextView(
            frame: CGRect(x: 0, y: 0, width: 240, height: 112)
        )
        textView.font = .systemFont(ofSize: 18)
        textView.textContainerInset = UIEdgeInsets(top: 9, left: 0, bottom: 9, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.isScrollEnabled = false

        textView.text = "Short"
        let shortHeight = textView.updateScrollability(
            maximumHeight: 112,
            fittingWidth: textView.bounds.width,
            revealSelection: false
        )
        #expect(shortHeight < 112)
        #expect(!textView.isScrollEnabled)

        textView.text = (1 ... 8).map { "Line \($0)" }.joined(separator: "\n")
        let longHeight = textView.updateScrollability(
            maximumHeight: 112,
            fittingWidth: textView.bounds.width,
            revealSelection: true
        )
        #expect(longHeight > 112)
        #expect(textView.isScrollEnabled)

        let repeatedLongHeight = textView.updateScrollability(
            maximumHeight: 112,
            fittingWidth: textView.bounds.width,
            revealSelection: false
        )
        #expect(repeatedLongHeight > 112)
        #expect(textView.isScrollEnabled)

        textView.text = "Short again"
        _ = textView.updateScrollability(
            maximumHeight: 112,
            fittingWidth: textView.bounds.width,
            revealSelection: false
        )
        #expect(!textView.isScrollEnabled)
    }

    @Test func sharedLocationUsesCanonicalGoogleMapsURLCoordinates() {
        #expect(
            SharedLocationText.value(latitude: 9.0765, longitude: 7.3986)
                == "https://www.google.com/maps/search/?api=1&query=9.076500%2C7.398600"
        )
    }

    @Test func sharedLocationRecognizesGoogleAndLegacyAppleMapURLs() throws {
        let google = try #require(SharedLocationText.location(
            from: "https://www.google.com/maps/search/?api=1&query=9.076500%2C7.398600"
        ))
        #expect(google.latitude == 9.0765)
        #expect(google.longitude == 7.3986)
        #expect(google.url.host == "www.google.com")

        let apple = try #require(SharedLocationText.location(
            from: "https://maps.apple.com/?ll=-33.856800,151.215300"
        ))
        #expect(apple.latitude == -33.8568)
        #expect(apple.longitude == 151.2153)
        #expect(apple.url.host == "maps.apple.com")
    }

    @Test func sharedLocationRejectsNonCanonicalOrInvalidMapURLs() {
        let invalidValues = [
            "Meet here: https://www.google.com/maps/search/?api=1&query=9.0%2C7.0",
            "https://www.google.com.evil.example/maps/search/?api=1&query=9.0%2C7.0",
            "https://www.google.com/maps/search/?query=9.0%2C7.0",
            "https://www.google.com/maps/search/?api=1&query=91.0%2C7.0",
            "https://www.google.com/maps/search/?api=1&query=9.0%2C7.0&query",
            "https://maps.apple.com/?ll=9.0,181.0",
            "https://maps.apple.com/place?ll=9.0,7.0",
        ]

        for value in invalidValues {
            #expect(SharedLocationText.location(from: value) == nil)
        }
    }
}
