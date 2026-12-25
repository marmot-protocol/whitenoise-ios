import Testing
import Foundation
@testable import whitenoise_ios
@testable import MarmotKit

/// What a window or an un-react changes on the messages it names, and nothing else.
struct ReactionTargetTallyTests {
    private let me = String(repeating: "1", count: 64)
    private let other = String(repeating: "2", count: 64)
    private let target = String(repeating: "a", count: 64)
    private let otherTarget = String(repeating: "b", count: 64)
    private let groupId = String(repeating: "c", count: 64)

    @Test func unreactOptimisticallyRemovesEveryReactionOwnedByTheSender() {
        let removals = ConversationViewModel.reactionRemovalsForUnreact(
            target: target,
            tallies: [
                ConversationViewModel.ReactionTally(emoji: "👍", count: 2, mine: true),
                ConversationViewModel.ReactionTally(emoji: "🔥", count: 1, mine: true),
                ConversationViewModel.ReactionTally(emoji: "👀", count: 1, mine: false),
            ],
            sender: me
        )

        #expect(removals == [
            ReactionRemoval(targetMessageIdHex: target, emoji: "👍", sender: me),
            ReactionRemoval(targetMessageIdHex: target, emoji: "🔥", sender: me),
        ])
    }

    @MainActor
    @Test func aNewWindowChangesOnlyTheReactionsThatChanged() {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let none = TimelineReactionSummaryFfi(byEmoji: [], userReactions: [])
        func show(_ reactions: TimelineReactionSummaryFfi) {
            viewModel.show(TimelinePageFfi(
                messages: [
                    timelineRecord(messageIdHex: target, timelineAt: 1, reactions: reactions),
                    timelineRecord(messageIdHex: otherTarget, timelineAt: 2,
                                   reactions: reactionSummary(emoji: "👀", senders: [other])),
                ],
                hasMoreBefore: true, hasMoreAfter: false
            ))
        }
        let unrelated = [ConversationViewModel.ReactionTally(emoji: "👀", count: 1, mine: false)]
        for (reactions, expected) in [
            (none, []),
            (reactionSummary(emoji: "👍", senders: [other]),
             [ConversationViewModel.ReactionTally(emoji: "👍", count: 1, mine: false)]),
            (none, []),
        ] {
            show(reactions)
            #expect(viewModel.reactions(for: target) == expected)
            #expect(viewModel.reactions(for: otherTarget) == unrelated)
        }
    }

    @MainActor
    @Test func aWindowWithSeveralNewRowsRebuildsTheTimelineOnce() throws {
        let stages = TimelineStageRecorder()
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup(),
            timelineTimings: stages.timings
        )
        viewModel.show(TimelinePageFfi(
            messages: [timelineRecord(messageIdHex: target, timelineAt: 1)],
            hasMoreBefore: false,
            hasMoreAfter: false
        ))

        let rebuildsBefore = stages.count(.timelineRebuild)
        let idA = otherTarget
        let idB = String(repeating: "d", count: 64)
        let idC = String(repeating: "e", count: 64)
        viewModel.show(TimelinePageFfi(
            messages: [
                timelineRecord(messageIdHex: target, timelineAt: 1),
                timelineRecord(messageIdHex: idA, timelineAt: 2),
                timelineRecord(messageIdHex: idB, timelineAt: 3),
                timelineRecord(messageIdHex: idC, timelineAt: 4),
            ],
            hasMoreBefore: false, hasMoreAfter: false
        ))

        #expect(stages.count(.timelineRebuild) - rebuildsBefore == 1)
        let ids = viewModel.timeline.compactMap { item -> String? in
            if case .message(let record, _) = item.kind { return record.messageIdHex }
            return nil
        }
        #expect(ids.suffix(3) == [idA, idB, idC])
    }

    private func reactionSummary(emoji: String, senders: [String]) -> TimelineReactionSummaryFfi {
        TimelineReactionSummaryFfi(
            byEmoji: [TimelineReactionEmojiFfi(emoji: emoji, count: UInt32(senders.count), senders: senders)],
            userReactions: []
        )
    }

    private func timelineRecord(
        messageIdHex: String,
        timelineAt: UInt64,
        reactions: TimelineReactionSummaryFfi = TimelineReactionSummaryFfi(byEmoji: [], userReactions: [])
    ) -> TimelineMessageRecordFfi {
        TimelineMessageRecordFfi(
            messageIdHex: messageIdHex,
            sourceMessageIdHex: nil,
            direction: "received",
            groupIdHex: groupId,
            sender: other,
            plaintext: "message \(timelineAt)",
            contentTokens: MarkdownDocumentFfi.emptyDocument,
            kind: MessageSemantics.kindChat,
            tags: [],
            timelineAt: timelineAt,
            receivedAt: timelineAt,
            replyToMessageIdHex: nil,
            replyPreview: nil,
            mediaJson: nil,
            media: [],
            groupSystem: nil,
            reactions: reactions,
            edit: nil,
            deleted: false,
            deletedByMessageIdHex: nil,
            invalidationStatus: nil
        )
    }

    private func testGroup() -> AppGroupRecordFfi {
        AppGroupRecordFfi(
            groupIdHex: groupId,
            endpoint: "",
            name: "Test Group",
            description: "",
            admins: [],
            relays: [],
            nostrGroupIdHex: "",
            avatarUrl: nil,
            avatarDim: nil,
            avatarThumbhash: nil,
            encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                componentId: 0x8008,
                component: "marmot.group.encrypted-media.v1",
                required: true,
                mediaFormat: EncryptedMediaVersionFfi.v1.wireValue,
                allowedLocatorKinds: ["blossom-v1"],
                defaultBlobEndpoints: [
                    AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net")
                ]
            ),
            archived: false,
            pendingConfirmation: false,
            welcomerAccountIdHex: nil,
            viaWelcomeMessageIdHex: nil
        )
    }
}
