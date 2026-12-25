import Foundation
import MarmotKit

/// One optimistic "un-react" placeholder: suppresses `sender` from a
/// target+emoji tally until the un-react lands server-side (#349).
nonisolated struct ReactionRemoval: Hashable {
    let targetMessageIdHex: String
    let emoji: String
    let sender: String
}

/// How the local "react" and "un-react" placeholders give way once the actual
/// reactions on a message were read.
enum ConversationReactionPolicy {
    nonisolated static func summary(from reactions: [TimelineUserReactionFfi]) -> TimelineReactionSummaryFfi {
        var sendersByEmoji: [String: [String]] = [:]
        for reaction in reactions where !(sendersByEmoji[reaction.emoji]?.contains(reaction.sender) ?? false) {
            sendersByEmoji[reaction.emoji, default: []].append(reaction.sender)
        }
        let byEmoji = sendersByEmoji
            .map { TimelineReactionEmojiFfi(emoji: $0.key, count: UInt32($0.value.count), senders: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji < $1.emoji }
        return TimelineReactionSummaryFfi(byEmoji: byEmoji, userReactions: reactions)
    }

    nonisolated static func removalsAfterAuthoritativeRead(
        _ removals: Set<ReactionRemoval>,
        target: String,
        me: String
    ) -> Set<ReactionRemoval> {
        removals.filter { $0.targetMessageIdHex != target || $0.sender != me }
    }
}
