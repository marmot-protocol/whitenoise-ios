import Foundation
import MarmotKit

/// A local "un-react" that hides `sender` from an emoji's tally until the
/// window agrees (#349).
nonisolated struct ReactionRemoval: Hashable {
    let targetMessageIdHex: String
    let emoji: String
    let sender: String
}

/// The reactions shown on each message: MDK's preview from the conversation
/// window, with this account's own changes laid over it until a window agrees.
/// A local "react" is a made-up kind-7 event, keyed by its own temporary id.
@MainActor
final class ConversationReactionProjectionCache {
    typealias PreparedDetailsBuilder = @MainActor (
        _ value: ConversationReactionsFfi,
        _ target: String,
        _ me: String,
        _ optimisticRecords: [String: AppMessageRecordFfi],
        _ optimisticRemovals: Set<ReactionRemoval>
    ) -> ConversationViewModel.ReactionDetails

    private struct PreparedCacheEntry {
        let value: ConversationReactionsFfi
        let me: String
        let details: ConversationViewModel.ReactionDetails
        let tallies: [ConversationViewModel.ReactionTally]
    }

    private static let emptyDetails = ConversationViewModel.ReactionDetails(groups: [])

    private var optimisticRecords: [String: AppMessageRecordFfi] = [:]
    private var optimisticRemovals: Set<ReactionRemoval> = []
    private var preparedCache: [String: PreparedCacheEntry] = [:]
    private let preparedDetailsBuilder: PreparedDetailsBuilder

    init(
        preparedDetailsBuilder: @escaping PreparedDetailsBuilder = ConversationReactionProjectionCache.buildPreparedDetails
    ) {
        self.preparedDetailsBuilder = preparedDetailsBuilder
    }

    // MARK: Window preview

    func installPrepared(_ value: ConversationReactionsFfi, target: String, me: String) {
        let mine = Set(value.items.filter(\.viewerReacted).map(\.emoji))
        optimisticRecords = optimisticRecords.filter { _, record in
            guard record.sender == me, mine.contains(record.plaintext),
                  case .reaction(let id) = MessageSemantics.classify(record), id == target else { return true }
            return false
        }
        optimisticRemovals = optimisticRemovals.filter {
            $0.targetMessageIdHex != target || $0.sender != me || mine.contains($0.emoji)
        }
        preparedCache[target] = nil
    }

    func prunePrepared(keeping activeTargets: @autoclosure () -> Set<String>) {
        guard !preparedCache.isEmpty else { return }
        let targets = activeTargets()
        preparedCache = preparedCache.filter { targets.contains($0.key) }
    }

    func preparedDetails(_ value: ConversationReactionsFfi, target: String, me: String) -> ConversationViewModel.ReactionDetails {
        if value.items.isEmpty && value.omittedKinds == 0 && value.totalCount == 0 && !hasOptimistic {
            return Self.emptyDetails
        }
        return cachedPreparedEntry(value, target: target, me: me).details
    }

    func preparedTallies(_ value: ConversationReactionsFfi, target: String, me: String) -> [ConversationViewModel.ReactionTally] {
        if value.items.isEmpty && value.omittedKinds == 0 && value.totalCount == 0 && !hasOptimistic {
            return []
        }
        return cachedPreparedEntry(value, target: target, me: me).tallies
    }

    private func cachedPreparedEntry(
        _ value: ConversationReactionsFfi,
        target: String,
        me: String
    ) -> PreparedCacheEntry {
        if let cached = preparedCache[target], cached.value == value, cached.me == me {
            return cached
        }
        let details = preparedDetailsBuilder(value, target, me, optimisticRecords, optimisticRemovals)
        let entry = PreparedCacheEntry(value: value, me: me, details: details, tallies: details.tallies)
        preparedCache[target] = entry
        return entry
    }

