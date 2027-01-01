import Foundation
import MarmotKit

/// Per-row media display cache for the conversation timeline. Owns three dumb
/// mirrors and their incremental maintenance:
///
/// - `referencesByMessageId` — accepted and rejected attachment outcomes mirrored
///   from each timeline row's `media` projection at ingest (Marmot resolves the
///   imeta tags + source_epoch). No iOS-side derivation, no separate `listMedia`
///   round-trip.
/// - `pendingByRowId` — optimistic attachments staged by the send pipeline,
///   keyed by the pending/transient row id. Takes precedence over the projection
///   so a just-sent bubble renders before its confirmed row arrives.
/// - `projectionsByRowId` — the built `MessageMediaAttachment` display items per
///   row, derived from the references. If a row mirror is present but empty, that
///   empty projection is authoritative; the tag-classification fallback is only
///   for local rows that have no captured Rust projection yet (optimistic upload /
///   compatibility records).
///
/// Sibling to `ConversationMarkdownProjectionCache` — both peel the row-display
/// projections out of the view model ahead of the core message mirror. This one
/// is bigger because it carries the two extra write-paths (ingest references and
/// send-pipeline pending media). It owns no conversation state: the
/// message-id → row resolution needed by the by-message-id update path is passed
/// in per call.
@MainActor
final class ConversationMediaProjectionCache {
    private var sourceIDs: [String: String] = [:]
    private var referencesByMessageId: [String: [MediaAttachmentOutcomeFfi]] = [:]
    private var pendingByRowId: [String: [MessageMediaAttachment]] = [:]
    private var ownSends = OwnSendMediaStore()
    private var projectionsByRowId: [String: [MessageMediaAttachment]] = [:]
    private var projectionKeysByRowId: [String: ProjectionKey] = [:]
    private var customEmojiByRowId: [String: RowCustomEmoji] = [:]
    private(set) var customEmojiRevision = 0
    private let builders: ConversationProjectionBuilders

    init(builders: ConversationProjectionBuilders = .live) {
        self.builders = builders
    }

    private enum ProjectionSourceKey: Equatable {
        case mirrored([MediaAttachmentOutcomeFfi])
        case fallback(kind: UInt64, tags: [MessageTagFfi])
    }

    private struct RowCustomEmoji {
        let messageIdHex: String
        let candidates: [CustomEmojiShortcode: MessageMediaAttachment]
    }

    private struct ProjectionKey: Equatable {
        let ownerId: String
        let messageIdHex: String
        let source: ProjectionSourceKey
        let sourceMessageID: String?
        // Inline custom emoji candidates depend on the row's `emoji` tags as
        // well as its attachments.
        let kind: UInt64
        let emojiTags: [MessageTagFfi]

        init(
            record: AppMessageRecordFfi,
            ownerId: String,
            mirroredReferences: [MediaAttachmentOutcomeFfi]?,
            sourceMessageID: String?
        ) {
            self.sourceMessageID = sourceMessageID
            self.ownerId = ownerId
            messageIdHex = record.messageIdHex
            kind = record.kind
            emojiTags = record.tags.filter { $0.values.first == "emoji" }
            if let mirroredReferences {
                source = .mirrored(mirroredReferences)
            } else {
                source = .fallback(kind: record.kind, tags: record.tags)
            }
        }
    }

    // MARK: Reads

    func sourceMessageID(for messageID: String) -> String? { sourceIDs[messageID] }

    func items(for item: TimelineItem) -> [MessageMediaAttachment] {
        if let pending = pendingByRowId[item.id] {
            return pending
        }
        return (projectionsByRowId[item.id] ?? []).map(ownSends.overlay)
    }

    /// Tag-matched inline emoji candidates for a confirmed row. `TimelineStore`
    /// claims those the bubble actually displays.
    func customEmojiCandidates(for item: TimelineItem) -> [CustomEmojiShortcode: MessageMediaAttachment] {
        guard pendingByRowId[item.id] == nil else { return [:] }
        return customEmojiByRowId[item.id]?.candidates ?? [:]
    }

    func items(for record: AppMessageRecordFfi, ownerId: String) -> [MessageMediaAttachment] {
        build(for: record, ownerId: ownerId).map(ownSends.overlay)
    }

