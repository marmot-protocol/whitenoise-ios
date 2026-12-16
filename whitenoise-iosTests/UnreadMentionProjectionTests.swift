import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct UnreadMentionProjectionTests {
    private static let meHex = String(repeating: "aa", count: 32)
    private static let otherHex = String(repeating: "bb", count: 32)
    private static let thirdHex = String(repeating: "cc", count: 32)

    private static func npub(for hex: String) throws -> String {
        try #require(NostrProfileReference.npub(fromAccountIdHex: hex))
    }

    private static func orderKey(epoch: UInt64 = 1, timelineAt: UInt64, id: String) -> TimelineHistoryOrderKey {
        TimelineHistoryOrderKey(
            sourceMessageIdHex: id,
            sourceEpoch: epoch,
            kind: MessageSemantics.kindChat,
            timelineAt: timelineAt,
            messageIdHex: id
        )
    }

    private static func candidate(
        id: String,
        epoch: UInt64 = 1,
        timelineAt: UInt64,
        isFromMe: Bool = false,
        isDeleted: Bool = false,
        isReadableMessage: Bool = true,
        mentionedAccountIds: Set<String> = []
    ) -> UnreadMentionProjection.Candidate {
        UnreadMentionProjection.Candidate(
            messageIdHex: id,
            isFromMe: isFromMe,
            isDeleted: isDeleted,
            isReadableMessage: isReadableMessage,
            mentionedAccountIds: mentionedAccountIds,
            orderKey: orderKey(epoch: epoch, timelineAt: timelineAt, id: id)
        )
    }

    private static func boundary(
        watermark candidate: UnreadMentionProjection.Candidate? = nil,
        unplaced: ConversationReadMarker.UnplacedSavedMarker? = nil
    ) -> ConversationReadMarker.ReadBoundary {
        ConversationReadMarker.ReadBoundary(
            highestReadWatermark: candidate.flatMap { c in
                c.orderKey.map { ConversationReadMarker.Watermark(messageIdHex: c.messageIdHex, orderKey: $0) }
            },
            unplacedSavedMarker: unplaced
        )
    }

    @Test func extractsProfileMentionsFromMarkdownBlocksAndIgnoresNonProfileEntities() throws {
        let meNpub = try Self.npub(for: Self.meHex)
        let otherNpub = try Self.npub(for: Self.otherHex)
        let thirdNpub = try Self.npub(for: Self.thirdHex)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .text(content: "Hey "),
                    .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: meNpub)),
                ]),
                .blockQuote(
                    blocks: [
                        .paragraph(inlines: [
                            .strong(children: [
                                .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: otherNpub)),
                            ]),
                            .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .note, bech32: "note1invalid")),
                        ]),
                    ],
                    blankLinesBefore: Data([0])
                ),
                .details(
                    summary: [.text(content: "Details")],
                    open: false,
                    body: [
                        .paragraph(inlines: [
                            .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: thirdNpub)),
                        ]),
                    ],
                    blankLinesBefore: Data([0])
                ),
                .codeBlock(kind: .fenced, info: "swift", content: meNpub),
            ],
            truncated: false
        )

        let ids = UnreadMentionProjection.mentionedAccountIds(in: doc)
        #expect(ids == Set([Self.meHex, Self.otherHex, Self.thirdHex]))
    }

    @Test func filtersPastReadAnchorAndOrdersOldestFirst() {
        let m1 = Self.candidate(id: "m1", timelineAt: 100, mentionedAccountIds: [Self.meHex])
        let m2 = Self.candidate(id: "m2", timelineAt: 200, mentionedAccountIds: [Self.meHex])
        let m3 = Self.candidate(id: "m3", timelineAt: 300, mentionedAccountIds: [Self.otherHex])
        let m4 = Self.candidate(id: "m4", timelineAt: 400, mentionedAccountIds: [Self.meHex.uppercased()])
        let m5 = Self.candidate(id: "m5", timelineAt: 500, mentionedAccountIds: [Self.meHex])

        let result = UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2, m3, m4, m5],
            myAccountIdHex: Self.meHex,
            readBoundary: Self.boundary(watermark: m2),
            readAnchorMessageIdHex: "m2",
            firstUnreadMessageIdHex: "m3",
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )

        #expect(result == ["m4", "m5"])
    }

    @Test func excludesOwnMessagesDeletedRowsAndNonReadableMessages() {
        let anchor = Self.candidate(id: "anchor", timelineAt: 100)
        let ownMention = Self.candidate(id: "own", timelineAt: 200, isFromMe: true, mentionedAccountIds: [Self.meHex])
        let deletedMention = Self.candidate(id: "del", timelineAt: 300, isDeleted: true, mentionedAccountIds: [Self.meHex])
        let systemMention = Self.candidate(id: "sys", timelineAt: 400, isReadableMessage: false, mentionedAccountIds: [Self.meHex])
        let otherMention = Self.candidate(id: "other", timelineAt: 500, mentionedAccountIds: [Self.otherHex, Self.thirdHex])
        let validMention = Self.candidate(id: "valid", timelineAt: 600, mentionedAccountIds: [Self.meHex])

        let result = UnreadMentionProjection.unreadMentionMessageIDs(
            in: [anchor, ownMention, deletedMention, systemMention, otherMention, validMention],
            myAccountIdHex: Self.meHex,
            readBoundary: Self.boundary(watermark: anchor),
            readAnchorMessageIdHex: "anchor",
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )

        #expect(result == ["valid"])
    }

    @Test func visitedMentionsDropOutImmediatelyAsCountStepsDown() {
        let anchor = Self.candidate(id: "anchor", timelineAt: 100)
        let first = Self.candidate(id: "first", timelineAt: 200, mentionedAccountIds: [Self.meHex])
        let second = Self.candidate(id: "second", timelineAt: 300, mentionedAccountIds: [Self.meHex])
        let candidates = [anchor, first, second]

        let initial = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readBoundary: Self.boundary(watermark: anchor),
            readAnchorMessageIdHex: "anchor",
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )
        #expect(initial == ["first", "second"])

        let afterFirst = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readBoundary: Self.boundary(watermark: anchor),
            readAnchorMessageIdHex: "anchor",
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: ["first"]
        )
        #expect(afterFirst == ["second"])

        let afterAll = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readBoundary: Self.boundary(watermark: anchor),
            readAnchorMessageIdHex: "anchor",
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: ["first", "second"]
        )
        #expect(afterAll.isEmpty)
    }

    @Test func fallsBackToFirstUnreadOrNeverReadUnreadFlagWhenNoSavedReadAnchorExists() {
        let m1 = Self.candidate(id: "m1", timelineAt: 100, mentionedAccountIds: [Self.meHex])
        let m2 = Self.candidate(id: "m2", timelineAt: 200, mentionedAccountIds: [Self.meHex])

        // When no anchor exists and conversation has no unread messages, return empty.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: nil,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: false,
            visitedMessageIDs: []
        ).isEmpty)

        // When firstUnreadMessageIdHex points to m2, only m2 (inclusive) qualifies.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: nil,
            firstUnreadMessageIdHex: "m2",
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["m2"])

        // Never-read conversation with known unreads includes all loaded mentions oldest-first.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: nil,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["m1", "m2"])
    }

    @Test func honorsNewerOffWindowSavedReadMarkerOverOlderResolvedWatermark() throws {
        let m1 = Self.candidate(id: "m1", timelineAt: 100)
        let m2 = Self.candidate(id: "m2", timelineAt: 200, mentionedAccountIds: [Self.meHex])
        let m3 = Self.candidate(id: "m3", timelineAt: 300, mentionedAccountIds: [Self.meHex])
        let m4 = Self.candidate(id: "m4", timelineAt: 400, mentionedAccountIds: [Self.meHex])
        let keysByID: [String: TimelineHistoryOrderKey] = [
            "m1": try #require(m1.orderKey),
            "m2": try #require(m2.orderKey),
            "m3": try #require(m3.orderKey),
            "m4": try #require(m4.orderKey),
        ]

        // Seed an in-window watermark at m1, then advance via another linked device
        // to an off-window marker m50 with zero unread messages.
        let readMarker = ConversationReadMarker(
            groupIdHex: Self.thirdHex,
            appState: nil,
            orderKey: { keysByID[$0] },
            onChatListRowUpdated: nil
        )
        readMarker.seedFlushedWatermark(messageIdHex: "m1", unreadCount: 3, firstUnreadMessageIdHex: "m2", hasMoreAfter: true)
        #expect(readMarker.readBoundary.highestReadWatermark?.messageIdHex == "m1")
        #expect(readMarker.readBoundary.unplacedSavedMarker == nil)

        readMarker.seedFlushedWatermark(messageIdHex: "m50", unreadCount: 0, firstUnreadMessageIdHex: nil, hasMoreAfter: true)
        #expect(readMarker.readBoundary.highestReadWatermark?.messageIdHex == "m1")
        #expect(readMarker.readBoundary.unplacedSavedMarker?.messageIdHex == "m50")

        // Already-read mentions m2..m4 must not remain in the chip despite m1 being earlier.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2, m3, m4],
            myAccountIdHex: Self.meHex,
            readBoundary: readMarker.readBoundary,
            readAnchorMessageIdHex: "m50",
            firstUnreadMessageIdHex: nil,
            hasMoreAfter: true,
            hasKnownUnreadMessages: false,
            visitedMessageIDs: []
        ).isEmpty)

        // When the off-window marker still has an in-window firstUnread at m3,
        // m2 (already read by the linked device) stays excluded while m3 and m4 appear.
        readMarker.seedFlushedWatermark(messageIdHex: "m2_5", unreadCount: 2, firstUnreadMessageIdHex: "m3", hasMoreAfter: false)
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2, m3, m4],
            myAccountIdHex: Self.meHex,
            readBoundary: readMarker.readBoundary,
            readAnchorMessageIdHex: "m2_5",
            firstUnreadMessageIdHex: "m3",
            hasMoreAfter: false,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["m3", "m4"])
    }

    @Test func offWindowReadAnchorUsesCanonicalBoundariesInsteadOfCrossEpochTimestamps() {
        // Epoch-1 mention has a LATER wall-clock timestamp (300) than an off-window
        // epoch-2 read marker (e.g. time 200), yet epoch 1 precedes epoch 2 canonically.
        let epoch1Mention = Self.candidate(id: "e1", epoch: 1, timelineAt: 300, mentionedAccountIds: [Self.meHex])
        // Epoch-2 unread mention has an EARLIER wall-clock timestamp (150), yet epoch 2
        // follows epoch 1 canonically.
        let epoch2Mention = Self.candidate(id: "e2", epoch: 2, timelineAt: 150, mentionedAccountIds: [Self.meHex])

        // Off-window read anchor with zero unread messages must fail closed and never
        // surface epoch1Mention based on timestamp comparison.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [epoch1Mention],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: "off-window-epoch2-read",
            firstUnreadMessageIdHex: nil,
            hasMoreAfter: true,
            hasKnownUnreadMessages: false,
            visitedMessageIDs: []
        ).isEmpty)

        // Off-window read anchor on a historical page (hasMoreAfter = true) without
        // firstUnread in the loaded window fails closed conservatively.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [epoch1Mention],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: "off-window-epoch2-read",
            firstUnreadMessageIdHex: "off-window-first-unread",
            hasMoreAfter: true,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ).isEmpty)

        // When firstUnreadMessageIdHex is in-window at epoch2Mention, canonical orderKey
        // includes epoch2Mention and excludes epoch1Mention even though 150 < 300.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [epoch1Mention, epoch2Mention],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: "off-window-anchor",
            firstUnreadMessageIdHex: "e2",
            hasMoreAfter: false,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["e2"])

        // At the live tail (!hasMoreAfter) with positive unread count and an earlier
        // off-window firstUnread, epoch2Mention is included regardless of wall-clock skew.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [epoch2Mention],
            myAccountIdHex: Self.meHex,
            readBoundary: .none,
            readAnchorMessageIdHex: "off-window-epoch1-read",
            firstUnreadMessageIdHex: "off-window-epoch1-first-unread",
            hasMoreAfter: false,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["e2"])
    }

    @Test func markdownProjectionCacheReusesMentionedAccountIdsPerMessage() throws {
        let meNpub = try Self.npub(for: Self.meHex)
        let record = AppMessageRecordFfi(
            messageIdHex: "cached-mention",
            direction: "received",
            groupIdHex: Self.thirdHex,
            sender: Self.otherHex,
            plaintext: "Hello nostr:\(meNpub)",
            contentTokens: MarkdownDocumentFfi(
                blocks: [
                    .paragraph(inlines: [
                        .text(content: "Hello "),
                        .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: meNpub)),
                    ]),
                ],
                truncated: false
            ),
            kind: MessageSemantics.kindChat,
            tags: [],
            sticker: nil,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: 200,
            receivedAt: 200,
            invalidated: false
        )
        let item = TimelineItem(
            id: "msg:cached-mention",
            kind: .message(record: record, status: .received),
            timestamp: 200
        )
        let cache = ConversationMarkdownProjectionCache()
        _ = cache.update(for: item, resolver: { _ in "Me" })
        #expect(cache.mentionedAccountIds(for: item) == [Self.meHex])
    }

    @Test func resolvesFirstUnreadOrderKeyEvenWhenFirstUnreadRowIsHiddenFromVisibleCandidates() throws {
        let m1 = Self.candidate(id: "m1", timelineAt: 100, mentionedAccountIds: [Self.meHex])
        let hiddenFirstUnreadKey = Self.orderKey(timelineAt: 200, id: "hidden-first-unread")
        let m3 = Self.candidate(id: "m3", timelineAt: 300, mentionedAccountIds: [Self.meHex])
        let unplaced = ConversationReadMarker.UnplacedSavedMarker(
            messageIdHex: "off-window-read",
            unreadCount: 2,
            firstUnreadMessageIdHex: "hidden-first-unread",
            hasMoreAfter: true
        )

        // Even though "hidden-first-unread" is excluded from visible candidates
        // (e.g. blocked author or hidden subagent reply) and hasMoreAfter is true,
        // its canonical order key still separates read m1 from unread m3.
        let result = UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m3],
            myAccountIdHex: Self.meHex,
            readBoundary: ConversationReadMarker.ReadBoundary(
                highestReadWatermark: nil,
                unplacedSavedMarker: unplaced
            ),
            readAnchorMessageIdHex: "off-window-read",
            firstUnreadMessageIdHex: "hidden-first-unread",
            unplacedFirstUnreadOrderKey: hiddenFirstUnreadKey,
            firstUnreadOrderKey: hiddenFirstUnreadKey,
            hasMoreAfter: true,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )
        #expect(result == ["m3"])
    }

    @Test func readMarkerNotifiesOnBoundaryTransitionsIncludingOffWindowSeed() throws {
        let m1 = Self.candidate(id: "m1", timelineAt: 100)
        let keysByID: [String: TimelineHistoryOrderKey] = ["m1": try #require(m1.orderKey)]
        var notifications = 0
        let readMarker = ConversationReadMarker(
            groupIdHex: Self.thirdHex,
            appState: nil,
            orderKey: { keysByID[$0] },
            onChatListRowUpdated: nil,
            onReadBoundaryChanged: { notifications += 1 }
        )

        readMarker.seedFlushedWatermark(messageIdHex: "m1", unreadCount: 1, firstUnreadMessageIdHex: "m2", hasMoreAfter: false)
        #expect(notifications == 1)

        // Identical boundary does not spam notifications.
        readMarker.seedFlushedWatermark(messageIdHex: "m1", unreadCount: 1, firstUnreadMessageIdHex: "m2", hasMoreAfter: false)
        #expect(notifications == 1)

        // Off-window marker changes readBoundary even though highestReadWatermark stayed at m1.
        readMarker.seedFlushedWatermark(messageIdHex: "m50", unreadCount: 0, firstUnreadMessageIdHex: nil, hasMoreAfter: true)
        #expect(notifications == 2)
    }

    @Test func trailingMentionBeyondMarkdownRenderBudgetIsStillExtractedFromContentTokens() throws {
        let meNpub = try Self.npub(for: Self.meHex)
        var inlines: [MarkdownInlineFfi] = (0..<2_050).map { .text(content: "w\($0) ") }
        inlines.append(.nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: meNpub)))
        let doc = MarkdownDocumentFfi(blocks: [.paragraph(inlines: inlines)], truncated: false)
        let record = AppMessageRecordFfi(
            messageIdHex: "long-mention",
            direction: "received",
            groupIdHex: Self.thirdHex,
            sender: Self.otherHex,
            plaintext: "long",
            contentTokens: doc,
            kind: MessageSemantics.kindChat,
            tags: [],
            sticker: nil,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: 300,
            receivedAt: 300,
            invalidated: false
        )
        let item = TimelineItem(id: "msg:long-mention", kind: .message(record: record, status: .received), timestamp: 300)
        let cache = ConversationMarkdownProjectionCache()
        _ = cache.update(for: item, resolver: { _ in "Me" })
        #expect(cache.isTruncated(for: item))
        #expect(UnreadMentionProjection.mentionedAccountIds(in: doc) == [Self.meHex])
    }

    @Test func authoritativeMentionsViewerFlagSurfacesChipEvenWhenMentionListIsEmpty() {
        let candidates = [
            UnreadMentionProjection.Candidate(
                messageIdHex: "m1",
                isFromMe: false,
                isDeleted: false,
                isReadableMessage: true,
                mentionedAccountIds: [],
                mentionsViewer: true,
                orderKey: nil
            ),
        ]
        let result = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: nil,
            firstUnreadMessageIdHex: "m1",
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )
        #expect(result == ["m1"])
    }
}