    static func buildPreparedDetails(
        _ value: ConversationReactionsFfi,
        target: String,
        me: String,
        optimisticRecords: [String: AppMessageRecordFfi],
        optimisticRemovals: Set<ReactionRemoval>
    ) -> ConversationViewModel.ReactionDetails {
        var groups = value.items.map {
            ConversationViewModel.ReactionDetails.EmojiGroup(emoji: $0.emoji, senders: $0.reactors,
                mine: $0.viewerReacted, totalCount: Int(clamping: $0.count),
                reactionMessageIdHex: $0.reactionMessageIdHex)
        }
        let additions = Set(optimisticRecords.values.compactMap { record -> String? in
            guard record.sender == me, case .reaction(let id) = MessageSemantics.classify(record), id == target else { return nil }
            return record.plaintext
        })
        for emoji in additions where !groups.contains(where: { $0.emoji == emoji }) {
            groups.append(.init(emoji: emoji, senders: [], mine: false, totalCount: 0))
        }
        groups = groups.compactMap { group in
            let removed = optimisticRemovals.contains { $0.targetMessageIdHex == target && $0.emoji == group.emoji && $0.sender == me }
            let mine = removed ? false : (group.mine || additions.contains(group.emoji))
            let count = max(0, group.count + (mine ? 1 : 0) - (group.mine ? 1 : 0))
            guard count > 0 else { return nil }
            var senders = group.senders.filter { $0 != me }
            if mine && !me.isEmpty { senders.append(me) }
            return .init(emoji: group.emoji, senders: senders, mine: mine, totalCount: count,
                reactionMessageIdHex: group.reactionMessageIdHex)
        }
        let original = value.items.reduce(0) { $0 + Int(clamping: $1.count) }
        let adjusted = Int(clamping: value.totalCount) + groups.reduce(0) { $0 + $1.count } - original
        return .init(groups: groups, omittedKinds: value.omittedKinds, totalCount: max(0, adjusted))
    }

    // MARK: Optimistic overlay (toggle write-path)

    var hasOptimistic: Bool { !optimisticRecords.isEmpty || !optimisticRemovals.isEmpty }

    func removeAllOptimistic() {
        optimisticRecords.removeAll()
        optimisticRemovals.removeAll()
        preparedCache.removeAll()
    }

    func insertRemoval(_ removal: ReactionRemoval) {
        optimisticRemovals.insert(removal)
        preparedCache[removal.targetMessageIdHex] = nil
    }

    @discardableResult
    func removeRemoval(_ removal: ReactionRemoval) -> Bool {
        let removed = optimisticRemovals.remove(removal) != nil
        if removed {
            preparedCache[removal.targetMessageIdHex] = nil
        }
        return removed
    }

    func setRecord(_ record: AppMessageRecordFfi, forKey key: String) {
        if let previous = optimisticRecords[key],
           case .reaction(let prevTarget) = MessageSemantics.classify(previous) {
            preparedCache[prevTarget] = nil
        }
        optimisticRecords[key] = record
        if case .reaction(let target) = MessageSemantics.classify(record) {
            preparedCache[target] = nil
        }
    }

    @discardableResult
    func removeRecord(forKey key: String) -> AppMessageRecordFfi? {
        let removed = optimisticRecords.removeValue(forKey: key)
        if let removed, case .reaction(let target) = MessageSemantics.classify(removed) {
            preparedCache[target] = nil
        }
        return removed
    }

    func restoreRecords(_ records: [String: AppMessageRecordFfi]) {
        for (key, record) in records {
            setRecord(record, forKey: key)
        }
    }

    /// Removes (and returns) this sender's optimistic react records for a
    /// target, so an "un-react" can roll them back on failure.
    func removeMatchingRecords(target: String, sender: String) -> [String: AppMessageRecordFfi] {
        var removed: [String: AppMessageRecordFfi] = [:]
        for (key, record) in optimisticRecords {
            guard record.sender == sender,
                  case .reaction(let recordTarget) = MessageSemantics.classify(record),
                  recordTarget == target
            else { continue }
            removed[key] = record
        }
        for key in removed.keys { optimisticRecords.removeValue(forKey: key) }
        if !removed.isEmpty {
            preparedCache[target] = nil
        }
        return removed
    }
}