    func build(for record: AppMessageRecordFfi, ownerId: String) -> [MessageMediaAttachment] {
        // Prefer the row-resolved outcomes, including rejected siblings.
        // A present-but-empty mirror is authoritative: Rust saw the row and chose
        // no media, so do not re-derive media from tags here. Fall back to tag
        // classification only when there is no captured row projection at all
        // (e.g. local/optimistic sends before the confirmed row is mirrored).
        if let outcomes = referencesByMessageId[record.messageIdHex] {
            guard !outcomes.isEmpty else { return [] }
            return builders.mediaFromOutcomes(outcomes, ownerId, record.messageIdHex, sourceIDs[record.messageIdHex])
        }
        guard case .media(let references) = MessageSemantics.classify(record) else { return [] }
        return builders.mediaFromReferences(references, ownerId, record.messageIdHex)
    }

    // MARK: Resolved references (ingest write-path)

    func setOutcomes(_ outcomes: [MediaAttachmentOutcomeFfi], forMessageId messageIdHex: String, sourceMessageId: String? = nil) {
        sourceIDs[messageIdHex] = sourceMessageId
        referencesByMessageId[messageIdHex] = outcomes
    }

    private static func accepted(_ references: [MediaAttachmentReferenceFfi]) -> [MediaAttachmentOutcomeFfi] {
        references.enumerated().map { .accepted(attachmentIndex: UInt32(clamping: $0.offset), reference: $0.element) }
    }

    func removeReferences(forMessageId messageIdHex: String) {
        referencesByMessageId[messageIdHex] = nil
        sourceIDs[messageIdHex] = nil
    }

    /// Mirrors the resolved references for one message (from the timeline row, or
    /// from an upload result so a just-sent bubble renders before its row
    /// arrives) and refreshes that message's projection.
    @discardableResult
    func replaceReferences(
        _ references: [MediaAttachmentReferenceFfi],
        forMessageId messageIdHex: String,
        itemResolver: (String) -> TimelineItem?
    ) -> Bool {
        let outcomes = Self.accepted(references)
        guard referencesByMessageId[messageIdHex] != outcomes else { return false }
        referencesByMessageId[messageIdHex] = outcomes
        return updateProjection(forMessageId: messageIdHex, itemResolver: itemResolver)
    }

    // MARK: Pending optimistic media (send-pipeline write-path)

    var hasPending: Bool { !pendingByRowId.isEmpty }

    func pending(forRowId rowId: String) -> [MessageMediaAttachment]? {
        pendingByRowId[rowId]
    }

    func setPending(_ items: [MessageMediaAttachment], forRowId rowId: String) {
        pendingByRowId[rowId] = items
    }

    @discardableResult
    func removePending(forRowId rowId: String) -> [MessageMediaAttachment]? {
        pendingByRowId.removeValue(forKey: rowId)
    }

    func removeAllPending() {
        pendingByRowId.removeAll()
        ownSends = OwnSendMediaStore()
    }

    func retainOwnSend(
        _ item: MessageMediaAttachment,
        plaintextSha256: String,
        matchesPublishedPlaintext: Bool = true
    ) {
        ownSends.retain(
            item,
            plaintextSha256: plaintextSha256,
            matchesPublishedPlaintext: matchesPublishedPlaintext
        )
    }

    // MARK: Projection maintenance

    @discardableResult
    func update(for item: TimelineItem) -> Bool {
        if pendingByRowId[item.id] != nil {
            return remove(rowId: item.id)
        }
        guard case .message(let record, _) = item.kind else {
            return remove(rowId: item.id)
        }
        let key = ProjectionKey(
            record: record,
            ownerId: item.id,
            mirroredReferences: referencesByMessageId[record.messageIdHex],
            sourceMessageID: sourceIDs[record.messageIdHex]
        )
        let previousKey = projectionKeysByRowId[item.id]
        guard previousKey != key else { return false }
        let next = build(for: record, ownerId: item.id)
        projectionKeysByRowId[item.id] = key
        let emojiChanged = updateCustomEmoji(rowId: item.id, record: record, attachments: next)
        guard !next.isEmpty else {
            return (projectionsByRowId.removeValue(forKey: item.id) != nil) || emojiChanged
        }
        // A new source can own the same displayed bytes and slot after an edit.
        guard previousKey?.sourceMessageID != key.sourceMessageID || projectionsByRowId[item.id] != next else { return emojiChanged }
        projectionsByRowId[item.id] = next
        return true
    }

