import Testing
import Foundation
@testable import whitenoise_ios
@testable import MarmotKit

/// #380 — target-local reaction tally recomputation should only need the
/// changed target's summary plus optimistic edits that actually point at it.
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

    private func optimisticReaction(
        id: String,
        emoji: String,
        sender: String,
        target: String,
        recordedAt: UInt64 = 1
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: id,
            direction: "sent",
            groupIdHex: groupId,
            sender: sender,
            plaintext: emoji,
            kind: MessageSemantics.kindReaction,
            tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, target])],
            recordedAt: recordedAt,
            receivedAt: recordedAt
        )
    }

    @Test func computesTalliesForOneTargetFromMatchingOptimisticEditsOnly() {
        let matchingOptimistic = optimisticReaction(
            id: "matching",
            emoji: "🔥",
            sender: me,
            target: target
        )
        let unrelatedOptimistic = optimisticReaction(
            id: "unrelated",
            emoji: "👀",
            sender: me,
            target: otherTarget
        )
        let deletedOptimistic = optimisticReaction(
            id: "deleted",
            emoji: "👀",
            sender: other,
            target: target
        )
        let summary = TimelineReactionSummaryFfi(
            byEmoji: [
                TimelineReactionEmojiFfi(emoji: "👍", count: 2, senders: [me, other]),
                TimelineReactionEmojiFfi(emoji: "🔥", count: 1, senders: [other]),
            ],
            userReactions: []
        )

        let tallies = ConversationViewModel.reactionTallies(
            for: target,
            summary: summary,
            optimisticRemovals: [
                ReactionRemoval(targetMessageIdHex: target, emoji: "👍", sender: me),
                ReactionRemoval(targetMessageIdHex: otherTarget, emoji: "🔥", sender: other),
            ],
            optimisticRecords: [
                matchingOptimistic.messageIdHex: matchingOptimistic,
                unrelatedOptimistic.messageIdHex: unrelatedOptimistic,
                deletedOptimistic.messageIdHex: deletedOptimistic,
            ],
            deletedMessageIds: [deletedOptimistic.messageIdHex],
            me: me
        )

        #expect(tallies == [
            ConversationViewModel.ReactionTally(emoji: "🔥", count: 2, mine: true),
            ConversationViewModel.ReactionTally(emoji: "👍", count: 1, mine: false),
        ])
    }

    @Test func removingTheLastSenderReturnsNoTallies() {
        let summary = TimelineReactionSummaryFfi(
            byEmoji: [TimelineReactionEmojiFfi(emoji: "👍", count: 1, senders: [me])],
            userReactions: []
        )

        let tallies = ConversationViewModel.reactionTallies(
            for: target,
            summary: summary,
            optimisticRemovals: [ReactionRemoval(
                targetMessageIdHex: target,
                emoji: "👍",
                sender: me
            )],
            optimisticRecords: [:],
            deletedMessageIds: [],
            me: me
        )

        #expect(tallies.isEmpty)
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
    @Test func toggleRecomputesOnlyItsOwnTargetNotUnrelatedSummaries() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "no-such-account"
        let viewModel = ConversationViewModel(appState: appState, group: testGroup())

        viewModel.timelineStore.reactionProjections.setSummary(
            reactionSummary(emoji: "👀", senders: [other]),
            forMessageId: otherTarget
        )
        #expect(viewModel.reactions[otherTarget] == nil)

        let messageOnTarget = AppMessageRecordFfi(
            messageIdHex: target,
            direction: "received",
            groupIdHex: groupId,
            sender: other,
            plaintext: "hi",
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 1,
            receivedAt: 1
        )
        await viewModel.toggleReaction("🔥", on: messageOnTarget)

        #expect(viewModel.reactions[otherTarget] == nil)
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

@MainActor
struct ReactionNotFoundReconcileTests {
    private let me = String(repeating: "1", count: 64)
    private let other = String(repeating: "2", count: 64)
    private let target = String(repeating: "a", count: 64)

    private func reaction(_ emoji: String, by sender: String, id: String, on target: String? = nil) -> TimelineUserReactionFfi {
        TimelineUserReactionFfi(reactionMessageIdHex: id, targetMessageIdHex: target ?? self.target,
                                sender: sender, emoji: emoji, reactedAt: 1)
    }

    private func tally(_ cache: ConversationReactionProjectionCache, _ emoji: String) -> ConversationViewModel.ReactionTally? {
        cache.tallies(forMessageId: target).first { $0.emoji == emoji }
    }

    @Test func sameEmojiAddedLaterOnAnotherDeviceIsNotMasked() {
        let cache = ConversationReactionProjectionCache()
        cache.insertRemoval(ReactionRemoval(targetMessageIdHex: target, emoji: "❤️", sender: me))
        cache.reconcileAfterAuthoritativeRead([], target: target, me: me)

        let later = ConversationReactionPolicy.summary(from: [reaction("❤️", by: me, id: "linked")])
        cache.setSummary(later, forMessageId: target)
        _ = cache.recompute(targets: [target], deletedMessageIds: [], me: me)

        #expect(tally(cache, "❤️")?.mine == true)
        #expect(!cache.hasOptimistic)
    }

    @Test func authoritativeReadReplacesAStaleSummary() {
        let cache = ConversationReactionProjectionCache()
        let stale = ConversationReactionPolicy.summary(from: [reaction("❤️", by: me, id: "old"), reaction("❤️", by: other, id: "o")])
        cache.setSummary(stale, forMessageId: target)
        cache.insertRemoval(ReactionRemoval(targetMessageIdHex: target, emoji: "❤️", sender: me))

        cache.reconcileAfterAuthoritativeRead([reaction("❤️", by: other, id: "o")], target: target, me: me)
        _ = cache.recompute(targets: [target], deletedMessageIds: [], me: me)

        #expect(tally(cache, "❤️")?.mine == false)
        #expect(tally(cache, "❤️")?.count == 1)
        #expect(!cache.hasOptimistic)
    }

    @Test func readKeepsRemovalsForOtherTargetsAndSenders() {
        let otherTarget = String(repeating: "b", count: 64)
        let kept: Set<ReactionRemoval> = [
            ReactionRemoval(targetMessageIdHex: otherTarget, emoji: "❤️", sender: me),
            ReactionRemoval(targetMessageIdHex: target, emoji: "❤️", sender: other),
        ]
        let removals = kept.union([ReactionRemoval(targetMessageIdHex: target, emoji: "👍", sender: me)])

        #expect(ConversationReactionPolicy.removalsAfterAuthoritativeRead(removals, target: target, me: me) == kept)
    }

    @Test func summaryCountsEachSenderOncePerEmojiInTallyOrder() {
        let summary = ConversationReactionPolicy.summary(from: [
            reaction("👍", by: me, id: "1"),
            reaction("👍", by: me, id: "2"),
            reaction("❤️", by: me, id: "3"),
            reaction("❤️", by: other, id: "4"),
        ])

        #expect(summary.byEmoji.map(\.emoji) == ["❤️", "👍"])
        #expect(summary.byEmoji.allSatisfy { Int($0.count) == Set($0.senders).count })
    }
}
