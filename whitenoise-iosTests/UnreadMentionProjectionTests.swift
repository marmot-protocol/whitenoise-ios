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
            orderKey: orderKey(timelineAt: timelineAt, id: id),
            timelineAt: timelineAt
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
            readAnchorMessageIdHex: "m2",
            readAnchorOrderKey: m2.orderKey,
            readAnchorTimelineAt: 200,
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
            readAnchorMessageIdHex: "anchor",
            readAnchorOrderKey: anchor.orderKey,
            readAnchorTimelineAt: 100,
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
            readAnchorMessageIdHex: "anchor",
            readAnchorOrderKey: anchor.orderKey,
            readAnchorTimelineAt: 100,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        )
        #expect(initial == ["first", "second"])

        let afterFirst = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: "anchor",
            readAnchorOrderKey: anchor.orderKey,
            readAnchorTimelineAt: 100,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: ["first"]
        )
        #expect(afterFirst == ["second"])

        let afterAll = UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: "anchor",
            readAnchorOrderKey: anchor.orderKey,
            readAnchorTimelineAt: 100,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: ["first", "second"]
        )
        #expect(afterAll.isEmpty)
    }

    @Test func fallsBackToFirstUnreadOrNeverReadUnreadFlagWhenReadAnchorEvicted() {
        let m1 = Self.candidate(id: "m1", timelineAt: 100, mentionedAccountIds: [Self.meHex])
        let m2 = Self.candidate(id: "m2", timelineAt: 200, mentionedAccountIds: [Self.meHex])

        // When no anchor exists and conversation has no unread messages, return empty.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: nil,
            readAnchorOrderKey: nil,
            readAnchorTimelineAt: nil,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: false,
            visitedMessageIDs: []
        ).isEmpty)

        // When firstUnreadMessageIdHex points to m2, only m2 (inclusive) qualifies.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: nil,
            readAnchorOrderKey: nil,
            readAnchorTimelineAt: nil,
            firstUnreadMessageIdHex: "m2",
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["m2"])

        // Never-read conversation with known unreads includes all loaded mentions oldest-first.
        #expect(UnreadMentionProjection.unreadMentionMessageIDs(
            in: [m1, m2],
            myAccountIdHex: Self.meHex,
            readAnchorMessageIdHex: nil,
            readAnchorOrderKey: nil,
            readAnchorTimelineAt: nil,
            firstUnreadMessageIdHex: nil,
            hasKnownUnreadMessages: true,
            visitedMessageIDs: []
        ) == ["m1", "m2"])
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
}