    private func updateCustomEmoji(rowId: String, record: AppMessageRecordFfi, attachments: [MessageMediaAttachment]) -> Bool {
        let candidates = record.kind == MessageSemantics.kindChat || record.kind == MessageSemantics.kindComment
            ? CustomEmojiResolver.candidates(tags: record.tags, attachments: attachments)
            : [:]
        guard !candidates.isEmpty else {
            let removed = customEmojiByRowId.removeValue(forKey: rowId) != nil
            if removed { customEmojiRevision &+= 1 }
            return removed
        }
        guard customEmojiByRowId[rowId]?.candidates != candidates
                || customEmojiByRowId[rowId]?.messageIdHex != record.messageIdHex else { return false }
        customEmojiByRowId[rowId] = RowCustomEmoji(messageIdHex: record.messageIdHex, candidates: candidates)
        customEmojiRevision &+= 1
        return true
    }

    @discardableResult
    func remove(rowId: String) -> Bool {
        let removedProjection = projectionsByRowId.removeValue(forKey: rowId) != nil
        let removedEmoji = customEmojiByRowId.removeValue(forKey: rowId) != nil
        if removedEmoji { customEmojiRevision &+= 1 }
        projectionKeysByRowId.removeValue(forKey: rowId)
        return removedProjection || removedEmoji
    }

    @discardableResult
    func rebuild(for items: [TimelineItem]) -> Bool {
        var changed = false
        var activeRowIds = Set<String>()
        for item in items {
            guard case .message = item.kind else { continue }
            activeRowIds.insert(item.id)
            changed = update(for: item) || changed
        }
        for rowId in Array(projectionKeysByRowId.keys) where !activeRowIds.contains(rowId) {
            changed = remove(rowId: rowId) || changed
        }
        return changed
    }

    @discardableResult
    func updateProjection(forMessageId messageIdHex: String, itemResolver: (String) -> TimelineItem?) -> Bool {
        let rowId = "msg:\(messageIdHex)"
        guard let item = itemResolver(messageIdHex) else {
            return remove(rowId: rowId)
        }
        return update(for: item)
    }
}

nonisolated struct OwnSendMediaStore {
    static let itemLimit = 20
    static let byteBudget = 64 * 1024 * 1024

    private struct Entry {
        let item: MessageMediaAttachment
        let matchesPublishedPlaintext: Bool
    }

    private var entriesBySha: [String: Entry] = [:]
    private var order: [String] = []
    private var retainedBytes = 0

    mutating func retain(
        _ item: MessageMediaAttachment,
        plaintextSha256: String,
        matchesPublishedPlaintext: Bool = true
    ) {
        guard let data = item.localData, data.count <= Self.byteBudget else { return }
        let sha = plaintextSha256.lowercased()
        if let previous = entriesBySha.removeValue(forKey: sha) {
            retainedBytes -= previous.item.localData?.count ?? 0
            order.removeAll { $0 == sha }
        }
        entriesBySha[sha] = Entry(item: item, matchesPublishedPlaintext: matchesPublishedPlaintext)
        order.append(sha)
        retainedBytes += data.count
        while order.count > Self.itemLimit || retainedBytes > Self.byteBudget {
            let evicted = order.removeFirst()
            retainedBytes -= entriesBySha.removeValue(forKey: evicted)?.item.localData?.count ?? 0
        }
    }

    func overlay(_ item: MessageMediaAttachment) -> MessageMediaAttachment {
        guard item.localData == nil,
              let reference = item.reference,
              let own = entriesBySha[reference.plaintextSha256.lowercased()]
        else { return item }
        var overlaid = MessageMediaAttachment(
            id: item.id,
            reference: reference,
            fileName: item.fileName,
            mediaType: item.mediaType,
            dim: item.dim,
            localData: own.item.localData,
            thumbnail: own.item.thumbnail,
            durationSeconds: own.item.durationSeconds,
            waveformSamples: own.item.waveformSamples,
            rejectionKind: item.rejectionKind,
            localTarget: item.localTarget,
            displayIndex: item.displayIndex,
            localDataToken: own.item.localDataToken
        )
        overlaid.localDataIsDisplayOnly = !own.matchesPublishedPlaintext
        overlaid.sourceHint = item.sourceHint
        overlaid.ownerMessageIdHex = item.ownerMessageIdHex
        overlaid.demand = item.demand
        return overlaid
    }
}
