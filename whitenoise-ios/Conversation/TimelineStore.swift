import Foundation
import Observation
import OSLog
import MarmotKit

nonisolated struct ConversationReplyPreview: Equatable {
    let name: String
    let text: String
    let media: MessageMediaAttachment?
    let isPoll: Bool
    let senderAccountIdHex: String?

    init(name: String, text: String, media: MessageMediaAttachment?, isPoll: Bool = false, senderAccountIdHex: String? = nil) {
        self.isPoll = isPoll
        self.name = name
        self.media = media
        self.senderAccountIdHex = senderAccountIdHex
        self.text = text.isEmpty ? (media?.rejectionMessage ?? media?.fileName ?? "") : text
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.text == rhs.text && lhs.isPoll == rhs.isPoll && lhs.media == rhs.media
            && lhs.senderAccountIdHex == rhs.senderAccountIdHex
            && lhs.media?.localTarget == rhs.media?.localTarget && lhs.media?.sourceHint == rhs.media?.sourceHint
    }

    static func excerpt(_ rendered: String) -> String {
        for line in rendered.lazy.split(whereSeparator: \.isNewline) {
            if let text = ContentSanitizer.compactSingleLine(String(line), maxLength: 120), !text.isEmpty { return text }
        }
        return ""
    }
}

/// Owns the conversation's merged timeline: the durable message mirror, the
/// optimistic overlays (pending sends, session system events),  the row-display projection caches (markdown / media / reaction /
/// deleted / edit), pagination edges, and the rebuild engine that folds them into the
/// published `timeline`.
///
/// Carved out of `ConversationViewModel` (Phase 5b core). The view model keeps
/// the group roster, the IO subscription tasks, the send/react/delete FFI
/// orchestration, read-marking, mention autocomplete, and lifecycle — and drives
/// this store: it feeds pages in (`applyTimelinePage`/`applyTimelineSubscriptionUpdate`),
/// hands optimistic rows to it (`applyPendingOutgoingMessage`/`confirmSent`), and
/// reads projections back out (`reactions`/`mediaItems`/`record`/…). Pure
/// timeline statics stay on `ConversationViewModel` (referenced here as
/// `ConversationViewModel.x`) so their tests are untouched.
///
/// Thin-shell ownership boundary:
/// - Binding projection mirrors: `messageById`, `messageStatusById`,
///   `replyTargetByMessageId`, `replyProjectionKnownMessageIds`,
///   `replyPreviewsByMessageId`, row media/reaction/delete inputs, pagination
///   edges. These are copied from timeline rows and never repaired from another
///   Marmot read.
/// - UI optimistic overlays: pending/failed sends, pending media, optimistic
///   reaction toggles, optimistic delete tombstones, and session system rows.
/// - Compatibility fallbacks: tag parsing is allowed only for local/transient
///   records that have no row projection yet; row-projected `nil` / empty values
///   are authoritative. Reply text may fall back to an already-loaded target row
///   when Rust provided the target id but not a preview.
/// - UI derivations kept here: loaded-window ordering, markdown display blocks
///   from Rust `contentTokens`, and lightweight display attachment models.
@Observable
@MainActor
final class TimelineStore {
    @ObservationIgnored let visibilityPerformance = MessageVisibilityPerformance()

    struct DurableRowRetryState {
        fileprivate let status: MessageStatus
        fileprivate let projectionRevision: UInt64
    }

    private static let performanceSignposter = OSSignposter(
        subsystem: "dev.ipf.whitenoise.ios",
        category: "Performance"
    )

    private(set) var timeline: [TimelineItem] = []
    /// Coarse invalidation token for projection data read through methods.
    private(set) var timelineProjectionGeneration = 0
    private(set) var hasMoreBefore = false
    private(set) var hasMoreAfter = false
    private(set) var isLoading = false

    /// Renderable timeline messages we've loaded by id.
    @ObservationIgnored private var messageById: [String: AppMessageRecordFfi] = [:]
    // Prepared windows own pending rows too; local attempts are only shown on definite failure.
    enum LocalSendPhase: Equatable {
        case pending, accepted, completionUnknown, published, failed
    }
    /// Correlation state for one locally staged send. The optimistic row is
    /// rendered the moment Send is tapped, so MDK's own pending projection —
    /// which commits before `sendMessageDraft` returns its id — has to be bound
    /// to that row rather than rendering a second bubble.
    private struct LocalSendCorrelation {
        let clientToken: String
        /// Monotonic start for the tap -> MDK-window-update phase; consumed once.
        var stagedAt: ProductAnalyticsRecorder.Timing?
        /// Only a send already handed to MDK can have a durable row.
        var submitted = false
        var claimedMessageId: String?
        /// True once the send response named the id; a speculative claim can be
        /// rebound by that answer, an authoritative one never is.
        var claimIsAuthoritative = false
    }
    @ObservationIgnored private var localSendCorrelations: [String: LocalSendCorrelation] = [:]
    @ObservationIgnored private var localSendRowIDByClaimedMessageID: [String: String] = [:]
    @ObservationIgnored private var localSendPhases: [String: LocalSendPhase] = [:]
    @ObservationIgnored private var localSendOrder: [String: UInt64] = [:]
    @ObservationIgnored private var nextLocalSendOrder: UInt64 = 0
    static let maximumLocalEchoes = 200

    // Ordinary chat arrivals don't change the composer controls or introduce an agent.
    private(set) var hasAgentContent = false
    @ObservationIgnored private var lastPublishedCapacity = true

    var canStageOutgoingMessage: Bool {
        access(keyPath: \.canStageOutgoingMessage)
        return hasLocalEchoCapacity
    }

    private var hasLocalEchoCapacity: Bool {
        let unresolved = localSendPhases.keys.filter { transientTimelineItems[$0] != nil }.count
        return unresolved + confirmedPendingTimelineRecordIds.count < Self.maximumLocalEchoes
    }

    func localSendPhase(rowID: String) -> LocalSendPhase? { localSendPhases[rowID] }

    func acceptLocalSend(tempId: String, clientToken: String, messageIdHex: String = "") {
        let rowID = "msg:\(tempId)"
        guard localSendCorrelations[rowID]?.clientToken == clientToken,
              localSendPhases[rowID] != .published else { return }
        localSendPhases[rowID] = .accepted
        guard !messageIdHex.isEmpty else { return }
        let alreadyBound = claimedRowID(forMessageID: messageIdHex) == rowID
        bindLocalSend(rowID: rowID, toMessageID: messageIdHex, authoritative: true)
        if !alreadyBound, messageById[messageIdHex] != nil {
            // The durable row arrived without `clientToken` before acceptance returned;
            // collapse the duplicate row into the optimistic bubble's display id.
            transientTimelineItems[rowID] = nil
            mediaProjections.removePending(forRowId: rowID)
            _ = removeTimelineItem(id: "msg:\(messageIdHex)")
            _ = rebuildTimeline()
            noteProjectionChanged()
        }
    }

    func markSendCompletionUnknown(tempId: String) {
        guard let phase = localSendPhases["msg:\(tempId)"],
              phase == .pending || phase == .completionUnknown else { return }
        localSendPhases["msg:\(tempId)"] = .completionUnknown
    }

    /// Marks a staged row as handed to MDK. Only submitted sends are eligible
    /// to claim an unrecognized own row, so a bubble staged at Send tap cannot
    /// steal a projection that arrived before it reached the SDK.
    func markLocalSendSubmitted(tempId: String) {
        localSendCorrelations["msg:\(tempId)"]?.submitted = true
    }

    /// Replaces a staged row's markdown tokens once the off-MainActor parse
    /// lands. The bubble renders from plaintext until then, so nothing waits on
    /// the parse to become visible.
    func upgradePendingOutgoingTokens(tempId: String, contentTokens: MarkdownDocumentFfi) {
        let rowID = "msg:\(tempId)"
        guard localSendCorrelations[rowID]?.claimedMessageId.flatMap({ messageById[$0] }) == nil,
              let item = transientTimelineItems[rowID],
              case .message(let record, let status) = item.kind,
              record.contentTokens != contentTokens else { return }
        var upgraded = record
        upgraded.contentTokens = contentTokens
        let next = TimelineItem(id: rowID, kind: .message(record: upgraded, status: status), timestamp: item.timestamp)
        transientTimelineItems[rowID] = next
        if upsertTimelineItem(next) {
            noteProjectionChanged()
        }
    }

    func acceptSend(tempId: String, record: AppMessageRecordFfi, summary: SendSummaryFfi) {
        let rowID = "msg:\(tempId)"
        guard localSendPhases[rowID] != nil else { return }
        switch summary.acceptDisposition {
        case .published: localSendPhases[rowID] = .published
        case .acceptedPending: localSendPhases[rowID] = .accepted
        case .completionUnknown: localSendPhases[rowID] = .completionUnknown
        }
        if let id = summary.messageIds.first, !id.isEmpty {
            confirmSent(tempId: tempId, record: record, messageId: id, published: summary.acceptDisposition == .published)
        } else if summary.acceptDisposition == .published {
            confirmSent(tempId: tempId, record: record, messageId: nil)
        }
    }

    @ObservationIgnored private(set) var outgoingLifetime = UUID()
    @ObservationIgnored private var preparedOrder: [String]?
    private(set) var reportedMessageIDs: Set<String> = []
    @ObservationIgnored private var preparedRecords: [String: TimelineMessageRecordFfi] = [:]
    @ObservationIgnored private var displayIDByMessageID: [String: String] = [:]

    func displayID(for messageID: String) -> String {
        displayIDByMessageID[messageID] ?? "msg:\(messageID)"
    }

    func protocolID(forDisplayID displayID: String) -> String? {
        guard let record = messageByRowFrameKey[displayID], !record.messageIdHex.isEmpty else { return nil }
        return record.messageIdHex
    }

    @ObservationIgnored private var messageByRowFrameKey: [String: AppMessageRecordFfi] = [:]
    /// Position of a message id in `timeline`, oldest → newest. Backs the read
    /// watermark's monotonic guard, which has to be O(1) on every visible row.
    @ObservationIgnored private var timelineIndexByMessageId: [String: Int] = [:]
    /// Position of a row frame key in `timeline`, oldest → newest. Backs O(V)
    /// visible-range and topmost-row lookups during scroll.
    @ObservationIgnored private var rowIndexByRowFrameKey: [String: Int] = [:]
    /// Cached `newestTailWatermarkCandidate()` per `timelineProjectionGeneration`.
    @ObservationIgnored private var tailWatermarkCandidateCache: (generation: Int, candidate: AppMessageRecordFfi?)?
    /// Monotonic canonical history order key per loaded durable message id.
    @ObservationIgnored private var orderKeyByMessageId: [String: TimelineHistoryOrderKey] = [:]
    @ObservationIgnored private var messageStatusById: [String: MessageStatus] = [:]
    @ObservationIgnored private var durableRowProjectionRevisionById: [String: UInt64] = [:]
    @ObservationIgnored private var nextDurableRowProjectionRevision: UInt64 = 0
    /// Own durable rows whose `sourceMessageIdHex` is still nil — committed
    /// to the group locally and still awaiting a definitive delivery outcome.
    @ObservationIgnored private var undeliveredOwnMessageIds: Set<String> = []
    /// Successful send results whose delivered timeline upsert has not been
    /// consumed yet. Marmot publishes a nil-source local projection before
    /// transport and the sourced projection after transport; the subscription
    /// can deliver that first upsert after the async send call has returned.
    @ObservationIgnored private var publishedOutgoingMessageIdsAwaitingProjection: Set<String> = []
    /// Message ids for which Rust's `replyToMessageIdHex` projection has been
    /// mirrored. Presence with no entry in `replyTargetByMessageId` means the row
    /// authoritatively has no reply target, so do not recover one from tags.
    @ObservationIgnored private var replyProjectionKnownMessageIds: Set<String> = []
    /// Real message ids returned by a successful send before Marmot has mirrored
    /// the durable timeline row. These remain local echoes and must not be evicted
    /// by a racing subscription window snapshot that was captured before the row
    /// appeared in the projected window.
    ///
    /// Invariant: an id enters here only when `confirmSent` maps a temp row to
    /// the same real id Marmot will later use in `TimelineMessageRecordFfi`.
    /// It leaves only when `applyTimelineRecord` mirrors that durable row or
    /// `removeTimelineRecord` drops the row; otherwise a stale entry would keep
    /// eviction immunity after the backend made an authoritative decision.
    @ObservationIgnored private var confirmedPendingTimelineRecordIds: Set<String> = []
    @ObservationIgnored private var replyTargetByMessageId: [String: String] = [:]
    @ObservationIgnored private var replyPreviewsByMessageId: [String: TimelineReplyPreviewFfi] = [:]
    @ObservationIgnored private var replyPreviewDisplayCache: [String: ReplyPreviewDisplayCacheEntry] = [:]
    @ObservationIgnored private var groupSystemByMessageId: [String: GroupSystemEventFfi] = [:]
    /// Parsed structured agent items (kind 1201 with `agent_item`), by first-event message id.
    @ObservationIgnored private var agentItemProjectionByMessageId: [String: AgentItemProjection] = [:]
    /// NIP-22 thread references mirrored from `TimelineMessageRecordFfi.thread`.
    @ObservationIgnored private var threadRefByMessageId: [String: TimelineThreadRefFfi] = [:]
    /// Subagent thread partition rebuilt alongside the timeline.
    @ObservationIgnored private(set) var subagentThreadIndex: AgentSubagentThreadIndex = .empty
    /// Main-transcript suppression of sessions, non-failed turns, and liveness
    /// heartbeats plus turn grouping metadata.
    @ObservationIgnored private(set) var agentTranscriptFilter: AgentTranscriptFilter = .empty
    /// All sender-scoped `(agentPubkeyHex, requestEventIdHex)` settlements observed
    /// across loaded agent items and agent messages.
    @ObservationIgnored private(set) var settledAgentEvents: Set<AgentSettledEventKey> = []
    /// Latest `session` and liveness `notice(kind: "status")` items retained per
    /// lowercased agent pubkey across off-window hydration, live window updates,
    /// and live MDK off-window projection updates.
    @ObservationIgnored private var retainedAgentSessionsByAgent: [String: AgentTrackedItem] = [:]
    @ObservationIgnored private var retainedAgentLivenessByAgent: [String: AgentTrackedItem] = [:]
    /// Message IDs of deleted/invalidated agent items evicted from retained state.
    @ObservationIgnored private var deletedRetainedAgentItemIds: Set<String> = []
    /// Settlements observed on off-window MDK projection updates (so pending controls
    /// targeting off-window sessions clear immediately on settlement).
    @ObservationIgnored private var retainedSettledAgentEvents: Set<AgentSettledEventKey> = []
    /// Tracked `agent_settles` keys from loaded chat/comment messages so non-agent
    /// chats never rescan `messageById.values` tags in `rebuildAgentProjections()`.
    @ObservationIgnored private var agentSettlesByMessageId: [String: [AgentSettledEventKey]] = [:]
    /// Previously waiting approval/question message IDs that transitioned out of `waiting`,
    /// drained by `ConversationViewModel` to dismiss stale delivered notifications.
    @ObservationIgnored private var pendingSettledWaitingNotificationIds: Set<String> = []
    /// Waiting approval/question message IDs observed so far in this session.
    @ObservationIgnored private var observedWaitingAgentItemIds: Set<String> = []
    /// MDK's validated tally for kind-1068 rows; absent means not a valid poll.
    @ObservationIgnored private var pollByMessageId: [String: PollProjectionFfi] = [:]
    /// Last applied kind-1068 record and a counter bumped whenever MDK
    /// reprojects that row (vote, edit, deletion, removal), so a View votes
    /// sheet knows to re-read from the first page.
    @ObservationIgnored private var pollRowRecordByMessageId: [String: TimelineMessageRecordFfi] = [:]
    @ObservationIgnored private var pollReprojectionRevisionByMessageId: [String: UInt64] = [:]
    /// Client tokens of own rows MDK has not yet delivered; edits of these go
    /// through MDK's durable pending-edit queue.
    @ObservationIgnored private var unsettledClientTokenByMessageId: [String: String] = [:]
    @ObservationIgnored private var groupSystemDisplayCache: [String: GroupSystemDisplayCacheEntry] = [:]
    @ObservationIgnored private let projectionBuilders: ConversationProjectionBuilders
    @ObservationIgnored private var transientTimelineItems: [String: TimelineItem] = [:]
    @ObservationIgnored private var systemTimelineItems: [TimelineItem] = []
    /// Account/group-scoped message ids hidden by the local "Delete for me"
    /// action. Records stay mirrored so reply/edit/reaction projections remain
    /// internally consistent; only the rendered timeline filters them.
    @ObservationIgnored private var hiddenMessageIds: Set<String>
    @ObservationIgnored private(set) var blockedAuthorIds: Set<String> = []


    @ObservationIgnored let markdownProjections: ConversationMarkdownProjectionCache
    @ObservationIgnored let relativeTimestampRefresh = RelativeTimestampRefreshScheduler()
    @ObservationIgnored let agentEventProjections: ConversationAgentEventProjectionCache
    @ObservationIgnored let mediaProjections: ConversationMediaProjectionCache
    private struct CustomEmojiCacheEntry {
        let candidates: [CustomEmojiShortcode: MessageMediaAttachment]
        let resolution: CustomEmojiRowResolution
    }
    @ObservationIgnored private var customEmojiCache: [String: CustomEmojiCacheEntry] = [:]
    @ObservationIgnored private var customEmojiCacheGeneration = -1
    @ObservationIgnored private var lastTimestampFormatGeneration = 0
    @ObservationIgnored let reactionProjections = ConversationReactionProjectionCache()
    @ObservationIgnored let deletedProjections = ConversationDeletedMessageProjection()
    @ObservationIgnored let editProjections = ConversationEditProjectionCache()
    @ObservationIgnored private var timelineSignature: [TimelineItemSignature] = []
    @ObservationIgnored private var clusterCalendar: Calendar?
    @ObservationIgnored private var answeredActivityRows: Set<String> = []
    @ObservationIgnored private var clusterAccountId: String?
    @ObservationIgnored private var messageClusterPresentations: [String: MessageClusterPresentation] = [:]
    /// Rows MDK imported from another device or a backup, by message id.
    @ObservationIgnored private var historyImportOrigins: [String: HistoryImportOrigin] = [:]
    /// Where imported history gives way to live messages, by timeline item id.
    @ObservationIgnored private var historyImportBoundaries: [String: HistoryImportOrigin] = [:]

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private let timings: TimelineStoreTimings
    @ObservationIgnored private let groupIdHex: String
    /// Resolves a mention entity to a display name (off the profile cache); set by
    /// the view model so this store holds no profile state.
    @ObservationIgnored var identityNameResolver: ((String) -> String)?
    @ObservationIgnored var mentionResolver: MarkdownMentionResolver = { _ in nil }

    init(
        appState: AppState?,
        groupIdHex: String,
        hiddenMessageIds: Set<String> = [],
        projectionBuilders: ConversationProjectionBuilders = .live,
        timings: TimelineStoreTimings? = nil
    ) {
        self.appState = appState
        self.timings = timings ?? .analytics(of: appState)
        self.groupIdHex = groupIdHex
        self.projectionBuilders = projectionBuilders
        markdownProjections = ConversationMarkdownProjectionCache(builders: projectionBuilders)
        agentEventProjections = ConversationAgentEventProjectionCache(builders: projectionBuilders)
        mediaProjections = ConversationMediaProjectionCache(builders: projectionBuilders)
        self.hiddenMessageIds = Set(hiddenMessageIds.compactMap { Hex.normalized32Bytes($0) })
        relativeTimestampRefresh.relativeUnixSeconds = { [markdownProjections] rowId in
            markdownProjections.relativeTimestampSeconds(forRowId: rowId)
        }
        relativeTimestampRefresh.refreshRows = { [weak self] rowIds in
            self?.refreshRelativeTimestampRows(rowIds)
        }
    }

    // Loading / pagination edges are set by the view model's IO methods.
    func setLoading(_ value: Bool) {
        if isLoading != value { isLoading = value }
    }
    func setHasMoreBefore(_ value: Bool) {
        if hasMoreBefore != value { hasMoreBefore = value }
    }
    func setHasMoreAfter(_ value: Bool) {
        if hasMoreAfter != value { hasMoreAfter = value }
    }

    private var myAccountId: String? { appState?.activeAccount?.accountIdHex }
    private var streamingDebugEnabled: Bool { appState?.streamingDebugEnabled == true }
    private var mentionDisplayNameResolver: MarkdownMentionResolver { mentionResolver }

    private func resolvedAccountDisplayName(_ accountIdHex: String) -> String {
        if let identityNameResolver { return identityNameResolver(accountIdHex) }
        return IdentityPresentation.text(
            accountIdHex: accountIdHex,
            knownName: appState?.knownDisplayName(forAccountIdHex: accountIdHex)
        )
    }

    private var systemEventNaming: GroupSystemEventNaming {
        GroupSystemEventNaming(
            currentAccountIdHex: myAccountId,
            displayName: { self.resolvedAccountDisplayName($0) }
        )
    }

    private struct MessageTimelineSignature: Equatable {
        let messageIdHex: String
        let direction: String
        let sender: String
        let plaintext: String
        let kind: UInt64
        let sourceEpoch: UInt64?
        let retentionSeconds: UInt64?
        let retentionExpiresAt: UInt64?
        let recordedAt: UInt64
        let receivedAt: UInt64
        let contentTokens: MarkdownDocumentFfi
        let tags: [MessageTagFfi]
        let tokenBlockCount: Int
        let tokensTruncated: Bool
        let tagCount: Int
        let agentStatus: String?
        let agentOperation: String?
        let agentOperationName: String?
        let invalidated: Bool
        let agentItemVersion: UInt64?
        let agentItemState: AgentItemStateFfi?
        let agentItemFirstEventMissing: Bool

        init(_ record: AppMessageRecordFfi, agentItem: AgentItemProjection? = nil) {
            invalidated = record.invalidated
            agentItemVersion = agentItem?.item.version
            agentItemState = agentItem?.item.state
            agentItemFirstEventMissing = agentItem?.firstEventMissing ?? false
            messageIdHex = record.messageIdHex
            direction = record.direction
            sender = record.sender
            plaintext = record.plaintext
            kind = record.kind
            sourceEpoch = record.sourceEpoch
            retentionSeconds = record.retentionSeconds
            retentionExpiresAt = record.retentionExpiresAt
            recordedAt = record.recordedAt
            receivedAt = record.receivedAt
            contentTokens = record.contentTokens
            tags = record.tags
            tokenBlockCount = record.contentTokens.blocks.count
            tokensTruncated = record.contentTokens.truncated
            tagCount = record.tags.count
            switch MessageSemantics.classify(record) {
            case .agentActivity, .agentOperation:
                agentStatus = MessageSemantics.firstValue(of: "status", in: record.tags)
                agentOperation = MessageSemantics.firstValue(of: "operation", in: record.tags)
                agentOperationName = MessageSemantics.firstValue(of: "operation-name", in: record.tags)
            default:
                agentStatus = nil
                agentOperation = nil
                agentOperationName = nil
            }
        }
    }

    private enum TimelineItemSignatureKind: Equatable {
        case message(MessageTimelineSignature, MessageStatus)
        case systemEvent(SystemEvent)
    }

    private struct TimelineItemSignature: Equatable {
        let id: String
        let timestamp: UInt64
        let kind: TimelineItemSignatureKind

        init(_ item: TimelineItem, agentItem: AgentItemProjection? = nil) {
            id = item.id
            timestamp = item.timestamp
            switch item.kind {
            case .message(let record, let status):
                kind = .message(MessageTimelineSignature(record, agentItem: agentItem), status)
            case .systemEvent(let event):
                kind = .systemEvent(event)
            }
        }
    }

    private enum ReplyPreviewSourceSignature: Equatable {
        case projected(
            sourceMessageID: String?,
            sender: String,
            plaintext: String,
            kind: UInt64,
            tokenBlockCount: Int,
            tokensTruncated: Bool,
            mediaJson: String?,
            media: [MediaAttachmentOutcomeFfi],
            deleted: Bool,
            deletionSource: DeletionSourceFfi
        )
        case loadedTarget(record: MessageTimelineSignature, sourceMessageID: String?, deleted: Bool, deletionSource: DeletionSourceFfi)
    }

    private struct ReplyPreviewDisplayCacheKey: Equatable {
        let messageIdHex: String
        let targetId: String
        let source: ReplyPreviewSourceSignature
        var targetUnsupported = false
        var targetHasMalformedPoll = false
    }

    private struct ReplyPreviewDisplayCacheEntry {
        let key: ReplyPreviewDisplayCacheKey
        let value: ConversationReplyPreview
    }

    private struct GroupSystemDisplayCacheKey: Equatable {
        let record: MessageTimelineSignature
        let profileGeneration: Int
    }

    private struct GroupSystemDisplayCacheEntry {
        let key: GroupSystemDisplayCacheKey
        let text: String?
    }

    // MARK: - Loaded-window queries

    func timelineIndex(forMessageIdHex messageIdHex: String) -> Int? {
        timelineIndexByMessageId[messageIdHex]
    }

    func visibleIndexRange(forRowFrameKeys visibleRowKeys: Set<String>) -> ClosedRange<Int>? {
        guard !visibleRowKeys.isEmpty else { return nil }
        var lower: Int?
        var upper: Int?
        for key in visibleRowKeys {
            guard let index = rowIndexByRowFrameKey[key] else { continue }
            lower = lower.map { min($0, index) } ?? index
            upper = upper.map { max($0, index) } ?? index
        }
        guard let lower, let upper else { return nil }
        return lower...upper
    }

    func topmostVisibleRow(forRowFrameKeys visibleRowKeys: Set<String>) -> TimelineItem? {
        guard !visibleRowKeys.isEmpty else { return nil }
        var minIndex: Int?
        for key in visibleRowKeys {
            guard let index = rowIndexByRowFrameKey[key] else { continue }
            minIndex = minIndex.map { min($0, index) } ?? index
        }
        guard let minIndex, timeline.indices.contains(minIndex) else { return nil }
        return timeline[minIndex]
    }

    /// The newest eligible watermark candidate across `timeline` and hidden
    /// subagent/agent records, cached per `timelineProjectionGeneration`.
    func newestTailWatermarkCandidate() -> AppMessageRecordFfi? {
        let generation = timelineProjectionGeneration
        if let cached = tailWatermarkCandidateCache, cached.generation == generation {
            return cached.candidate
        }
        var newest: (record: AppMessageRecordFfi, key: TimelineHistoryOrderKey)?
        func consider(_ record: AppMessageRecordFfi) {
            guard let key = ConversationReadMarker.nextWatermark(
                candidateKey: orderKeyByMessageId[record.messageIdHex],
                pendingKey: newest?.key,
                flushedKey: nil,
                kind: record.kind,
                tags: record.tags,
                isDeleted: deletedProjections.contains(record.messageIdHex)
            ) else { return }
            newest = (record, key)
        }
        for item in timeline {
            if case .message(let record, _) = item.kind {
                consider(record)
            }
        }
        if !subagentThreadIndex.hiddenFromMainTimeline.isEmpty
            || !agentTranscriptFilter.hiddenFromMainTimeline.isEmpty {
            for record in hiddenSubagentWatermarkCandidates() {
                consider(record)
            }
        }
        tailWatermarkCandidateCache = (generation, newest?.record)
        return newest?.record
    }

    // MARK: - Projection accessors

    /// Reaction tallies for a target message (empty when none).
    func reactions(for messageIdHex: String) -> [ConversationViewModel.ReactionTally] {
        _ = timelineProjectionGeneration
        return reactionProjections.tallies(forMessageId: messageIdHex)
    }

    func reactionDetails(for messageIdHex: String) -> ConversationViewModel.ReactionDetails {
        _ = timelineProjectionGeneration
        return reactionProjections.details(forMessageId: messageIdHex)
    }

    /// The row's poll with any in-flight local vote applied.
    func poll(for messageIdHex: String) -> PollProjectionFfi? {
        _ = timelineProjectionGeneration
        guard let poll = pollByMessageId[messageIdHex] else { return nil }
        guard let pending = pendingPollSelections[messageIdHex] else { return poll }
        return PollPresentation.applyingLocalSelection(pending, to: poll)
    }

    /// Changes whenever MDK reprojects the poll row; zero before it is seen.
    func pollReprojectionRevision(for messageIdHex: String) -> UInt64 {
        _ = timelineProjectionGeneration
        return pollReprojectionRevisionByMessageId[messageIdHex] ?? 0
    }

    private func notePollRowReprojection(_ record: TimelineMessageRecordFfi?, messageIdHex: String, live: Bool) {
        let previous = pollRowRecordByMessageId[messageIdHex]
        guard record != nil || previous != nil else { return }
        // Window reloads re-apply unchanged rows; only a live upsert or a
        // changed record counts as a reprojection.
        guard live || previous != record else { return }
        pollRowRecordByMessageId[messageIdHex] = record
        pollReprojectionRevisionByMessageId[messageIdHex, default: 0] &+= 1
    }

    @ObservationIgnored private var pendingPollSelections: [String: [String]] = [:]

    func unsettledClientToken(forMessageId messageIdHex: String) -> String? {
        unsettledClientTokenByMessageId[messageIdHex]
    }

    func setPendingPollSelection(_ selection: [String]?, forMessageId messageIdHex: String) {
        pendingPollSelections[messageIdHex] = selection
        noteProjectionChanged()
    }

    func pendingPollSelection(forMessageId messageIdHex: String) -> [String]? {
        pendingPollSelections[messageIdHex]
    }

    func messageClusterPresentation(for item: TimelineItem, calendar: Calendar = .current) -> MessageClusterPresentation {
        _ = timelineProjectionGeneration
        let accountId = myAccountId
        if clusterCalendar != calendar || clusterAccountId != accountId {
            messageClusterPresentations = MessageClusterProjection.presentations(
                for: timeline,
                historyImportBoundaries: historyImportBoundaries,
                nonClusterableMessageIds: Set(agentItemProjectionByMessageId.keys),
                myAccountId: accountId,
                calendar: calendar
            )
            clusterCalendar = calendar
            clusterAccountId = accountId
        }
        return messageClusterPresentations[item.id] ?? .none
    }

    func historyImportBoundary(before item: TimelineItem) -> HistoryImportOrigin? {
        _ = timelineProjectionGeneration
        return historyImportBoundaries[item.id]
    }

    func markdownDisplayBlocks(for item: TimelineItem) -> [MarkdownDisplayBlock]? {
        _ = timelineProjectionGeneration
        return markdownProjections.blocks(for: item)
    }

    func messageLinkCopyActions(for item: TimelineItem) -> [MessageLinkCopyAccessibilityAction] {
        _ = timelineProjectionGeneration
        return markdownProjections.linkCopyActions(for: item)
    }

    func historyOrderKey(forMessageIdHex messageIdHex: String) -> TimelineHistoryOrderKey? {
        orderKeyByMessageId[messageIdHex]
    }

    func record(for messageIdHex: String) -> AppMessageRecordFfi? {
        _ = timelineProjectionGeneration
        guard let stored = messageById[messageIdHex], !isBlockedAuthor(stored.sender) else { return nil }
        return editProjections.displayRecord(for: stored)
    }

    func records(forRowFrameKeys rowFrameKeys: Set<String>) -> [AppMessageRecordFfi] {
        _ = timelineProjectionGeneration
        return rowFrameKeys.compactMap { messageByRowFrameKey[$0] }
    }

    /// The quoted preview for a reply bubble, including MDK's already-resolved
    /// first media reference so rendering it never needs another metadata read.
    func replyPreview(for record: AppMessageRecordFfi) -> ConversationReplyPreview? {
        _ = timelineProjectionGeneration
        guard let targetId = replyTargetId(for: record) else {
            return nil
        }
        let loadedTarget = messageById[targetId]
        let malformedPoll = loadedTarget?.kind == MessageSemantics.kindPoll && pollByMessageId[targetId] == nil
        func pollTitle(_ question: String) -> String {
            malformedPoll ? L10n.string("This poll can’t be displayed.") : MessagePreview.pollTitle(question: question)
        }
        if let preview = replyPreviewsByMessageId[record.messageIdHex] {
            guard !isBlockedAuthor(preview.sender) else { return nil }
            let sourceMessageID = mediaProjections.sourceMessageID(for: preview.messageIdHex)
            // MDK places every thread message (`thread`). A kind 1111 outside
            // a thread is another app's kind unless its loaded tags make it a
            // parentless comment. A deleted target reads as deleted.
            let targetUnsupported = preview.kind == MessageSemantics.kindComment && !preview.deleted
                && preview.thread == nil
                && (loadedTarget.map { MessageSemantics.classify($0) == .unsupportedEvent } ?? true)
            let key = ReplyPreviewDisplayCacheKey(
                messageIdHex: record.messageIdHex,
                targetId: targetId,
                source: .projected(
                    sourceMessageID: sourceMessageID,
                    sender: preview.sender,
                    plaintext: preview.plaintext,
                    kind: preview.kind,
                    tokenBlockCount: preview.contentTokens.blocks.count,
                    tokensTruncated: preview.contentTokens.truncated,
                    mediaJson: preview.mediaJson,
                    media: preview.media,
                    deleted: preview.deleted,
                    deletionSource: preview.deletionSource
                ),
                targetUnsupported: targetUnsupported, targetHasMalformedPoll: malformedPoll
            )
            if let cached = replyPreviewDisplayCache[record.messageIdHex], cached.key == key {
                return cached.value
            }
            let name = resolvedAccountDisplayName(preview.sender)
            let isPoll = !preview.deleted && preview.sticker == nil && preview.kind == MessageSemantics.kindPoll
            let text = replyExcerpt(tokens: preview.contentTokens, isText: !preview.deleted && !targetUnsupported
                && (preview.kind == MessageSemantics.kindChat || preview.kind == MessageSemantics.kindComment)
                && preview.sticker == nil && !RemoteGiphyMedia.isEnvelopeText(preview.plaintext)) {
                if targetUnsupported { return MessagePreview.unsupportedEventLabel }
                if isPoll { return pollTitle(preview.plaintext) }
                return MessagePreview.body(
                    preview,
                    mentionDisplayName: mentionDisplayNameResolver,
                    systemEventNaming: systemEventNaming
                )
            }
            let media = preview.deleted
                ? nil
                : MessageMediaAttachment.displayItems(
                    fromOutcomes: preview.media,
                    ownerId: "reply:\(record.messageIdHex):\(targetId)",
                    messageId: preview.messageIdHex,
                    sourceMessageId: sourceMessageID,
                    resolveMissingSource: true
                ).first
            let value = ConversationReplyPreview(
                name: name, text: text, media: media, isPoll: isPoll, senderAccountIdHex: preview.sender
            )
            replyPreviewDisplayCache[record.messageIdHex] = ReplyPreviewDisplayCacheEntry(key: key, value: value)
            return value
        }
        guard let storedTarget = loadedTarget else {
            guard !isHidden(targetId) else { return nil }
            return ConversationReplyPreview(name: L10n.string("Message"), text: L10n.string("Message unavailable"), media: nil)
        }
        guard !isBlockedAuthor(storedTarget.sender) else { return nil }
        let target = editProjections.displayRecord(for: storedTarget)
        let targetDeleted = deletedProjections.contains(targetId)
        let key = ReplyPreviewDisplayCacheKey(
            messageIdHex: record.messageIdHex,
            targetId: targetId,
            source: .loadedTarget(
                record: MessageTimelineSignature(target),
                sourceMessageID: mediaProjections.sourceMessageID(for: targetId),
                deleted: targetDeleted,
                deletionSource: deletedProjections.source(for: targetId)
            ),
            targetHasMalformedPoll: malformedPoll
        )
        if let cached = replyPreviewDisplayCache[record.messageIdHex], cached.key == key {
            return cached.value
        }
        let name = resolvedAccountDisplayName(target.sender)
        let isPoll = !targetDeleted && target.sticker == nil && target.kind == MessageSemantics.kindPoll
        let text = targetDeleted
            ? MessageDeletionPresentation.text(source: deletedProjections.source(for: targetId))
            : replyExcerpt(tokens: target.contentTokens, isText: (target.kind == MessageSemantics.kindChat
                || (target.kind == MessageSemantics.kindComment && MessageSemantics.classify(target) != .unsupportedEvent))
                && target.sticker == nil && !RemoteGiphyMedia.isEnvelopeText(target.plaintext)) {
                    isPoll ? pollTitle(target.plaintext) : displayBody(of: target)
                }
        let media = targetDeleted
            ? nil
            : mediaProjections.build(
                for: target,
                ownerId: "reply:\(record.messageIdHex):\(targetId)"
            ).first
        let value = ConversationReplyPreview(name: name, text: text, media: media, isPoll: isPoll, senderAccountIdHex: target.sender)
        replyPreviewDisplayCache[record.messageIdHex] = ReplyPreviewDisplayCacheEntry(key: key, value: value)
        return value
    }

    private func replyExcerpt(tokens: MarkdownDocumentFfi, isText: Bool, fallback: () -> String) -> String {
        if isText, let blocks = MarkdownMessageBuilder.build(for: tokens, mentionDisplayName: mentionDisplayNameResolver,
                                                           usesStaticTimestamps: true).blocks {
            for block in blocks {
                let fields = block.textFields(for: .body)
                for field in fields {
                    let excerpt = ConversationReplyPreview.excerpt(field)
                    if !excerpt.isEmpty { return excerpt }
                }
            }
        }
        return ConversationReplyPreview.excerpt(fallback())
    }

    func replyTargetMessageId(for record: AppMessageRecordFfi) -> String? {
        replyTargetId(for: record)
    }

    /// The visible body for a message, projected from the decoded unsigned
    /// Nostr app event's kind/tags/content.
    func displayBody(of record: AppMessageRecordFfi) -> String {
        MessagePreview.body(
            record,
            mentionDisplayName: mentionDisplayNameResolver,
            systemEventNaming: systemEventNaming
        )
    }

    func copyBody(of record: AppMessageRecordFfi) -> String {
        MessagePreview.copyBody(
            record,
            mentionDisplayName: mentionDisplayNameResolver,
            systemEventNaming: systemEventNaming
        )
    }

    func isDeleted(_ messageIdHex: String) -> Bool {
        _ = timelineProjectionGeneration
        return deletedProjections.contains(messageIdHex)
    }

    /// Authors whose rows are withheld because the account blocked them.
    ///
    /// Held only for the lifetime of the open conversation and driven straight
    /// from the live block-list subscription — nothing is persisted, so there
    /// is no second copy of MDK's list to go stale. Filtering happens at the
    /// display layer, not in storage, so unblocking restores the history
    /// immediately without refetching it.
    func isBlockedAuthor(_ sender: String) -> Bool {
        _ = timelineProjectionGeneration
        guard !blockedAuthorIds.isEmpty else { return false }
        return blockedAuthorIds.contains(sender.lowercased())
    }

    @discardableResult
    func setBlockedAuthorIds(_ accountIdHexes: Set<String>) -> Bool {
        let normalized = Set(accountIdHexes.map { $0.lowercased() })
        guard blockedAuthorIds != normalized else { return false }
        blockedAuthorIds = normalized
        rebuildAgentProjections()
        let changed = rebuildTimeline()
        replyPreviewDisplayCache.removeAll()
        noteProjectionChanged()
        return changed
    }

    func hasUnsourcedOwnMessage(_ messageID: String) -> Bool {
        guard let record = preparedRecords[messageID] else { return false }
        return !record.deleted && record.direction == "sent" && record.sourceMessageIdHex == nil
    }

    struct AttachmentVisibility: Equatable {
        var hidden, blocked, deleted: Set<String>
    }

    var attachmentVisibility: AttachmentVisibility {
        AttachmentVisibility(hidden: hiddenMessageIds, blocked: blockedAuthorIds, deleted: deletedProjections.deletedMessageIds)
    }

    func isHidden(_ messageIdHex: String) -> Bool {
        _ = timelineProjectionGeneration
        guard let messageId = Hex.normalized32Bytes(messageIdHex) else { return false }
        return hiddenMessageIds.contains(messageId)
    }

    @discardableResult
    func setHiddenMessageIds(_ messageIds: Set<String>) -> Bool {
        let normalized = Set(messageIds.compactMap { Hex.normalized32Bytes($0) })
        guard hiddenMessageIds != normalized else { return false }
        hiddenMessageIds = normalized
        let changed = rebuildTimeline()
        noteProjectionChanged()
        return changed
    }

    func isEdited(_ messageIdHex: String) -> Bool {
        _ = timelineProjectionGeneration
        guard let record = messageById[messageIdHex] else { return false }
        return editProjections.isEdited(record)
    }

    /// Whether the actions menu should offer "View edit history".
    func hasEditHistory(_ messageIdHex: String) -> Bool {
        _ = timelineProjectionGeneration
        guard let record = messageById[messageIdHex] else { return false }
        return EditHistoryPresentation.shouldOffer(
            editCount: editProjections.preparedEditCount(messageIdHex).map { Int(clamping: $0) }
                ?? editProjections.editRecords(for: record).count,
            isDeleted: deletedProjections.contains(messageIdHex)
        )
    }

    /// Edit-history rows for a message, newest-first. The stored base record
    /// keeps the original body; its durable edits supply the later versions.
    func editHistory(for messageIdHex: String) -> [EditHistoryPresentation.Row] {
        _ = timelineProjectionGeneration
        guard let record = messageById[messageIdHex] else { return [] }
        return EditHistoryPresentation.rows(
            original: record,
            edits: editProjections.editRecords(for: record),
            mentionDisplayName: mentionDisplayNameResolver
        )
    }

    /// Attachments for the row's media grid. Attachments drawn inline as
    /// custom emoji are excluded so they never render twice.
    func mediaItems(for item: TimelineItem, customEmoji: CustomEmojiRowResolution? = nil) -> [MessageMediaAttachment] {
        _ = timelineProjectionGeneration
        let items = mediaProjections.items(for: item)
        guard !items.isEmpty else { return items }
        let emoji = customEmoji ?? self.customEmoji(for: item)
        guard !emoji.isEmpty else { return items }
        let inlineIDs = Set(emoji.inline.values.map(\.id))
        return items.filter { !inlineIDs.contains($0.id) }
    }

    func mediaItems(for record: AppMessageRecordFfi) -> [MessageMediaAttachment] {
        _ = timelineProjectionGeneration
        return mediaProjections.items(for: record, ownerId: record.messageIdHex)
    }

    /// Inline custom emoji for a row: tag-matched candidates, and built-ins
    /// the row does not define, whose shortcode occurs in the text the bubble
    /// displays (prepared markdown blocks, or the plain-text fallback). Cached
    /// per projection generation.
    func customEmoji(for item: TimelineItem) -> CustomEmojiRowResolution {
        _ = timelineProjectionGeneration
        guard case .message(let record, _) = item.kind else { return .empty }
        let candidates = mediaProjections.customEmojiCandidates(for: item)
        if customEmojiCacheGeneration != timelineProjectionGeneration {
            customEmojiCache.removeAll()
            customEmojiCacheGeneration = timelineProjectionGeneration
        }
        if let cached = customEmojiCache[item.id], cached.candidates == candidates {
            return cached.resolution
        }
        let blocks = markdownProjections.blocks(for: item)
        let runs: [String]
        if let blocks {
            if candidates.isEmpty, !CustomEmojiDisplayText.containsColon(in: blocks) {
                customEmojiCache[item.id] = CustomEmojiCacheEntry(candidates: candidates, resolution: .empty)
                return .empty
            }
            runs = CustomEmojiDisplayText.runs(in: blocks)
        } else {
            let body = displayBody(of: record)
            if candidates.isEmpty, !body.contains(":") {
                customEmojiCache[item.id] = CustomEmojiCacheEntry(candidates: candidates, resolution: .empty)
                return .empty
            }
            runs = [ContentSanitizer.messageBody(body)]
        }
        let resolution = CustomEmojiResolver.claim(candidates, attachments: mediaProjections.items(for: item),
                                                   displayedRuns: runs, builtins: CustomEmojiBuiltins.shortcodes)
        customEmojiCache[item.id] = CustomEmojiCacheEntry(candidates: candidates, resolution: resolution)
        return resolution
    }

    /// Inline custom emoji held by the loaded message rows, for the catalog.
    var customEmojiCatalogEntries: [CustomEmojiCatalogEntry] {
        timeline.flatMap { item -> [CustomEmojiCatalogEntry] in
            guard case .message(let record, _) = item.kind else { return [] }
            let resolution = customEmoji(for: item)
            guard !resolution.isEmpty else { return [] }
            return CustomEmojiCatalog.messageEntries(messageIdHex: record.messageIdHex, resolution: resolution)
        }
    }

    func groupSystemDisplayText(for record: AppMessageRecordFfi) -> String? {
        _ = timelineProjectionGeneration
        if preparedOrder != nil {
            guard let event = groupSystemByMessageId[record.messageIdHex] else { return nil }
            return GroupSystemEventPresentation.displayText(
                projected: event, sender: record.sender, currentAccountIdHex: myAccountId,
                displayName: { self.resolvedAccountDisplayName($0) }
            )
        }
        let key = GroupSystemDisplayCacheKey(
            record: MessageTimelineSignature(record),
            profileGeneration: appState?.profileRefreshGeneration ?? 0
        )
        if let cached = groupSystemDisplayCache[record.messageIdHex], cached.key == key {
            return cached.text
        }
        let text = projectionBuilders.groupSystemText(
            record,
            groupSystemByMessageId[record.messageIdHex],
            myAccountId,
            { self.resolvedAccountDisplayName($0) }
        )
        groupSystemDisplayCache[record.messageIdHex] = GroupSystemDisplayCacheEntry(key: key, text: text)
        return text
    }

    func agentEventDisplay(for item: TimelineItem) -> AgentEventPresentation.Display? {
        _ = timelineProjectionGeneration
        // Structured agent items (MarmotKit 0.20+ `agentItem`) render via `AgentItemRow`,
        // not the legacy JSON `AgentEventRow`; deleted items render as tombstones.
        if case .message(let record, _) = item.kind,
           deletedProjections.contains(record.messageIdHex)
            || agentItemProjectionByMessageId[record.messageIdHex] != nil {
            return nil
        }
        guard var display = agentEventProjections.display(for: item) else { return nil }
        if display.reportsWorkInProgress, answeredActivityRows.contains(item.id) {
            display.iconName = AgentEventPresentation.completedIcon
            display.secondaryText = L10n.string("Done")
            display.reportsWorkInProgress = false
        } else if display.reportsWorkInProgress, hasMoreAfter {
            // An answer may be in a newer page. Show the historical update
            // without presenting it as work that is still running.
            display.reportsWorkInProgress = false
            display.secondaryText = nil
        }
        return display
    }

    func agentItemProjection(forMessageId messageIdHex: String) -> AgentItemProjection? {
        _ = timelineProjectionGeneration
        guard !deletedProjections.contains(messageIdHex) else { return nil }
        return agentItemProjectionByMessageId[messageIdHex]
    }

    func allAgentItemProjections() -> [AgentItemProjection] {
        _ = timelineProjectionGeneration
        return agentItemProjectionByMessageId.values.filter { !deletedProjections.contains($0.messageIdHex) }
    }

    func subagentThreadSummary(forTaskMessageId taskMessageIdHex: String) -> AgentSubagentThreadSummary? {
        _ = timelineProjectionGeneration
        guard !deletedProjections.contains(taskMessageIdHex) else { return nil }
        return subagentThreadIndex.summariesByTaskMessageId[taskMessageIdHex]
    }

    /// Ordered timeline rows belonging to one subagent's thread view.
    func subagentThreadItems(forTaskMessageId taskMessageIdHex: String) -> [TimelineItem] {
        _ = timelineProjectionGeneration
        guard !deletedProjections.contains(taskMessageIdHex),
              let summary = subagentThreadIndex.summariesByTaskMessageId[taskMessageIdHex] else { return [] }
        return summary.directChildMessageIds.compactMap { messageId in
            guard let record = messageById[messageId], !isBlockedAuthor(record.sender) else { return nil }
            if let normalized = Hex.normalized32Bytes(record.messageIdHex), hiddenMessageIds.contains(normalized) {
                return nil
            }
            let displayed = record.kind == MessageSemantics.kindAgentActivity
                ? record
                : editProjections.displayRecord(for: record)
            let item = TimelineItem.message(displayed, status: messageStatusById[messageId])
            return TimelineItem(id: displayID(for: messageId), kind: item.kind, timestamp: item.timestamp)
        }
    }

    /// Durable subagent-thread and suppressed agent records (sessions, non-failed
    /// turns, liveness heartbeats) withheld from the main `timeline`, excluding
    /// blocked authors and locally hidden messages, so reading to the tail of the
    /// main chat can still advance the read watermark.
    func hiddenSubagentWatermarkCandidates() -> [AppMessageRecordFfi] {
        let hiddenIds = subagentThreadIndex.hiddenFromMainTimeline
            .union(agentTranscriptFilter.hiddenFromMainTimeline)
        return hiddenIds.compactMap { messageId in
            guard let record = messageById[messageId],
                  !isBlockedAuthor(record.sender),
                  !isHidden(record.messageIdHex)
            else { return nil }
            return record
        }
    }

    var offWindowAgentAccountIds: Set<String> {
        var ids = Set(retainedAgentSessionsByAgent.keys)
        ids.formUnion(retainedAgentLivenessByAgent.keys)
        return ids
    }

    func agentChatParticipants(
        pendingRequests: [AgentInteractionStore.PendingRequest],
        isTwoPersonChat: Bool
    ) -> [AgentChatParticipant] {
        _ = timelineProjectionGeneration
        return AgentChatStateProjection.build(
            orderedMessageIds: canonicalMessageOrder(),
            agentItemsByMessageId: agentItemProjectionByMessageId,
            messageById: messageById,
            subagentThreadIndex: subagentThreadIndex,
            retainedSessionsByAgent: retainedAgentSessionsByAgent,
            retainedLivenessByAgent: retainedAgentLivenessByAgent,
            pendingRequests: pendingRequests,
            isTwoPersonChat: isTwoPersonChat,
            deletedMessageIds: deletedProjections.deletedMessageIds.union(deletedRetainedAgentItemIds),
            blockedSenders: blockedAuthorIds
        )
    }

    @discardableResult
    func applyHydratedAgentRecords(_ records: [TimelineMessageRecordFfi]) -> Bool {
        var changed = false
        var settledChanged = false
        for record in records {
            guard !deletedRetainedAgentItemIds.contains(record.messageIdHex),
                  !deletedProjections.contains(record.messageIdHex)
            else { continue }
            let result = retainAgentState(from: record, parsedProjection: nil)
            changed = result.stateChanged || changed
            settledChanged = result.settledChanged || settledChanged
        }
        if settledChanged {
            settledAgentEvents.formUnion(retainedSettledAgentEvents)
        }
        if changed || settledChanged {
            noteProjectionChanged()
        }
        return changed || settledChanged
    }

    /// Incorporates live MDK-folded projection updates (including edits/deletions for
    /// long-lived `session` and liveness `notice(kind: "status")` items whose first
    /// event has scrolled outside the active conversation window).
    @discardableResult
    func observeOffWindowAgentProjectionUpdate(_ update: TimelineProjectionUpdateFfi) -> Bool {
        var changed = false
        var settledChanged = false
        if !update.changes.isEmpty {
            for change in update.changes {
                switch change {
                case .upsert(_, let record):
                    let result = retainAgentState(from: record, parsedProjection: nil)
                    changed = result.stateChanged || changed
                    settledChanged = result.settledChanged || settledChanged
                case .remove(let messageIdHex, let reason):
                    if reason != .noLongerMatchesQuery {
                        changed = evictRetainedAgentItem(messageIdHex: messageIdHex) || changed
                    }
                }
            }
        } else {
            for record in update.messages {
                let result = retainAgentState(from: record, parsedProjection: nil)
                changed = result.stateChanged || changed
                settledChanged = result.settledChanged || settledChanged
            }
        }
        if settledChanged {
            settledAgentEvents.formUnion(retainedSettledAgentEvents)
        }
        if changed || settledChanged {
            noteProjectionChanged()
        }
        return changed || settledChanged
    }

    @discardableResult
    private func retainAgentState(
        from record: TimelineMessageRecordFfi,
        parsedProjection: AgentItemProjection?
    ) -> (stateChanged: Bool, settledChanged: Bool) {
        if record.deleted || record.invalidationStatus != nil {
            let evicted = evictRetainedAgentItem(messageIdHex: record.messageIdHex)
            return (evicted, false)
        }
        guard !deletedRetainedAgentItemIds.contains(record.messageIdHex) else {
            return (false, false)
        }
        var settledChanged = false
        if record.kind == MessageSemantics.kindChat || record.kind == MessageSemantics.kindComment {
            for eventId in MessageSemantics.agentSettlesEventIds(in: record.tags) {
                if retainedSettledAgentEvents.insert(AgentSettledEventKey(
                    agentPubkeyHex: record.sender,
                    requestEventIdHex: eventId
                )).inserted {
                    settledChanged = true
                }
            }
        }
        guard let agentItem = record.agentItem else {
            return (false, settledChanged)
        }
        for eventId in agentItem.settles {
            if retainedSettledAgentEvents.insert(AgentSettledEventKey(
                agentPubkeyHex: record.sender,
                requestEventIdHex: eventId
            )).inserted {
                settledChanged = true
            }
        }
        let parsed = parsedProjection ?? AgentItemProjection.parse(
            messageIdHex: record.messageIdHex,
            sender: record.sender,
            item: agentItem,
            firstEventMissing: record.agentItemFirstEventMissing,
            thread: record.thread,
            plaintext: record.plaintext,
            tags: record.tags
        )
        let senderKey = parsed.sender.lowercased()
        let tracked = AgentTrackedItem(
            projection: parsed,
            firstTimelineAt: record.timelineAt,
            firstSeq: parsed.item.seq
        )
        var stateChanged = false
        if case .session = parsed.body {
            let merged = retainedAgentSessionsByAgent[senderKey].map { AgentTrackedItem.pickNewer($0, tracked) } ?? tracked
            if retainedAgentSessionsByAgent[senderKey] != merged {
                retainedAgentSessionsByAgent[senderKey] = merged
                stateChanged = true
            }
        } else if parsed.isLivenessStatusNotice {
            let merged = retainedAgentLivenessByAgent[senderKey].map { AgentTrackedItem.pickNewer($0, tracked) } ?? tracked
            if retainedAgentLivenessByAgent[senderKey] != merged {
                retainedAgentLivenessByAgent[senderKey] = merged
                stateChanged = true
            }
        }
        return (stateChanged, settledChanged)
    }

    @discardableResult
    private func evictRetainedAgentItem(messageIdHex: String) -> Bool {
        guard !messageIdHex.isEmpty else { return false }
        deletedRetainedAgentItemIds.insert(messageIdHex)
        let deleted = deletedProjections.deletedMessageIds.union(deletedRetainedAgentItemIds)
        var removed = false
        let evictedSessionAgents = retainedAgentSessionsByAgent
            .filter { $0.value.messageIdHex == messageIdHex }
            .map(\.key)
        for agentKey in evictedSessionAgents {
            retainedAgentSessionsByAgent.removeValue(forKey: agentKey)
            removed = true
            if let fallback = newestInWindowTrackedItem(forAgentKey: agentKey, slot: .session, excluding: deleted) {
                retainedAgentSessionsByAgent[agentKey] = fallback
            }
        }
        let evictedLivenessAgents = retainedAgentLivenessByAgent
            .filter { $0.value.messageIdHex == messageIdHex }
            .map(\.key)
        for agentKey in evictedLivenessAgents {
            retainedAgentLivenessByAgent.removeValue(forKey: agentKey)
            removed = true
            if let fallback = newestInWindowTrackedItem(forAgentKey: agentKey, slot: .liveness, excluding: deleted) {
                retainedAgentLivenessByAgent[agentKey] = fallback
            }
        }
        return removed
    }

    private func newestInWindowTrackedItem(
        forAgentKey agentKey: String,
        slot: AgentOffWindowHydration.Slot,
        excluding deleted: Set<String>
    ) -> AgentTrackedItem? {
        var best: AgentTrackedItem?
        for (id, projection) in agentItemProjectionByMessageId {
            guard !deleted.contains(id),
                  projection.sender.lowercased() == agentKey
            else { continue }
            switch slot {
            case .session:
                guard case .session = projection.body else { continue }
            case .liveness:
                guard projection.isLivenessStatusNotice else { continue }
            }
            let candidate = AgentTrackedItem(
                projection: projection,
                firstTimelineAt: messageById[id]?.recordedAt ?? 0,
                firstSeq: projection.item.seq
            )
            best = best.map { AgentTrackedItem.pickNewer($0, candidate) } ?? candidate
        }
        return best
    }

    func consumeSettledWaitingNotificationIds() -> Set<String> {
        let ids = pendingSettledWaitingNotificationIds
        pendingSettledWaitingNotificationIds.removeAll()
        return ids
    }

    private func canonicalMessageOrder() -> [String] {
        if let preparedOrder {
            return preparedOrder
        }
        return messageById.values
            .sorted { lhs, rhs in
                let lts = TimelineItem.sortTimestamp(for: lhs)
                let rts = TimelineItem.sortTimestamp(for: rhs)
                return lts == rts ? lhs.messageIdHex < rhs.messageIdHex : lts < rts
            }
            .map(\.messageIdHex)
    }

    /// Latest `session` item per agent in this chat, newest last.
    /// Reads from `retainedAgentSessionsByAgent`, which folds every in-window,
    /// hydrated, and live off-window session via `AgentTrackedItem.pickNewer`.
    func latestAgentSessions() -> [AgentItemProjection] {
        guard hasAgentContent else { return [] }
        _ = timelineProjectionGeneration
        let deleted = deletedProjections.deletedMessageIds.union(deletedRetainedAgentItemIds)
        return retainedAgentSessionsByAgent.values
            .filter { !isBlockedAuthor($0.sender) && !deleted.contains($0.messageIdHex) }
            .sorted { lhs, rhs in
                if lhs.firstTimelineAt != rhs.firstTimelineAt { return lhs.firstTimelineAt < rhs.firstTimelineAt }
                if lhs.firstSeq != rhs.firstSeq { return lhs.firstSeq < rhs.firstSeq }
                return lhs.messageIdHex < rhs.messageIdHex
            }
            .map(\.projection)
    }

    /// Latest liveness `notice(kind: "status")` item per agent (D-199), read from
    /// `retainedAgentLivenessByAgent` with block and deletion filtering applied.
    func latestAgentLivenessByAgent() -> [String: AgentItemProjection] {
        _ = timelineProjectionGeneration
        let deleted = deletedProjections.deletedMessageIds.union(deletedRetainedAgentItemIds)
        var result: [String: AgentItemProjection] = [:]
        for tracked in retainedAgentLivenessByAgent.values {
            guard !isBlockedAuthor(tracked.sender), !deleted.contains(tracked.messageIdHex) else { continue }
            result[tracked.sender] = tracked.projection
        }
        return result
    }

    // MARK: - Page application (driven by the view model's IO)

    func applyTimelinePage(_ page: TimelinePageFfi, placement: ConversationViewModel.TimelinePagePlacement) {
        claimProjectedLocalSends(in: page.messages)
        switch placement {
        case .window:
            applyTimelineWindowPage(page)
        case .tailRefresh:
            applyTimelineTailRefreshPage(page)
        }
    }

    func applyTimelineSubscriptionUpdate(_ update: TimelineSubscriptionUpdateFfi) {
        switch update {
        case .page(let page):
            applyTimelinePage(page, placement: .window)
        case .projection(let runtimeUpdate):
            applyTimelineProjectionUpdate(runtimeUpdate)
        }
    }

    func applyConversationWindowPage(_ page: TimelinePageFfi) {
        let order = page.messages.map(\.messageIdHex)
        let previousOrder = preparedOrder
        if previousOrder == nil, messageById.isEmpty, preparedRecords.isEmpty, orderKeyByMessageId.isEmpty {
            preparedRecords.reserveCapacity(order.count)
            messageById.reserveCapacity(order.count)
            orderKeyByMessageId.reserveCapacity(order.count)
        }
        let orderChanged = previousOrder != order
        preparedOrder = order
        let incoming = Set(order)
        var changed = false
        var targets: Set<String> = []
        for id in Array(messageById.keys) where !incoming.contains(id) && !confirmedPendingTimelineRecordIds.contains(id) {
            changed = removeTimelineRecord(messageIdHex: id, updateTimeline: false) || changed
            preparedRecords[id] = nil
            let evictedRowID = displayID(for: id)
            localSendOrder.removeValue(forKey: evictedRowID)
            localSendPhases.removeValue(forKey: evictedRowID)
            // The send reached MDK; the bounded window simply no longer holds
            // its row, so the optimistic copy goes with it rather than
            // reappearing as an unclaimed bubble.
            if localSendCorrelations[evictedRowID]?.claimedMessageId == id {
                transientTimelineItems[evictedRowID] = nil
                mediaProjections.removePending(forRowId: evictedRowID)
                changed = removeTimelineItem(id: evictedRowID) || changed
            }
            releaseLocalSendCorrelation(rowID: evictedRowID, clearDisplayID: false)
            displayIDByMessageID[id] = nil
            targets.insert(id)
        }
        claimProjectedLocalSends(in: page.messages)
        let changedRecords = page.messages.filter { preparedRecords[$0.messageIdHex] != $0 }
        let isNewTail = order.last.map { preparedRecords[$0] == nil } ?? false
        for record in changedRecords {
            preparedRecords[record.messageIdHex] = record
            changed = applyTimelineRecord(record, claimLocalSends: false) || changed
            targets.insert(record.messageIdHex)
        }
        if hasMoreBefore != page.hasMoreBefore { hasMoreBefore = page.hasMoreBefore }
        if hasMoreAfter != page.hasMoreAfter { hasMoreAfter = page.hasMoreAfter }
        if changed || orderChanged {
            let appendedID: String?
            if isNewTail, let previousOrder, order.count == previousOrder.count + 1,
               incoming.count == order.count, order.dropLast().elementsEqual(previousOrder),
               changedRecords.count == 1, let last = changedRecords.first,
               last.messageIdHex == order.last, last.kind == MessageSemantics.kindChat,
               last.agentItem == nil, !last.deleted, last.invalidationStatus == nil,
               targets.count == 1 {
                appendedID = last.messageIdHex
            } else {
                appendedID = nil
            }
            rebuildProjectedState(projectionChanged: changed, changedReactionTargets: targets, appendedID: appendedID)
        }
        if isLoading { isLoading = false }
    }

    /// The newest message of a page that isn't loaded, if this chat would show any.
    func newestVisibleRecord(in page: TimelinePageFfi) -> TimelineMessageRecordFfi? {
        let preview = TimelineStore(
            appState: appState, groupIdHex: groupIdHex, hiddenMessageIds: hiddenMessageIds,
            timings: TimelineStoreTimings(begin: { nil }, record: { _, _ in }))
        preview.blockedAuthorIds = blockedAuthorIds
        preview.applyConversationWindowPage(page)
        return page.messages.last { preview.timelineIndex(forMessageIdHex: $0.messageIdHex) != nil }
    }

    private func applyTimelineWindowPage(_ page: TimelinePageFfi, completeReplacement: Bool = false) {
        let timing = timings.begin()
        defer { timings.record(.timelineWindow, timing) }

        var projectionChanged = false
        var changedReactionTargets: Set<String> = []
        let shouldEvictAbsentRecords = completeReplacement || shouldEvictAbsentTimelineRecords(from: page)
        let canUpdateTimelineIncrementally = !shouldEvictAbsentRecords
        // Appending a multi-record page one row at a time re-sorts the whole
        // window per record; consolidate into a single rebuild for a batch.
        let consolidateTimelineRebuild = canUpdateTimelineIncrementally && page.messages.count > 1
        let perRecordTimelineUpdate = canUpdateTimelineIncrementally && !consolidateTimelineRebuild
        if shouldEvictAbsentRecords {
            let incomingMessageIds = Set(page.messages.map(\.messageIdHex).filter { !$0.isEmpty })
            for messageId in Array(messageById.keys) where !incomingMessageIds.contains(messageId) {
                if confirmedPendingTimelineRecordIds.contains(messageId) {
                    continue
                }
                projectionChanged = removeTimelineRecord(
                    messageIdHex: messageId,
                    updateTimeline: false
                ) || projectionChanged
            }
        }
        for record in page.messages {
            if !shouldEvictAbsentRecords {
                collectReactionTargets(
                    affectedBy: ConversationViewModel.appMessageRecord(from: record),
                    into: &changedReactionTargets
                )
            }
            projectionChanged = applyTimelineRecord(
                record,
                updateTimeline: perRecordTimelineUpdate,
                claimLocalSends: false
            ) || projectionChanged
        }
        if hasMoreBefore != page.hasMoreBefore { hasMoreBefore = page.hasMoreBefore }
        if hasMoreAfter != page.hasMoreAfter { hasMoreAfter = page.hasMoreAfter }
        rebuildProjectedState(
            rebuildTimeline: !canUpdateTimelineIncrementally || consolidateTimelineRebuild,
            projectionChanged: projectionChanged,
            changedReactionTargets: shouldEvictAbsentRecords ? nil : changedReactionTargets
        )
        if isLoading { isLoading = false }
    }

    private func applyTimelineProjectionUpdate(_ runtimeUpdate: RuntimeProjectionUpdateFfi) {
        let update = runtimeUpdate.update
        guard update.groupIdHex == groupIdHex else { return }

        let timing = timings.begin()
        defer { timings.record(.timelineDelta, timing) }

        var projectionChanged = false
        var changedReactionTargets: Set<String> = []
        // `changes` is authoritative for live deltas; the snapshot is still a bounded window.
        // A multi-change batch (e.g. relay catch-up) re-sorts the whole loaded
        // window once per record on the per-record path; instead defer to one
        // consolidated rebuild, which yields the same order in O((n+m) log n).
        let consolidateTimelineRebuild = update.changes.count > 1
        for change in update.changes {
            switch change {
            case .upsert(let trigger, let record):
                let appRecord = ConversationViewModel.appMessageRecord(from: record)
                if trigger == .newMessage, appRecord.direction == "received", MessageSemantics.isChatActivity(appRecord),
                   !appRecord.messageIdHex.isEmpty, messageById[appRecord.messageIdHex] == nil {
                    beginMessageVisibility(rowID: "msg:\(appRecord.messageIdHex)", operation: .inboundMessageVisible)
                }
                if !appRecord.messageIdHex.isEmpty {
                    changedReactionTargets.insert(appRecord.messageIdHex)
                }
                if case .reaction(let target) = MessageSemantics.classify(appRecord), !target.isEmpty {
                    changedReactionTargets.insert(target)
                }
                projectionChanged = applyTimelineRecord(
                    record,
                    updateTimeline: !consolidateTimelineRebuild,
                    trigger: trigger
                ) || projectionChanged
            case .remove(let messageIdHex, _):
                if !messageIdHex.isEmpty {
                    changedReactionTargets.insert(messageIdHex)
                }
                if let existing = messageById[messageIdHex],
                   case .reaction(let target) = MessageSemantics.classify(existing),
                   !target.isEmpty {
                    changedReactionTargets.insert(target)
                }
                projectionChanged = removeTimelineRecord(
                    messageIdHex: messageIdHex,
                    updateTimeline: !consolidateTimelineRebuild
                ) || projectionChanged
            }
        }
        rebuildProjectedState(
            rebuildTimeline: consolidateTimelineRebuild,
            projectionChanged: projectionChanged,
            changedReactionTargets: changedReactionTargets
        )
        if isLoading { isLoading = false }
    }

    private func shouldEvictAbsentTimelineRecords(from page: TimelinePageFfi) -> Bool {
        (!page.hasMoreBefore && !page.hasMoreAfter)
            || hasMoreBefore != page.hasMoreBefore
            || hasMoreAfter != page.hasMoreAfter
    }

    private func applyTimelineTailRefreshPage(_ page: TimelinePageFfi) {
        let timing = timings.begin()
        defer { timings.record(.timelineTail, timing) }

        let existingMessageIds = Set(messageById.keys)
        let records = hasMoreAfter
            ? page.messages.filter { existingMessageIds.contains($0.messageIdHex) }
            : page.messages
        var projectionChanged = false
        var changedReactionTargets: Set<String> = []
        for record in records {
            collectReactionTargets(affectedBy: ConversationViewModel.appMessageRecord(from: record), into: &changedReactionTargets)
            projectionChanged = applyTimelineRecord(record, updateTimeline: true, claimLocalSends: false) || projectionChanged
        }
        if !hasMoreAfter {
            // A tail refresh only re-reads the newest rows, so its page always
            // reports more history exists; never widen a backward edge the user
            // already exhausted, or it re-arms a redundant "load older" fetch.
            let nextHasMoreBefore = hasMoreBefore && page.hasMoreBefore
            if hasMoreBefore != nextHasMoreBefore { hasMoreBefore = nextHasMoreBefore }
        }
        let nextHasMoreAfter = ConversationPaginationPolicy.forwardEdgeAfterTailRefresh(
            currentHasMoreAfter: hasMoreAfter,
            pageHasMoreAfter: page.hasMoreAfter,
            droppedNewerRecords: records.count != page.messages.count
        )
        if hasMoreAfter != nextHasMoreAfter { hasMoreAfter = nextHasMoreAfter }
        rebuildProjectedState(
            rebuildTimeline: false,
            projectionChanged: projectionChanged,
            changedReactionTargets: changedReactionTargets
        )
    }

    // MARK: - Record ingest

    @discardableResult
    func applyTimelineRecord(
        _ record: TimelineMessageRecordFfi,
        updateTimeline: Bool = false,
        trigger: TimelineUpdateTriggerFfi? = nil,
        claimLocalSends: Bool = true
    ) -> Bool {
        if claimLocalSends {
            claimProjectedLocalSends(in: [record])
        }
        var projectionChanged = false
        let appRecord = ConversationViewModel.appMessageRecord(from: record)
        if !record.messageIdHex.isEmpty {
            let origin = HistoryImportOrigin(importedFrom: record.importedFrom, provenance: record.historyImportProvenance)
            let previous = historyImportOrigins[record.messageIdHex]
            historyImportOrigins[record.messageIdHex] = origin
            // A row already shown can change origin without changing its
            // signature, so move the divider here rather than on the next rebuild.
            if previous != origin, timelineIndexByMessageId[record.messageIdHex] != nil {
                rebuildHistoryImportBoundariesAndInvalidateClusters()
            }
        }
        guard !appRecord.messageIdHex.isEmpty else { return false }
        if record.hasReports {
            if !reportedMessageIDs.contains(record.messageIdHex) {
                reportedMessageIDs.insert(record.messageIdHex)
            }
        } else if reportedMessageIDs.contains(record.messageIdHex) {
            reportedMessageIDs.remove(record.messageIdHex)
        }
        if appRecord.direction == "sent" {
            nextDurableRowProjectionRevision &+= 1
            durableRowProjectionRevisionById[appRecord.messageIdHex] = nextDurableRowProjectionRevision
        }
        if preparedOrder != nil {
            editProjections.setPreparedRecord(appRecord, edit: record.edit,
                deleted: record.deleted || record.invalidationStatus != nil)
        }
        let affectedEditTargets = editProjections.setRecord(
            appRecord,
            invalidated: record.invalidationStatus != nil,
            deleted: record.deleted
        )

        projectionChanged = true
        replyPreviewDisplayCache[appRecord.messageIdHex] = nil
        groupSystemDisplayCache[appRecord.messageIdHex] = nil
        groupSystemByMessageId[appRecord.messageIdHex] = record.groupSystem
        threadRefByMessageId[appRecord.messageIdHex] = record.thread
        if let agentItem = record.agentItem {
            let previous = agentItemProjectionByMessageId[appRecord.messageIdHex]
            let parsed = AgentItemProjection.parse(
                messageIdHex: appRecord.messageIdHex,
                sender: appRecord.sender,
                item: agentItem,
                firstEventMissing: record.agentItemFirstEventMissing,
                thread: record.thread,
                plaintext: record.plaintext,
                tags: record.tags
            )
            agentItemProjectionByMessageId[appRecord.messageIdHex] = parsed
            _ = retainAgentState(from: record, parsedProjection: parsed)
            if parsed.isWaitingInteraction {
                observedWaitingAgentItemIds.insert(appRecord.messageIdHex)
            } else if previous?.isWaitingInteraction == true || observedWaitingAgentItemIds.contains(appRecord.messageIdHex) {
                observedWaitingAgentItemIds.remove(appRecord.messageIdHex)
                pendingSettledWaitingNotificationIds.insert(appRecord.messageIdHex)
            }
        } else {
            agentItemProjectionByMessageId[appRecord.messageIdHex] = nil
            if record.deleted || record.invalidationStatus != nil {
                _ = evictRetainedAgentItem(messageIdHex: appRecord.messageIdHex)
            }
        }
        pollByMessageId[appRecord.messageIdHex] = record.poll
        if record.kind == MessageSemantics.kindPoll {
            notePollRowReprojection(record, messageIdHex: appRecord.messageIdHex, live: trigger != nil)
        }
        let awaitsDelivery = Self.ownSendAwaitsDelivery(record)
        unsettledClientTokenByMessageId[appRecord.messageIdHex] = awaitsDelivery ? record.clientToken : nil
        if let pending = pendingPollSelections[appRecord.messageIdHex],
           let poll = record.poll, Set(poll.localSelection) == Set(pending) {
            pendingPollSelections[appRecord.messageIdHex] = nil
        }
        let previousReplyTarget = updateTimeline ? messageById[appRecord.messageIdHex].flatMap(replyTargetId(for:)) : nil
        messageById[appRecord.messageIdHex] = appRecord
        updateAgentSettles(for: appRecord)
        orderKeyByMessageId[appRecord.messageIdHex] = TimelineHistoryOrderKey(record)
        tailWatermarkCandidateCache = nil
        // `sourceMessageIdHex` is the durable delivery marker. A nil-source
        // projection means committed but unresolved, except while a successful
        // send result is waiting for its sourced upsert to catch up.
        if awaitsDelivery {
            if publishedOutgoingMessageIdsAwaitingProjection.contains(appRecord.messageIdHex) {
                undeliveredOwnMessageIds.remove(appRecord.messageIdHex)
            } else {
                undeliveredOwnMessageIds.insert(appRecord.messageIdHex)
            }
        } else {
            undeliveredOwnMessageIds.remove(appRecord.messageIdHex)
            publishedOutgoingMessageIdsAwaitingProjection.remove(appRecord.messageIdHex)
        }
        recordLocalSendProjectionTiming(messageID: appRecord.messageIdHex)
        if let rowID = claimedRowID(forMessageID: appRecord.messageIdHex) {
            transientTimelineItems[rowID] = nil
            mediaProjections.removePending(forRowId: rowID)
        }
        let replacedConfirmedPendingRow = confirmedPendingTimelineRecordIds.remove(appRecord.messageIdHex) != nil
        replyProjectionKnownMessageIds.insert(appRecord.messageIdHex)
        if let projectedReplyTarget = record.replyToMessageIdHex, !projectedReplyTarget.isEmpty {
            replyTargetByMessageId[appRecord.messageIdHex] = projectedReplyTarget
        } else {
            // Keep the "known nil" mirror explicit by clearing any previous target
            // for this row; guarded readers then suppress legacy tag fallback.
            replyTargetByMessageId[appRecord.messageIdHex] = nil
        }
        replyPreviewsByMessageId[appRecord.messageIdHex] = record.replyPreview
        // Media now arrives resolved on the row (Marmot resolves imeta + epoch);
        // mirror it instead of re-classifying tags or a separate listMedia pass.
        mediaProjections.setOutcomes(record.media, forMessageId: appRecord.messageIdHex,
            sourceMessageId: record.sourceMessageIdHex)
        if replacedConfirmedPendingRow {
            // `confirmSent` keeps the freshly-picked bytes attached to the real
            // row until Marmot mirrors its authoritative record. At that point
            // the bounded decrypted-media cache owns the bytes and the pending
            // projection must be released so it cannot mask canonical metadata
            // for the lifetime of the conversation.
            mediaProjections.removePending(forRowId: displayID(for: appRecord.messageIdHex))
        }
        reactionProjections.setSummary(record.reactions, forMessageId: appRecord.messageIdHex)
        if preparedOrder == nil {
            reactionProjections.pruneConfirmedOptimistic(
                target: appRecord.messageIdHex,
                summary: record.reactions,
                me: myAccountId ?? ""
            )
        }
        deletedProjections.setProjected(deleted: record.deleted, source: record.deletionSource, forMessageId: record.messageIdHex)
        let reconciledStatus = preparedOrder == nil ? reconcilePendingOutgoingMessage(
            with: appRecord,
            replyTargetId: record.replyToMessageIdHex
        ) : nil
        projectionChanged = (reconciledStatus != nil) || projectionChanged
        messageStatusById[appRecord.messageIdHex] = durableRowStatus(
            for: appRecord,
            invalidated: record.invalidationStatus != nil
        )

        if updateTimeline {
            if rebuildAgentProjections() {
                projectionChanged = rebuildTimeline() || projectionChanged
            } else if let item = visibleTimelineItem(
                for: appRecord,
                status: messageStatusById[appRecord.messageIdHex]
            ) {
                let replyTargetChanged = previousReplyTarget != replyTargetId(for: appRecord)
                projectionChanged = upsertTimelineItem(item, replyTargetChanged: replyTargetChanged) || projectionChanged
            } else {
                projectionChanged = removeTimelineItem(id: displayID(for: appRecord.messageIdHex)) || projectionChanged
            }
            for targetMessageIdHex in affectedEditTargets where targetMessageIdHex != appRecord.messageIdHex {
                if let targetItem = visibleTimelineItem(forMessageId: targetMessageIdHex) {
                    projectionChanged = upsertTimelineItem(targetItem) || projectionChanged
                }
            }
        }
        return projectionChanged
    }

    @discardableResult
    func removeTimelineRecord(messageIdHex: String, updateTimeline: Bool = true) -> Bool {
        if reportedMessageIDs.contains(messageIdHex) {
            reportedMessageIDs.remove(messageIdHex)
        }
        historyImportOrigins[messageIdHex] = nil
        let existed = messageById[messageIdHex] != nil
        let affectedEditTargets = editProjections.removeRecord(messageIdHex: messageIdHex)
        messageById[messageIdHex] = nil
        agentSettlesByMessageId[messageIdHex] = nil
        orderKeyByMessageId[messageIdHex] = nil
        tailWatermarkCandidateCache = nil
        messageStatusById[messageIdHex] = nil
        durableRowProjectionRevisionById[messageIdHex] = nil
        undeliveredOwnMessageIds.remove(messageIdHex)
        publishedOutgoingMessageIdsAwaitingProjection.remove(messageIdHex)
        confirmedPendingTimelineRecordIds.remove(messageIdHex)
        replyProjectionKnownMessageIds.remove(messageIdHex)
        replyTargetByMessageId[messageIdHex] = nil
        replyPreviewsByMessageId[messageIdHex] = nil
        replyPreviewDisplayCache[messageIdHex] = nil
        groupSystemDisplayCache[messageIdHex] = nil
        groupSystemByMessageId[messageIdHex] = nil
        agentItemProjectionByMessageId[messageIdHex] = nil
        threadRefByMessageId[messageIdHex] = nil
        notePollRowReprojection(nil, messageIdHex: messageIdHex, live: true)
        mediaProjections.removeReferences(forMessageId: messageIdHex)
        reactionProjections.removeSummary(forMessageId: messageIdHex)
        deletedProjections.removeProjected(forMessageId: messageIdHex)
        var timelineChanged = updateTimeline
            ? removeTimelineItem(id: displayID(for: messageIdHex))
            : false
        if updateTimeline {
            for targetMessageIdHex in affectedEditTargets where targetMessageIdHex != messageIdHex {
                if let targetItem = visibleTimelineItem(forMessageId: targetMessageIdHex) {
                    timelineChanged = upsertTimelineItem(targetItem) || timelineChanged
                }
            }
        }
        return existed || timelineChanged
    }

    // MARK: - Rebuild engine

    func rebuildProjectedState(
        rebuildTimeline shouldRebuildTimeline: Bool = true,
        projectionChanged: Bool = false,
        changedReactionTargets: Set<String>? = nil,
        appendedID: String? = nil
    ) {
        var changed = projectionChanged
        let deletedChanged = deletedProjections.rebuild()
        changed = deletedChanged || changed
        // A delete-state change can flip tombstoned un-reacts on any target, so it
        // forces a full recompute; otherwise a live delta touches only its targets.
        if let changedReactionTargets, !deletedChanged {
            changed = recomputeReactions(for: changedReactionTargets) || changed
        } else {
            changed = recomputeReactions() || changed
        }
        let agentIndexChanged = rebuildAgentProjections()
        changed = agentIndexChanged || changed
        if let appendedID, !deletedChanged, !agentIndexChanged, appendPreparedRow(appendedID) {
            changed = true
        } else if shouldRebuildTimeline || agentIndexChanged {
            changed = rebuildTimeline() || changed
        }
        if changed {
            noteProjectionChanged()
        }
    }

    private func updateAgentSettles(for record: AppMessageRecordFfi) {
        guard record.kind == MessageSemantics.kindChat || record.kind == MessageSemantics.kindComment else {
            agentSettlesByMessageId[record.messageIdHex] = nil
            return
        }
        let settles = MessageSemantics.agentSettlesEventIds(in: record.tags)
        if settles.isEmpty {
            agentSettlesByMessageId[record.messageIdHex] = nil
        } else {
            agentSettlesByMessageId[record.messageIdHex] = settles.map {
                AgentSettledEventKey(agentPubkeyHex: record.sender, requestEventIdHex: $0)
            }
        }
    }

    @discardableResult
    private func rebuildAgentProjections() -> Bool {
        let nextIndex: AgentSubagentThreadIndex
        let nextFilter: AgentTranscriptFilter
        if agentItemProjectionByMessageId.isEmpty {
            nextIndex = .empty
            nextFilter = .empty
        } else {
            let orderedIds = canonicalMessageOrder()
            let senderById = messageById.mapValues(\.sender)
            nextIndex = AgentSubagentThreadIndex.build(
                orderedMessageIds: orderedIds,
                agentItemsByMessageId: agentItemProjectionByMessageId,
                threadRefByMessageId: threadRefByMessageId,
                senderByMessageId: senderById,
                blockedSenders: blockedAuthorIds,
                deletedMessageIds: deletedProjections.deletedMessageIds
            )
            nextFilter = AgentTranscriptFilter.build(
                orderedMessageIds: orderedIds,
                agentItemsByMessageId: agentItemProjectionByMessageId,
                hiddenBySubagentThreads: nextIndex.hiddenFromMainTimeline,
                deletedMessageIds: deletedProjections.deletedMessageIds,
                blockedSenders: blockedAuthorIds
            )
        }
        var nextSettled = retainedSettledAgentEvents
        for projection in agentItemProjectionByMessageId.values {
            for eventId in projection.item.settles {
                nextSettled.insert(AgentSettledEventKey(
                    agentPubkeyHex: projection.sender,
                    requestEventIdHex: eventId
                ))
            }
        }
        for keys in agentSettlesByMessageId.values {
            nextSettled.formUnion(keys)
        }
        let indexChanged = nextIndex != subagentThreadIndex
        let filterChanged = nextFilter != agentTranscriptFilter
        let settledChanged = nextSettled != settledAgentEvents
        subagentThreadIndex = nextIndex
        agentTranscriptFilter = nextFilter
        settledAgentEvents = nextSettled
        return indexChanged || filterChanged || settledChanged
    }

    @discardableResult
    private func rebuildTimeline() -> Bool {
        let timing = timings.begin()
        defer { timings.record(.timelineRebuild, timing) }

        let signpost = Self.performanceSignposter.beginInterval("TimelineStore.rebuildTimeline")
        defer { Self.performanceSignposter.endInterval("TimelineStore.rebuildTimeline", signpost) }

        let next = orderedVisibleRows()
        let markdownTiming = timings.begin()
        let markdownChanged = markdownProjections.rebuild(
            for: next,
            onlyRowsWithMentions: false,
            resolver: mentionDisplayNameResolver
        )
        timings.record(.markdownRebuild, markdownTiming)
        let mediaTiming = timings.begin()
        let mediaChanged = mediaProjections.rebuild(for: next)
        timings.record(.mediaRebuild, mediaTiming)
        agentEventProjections.prune(keeping: Set(next.map(\.id)))
        return assignTimeline(next) || markdownChanged || mediaChanged
    }

    /// A single new chat row cannot reorder an unchanged prepared prefix.
    /// Use the full merge for local echoes, filtered rows and agent threads.
    private func appendPreparedRow(_ id: String) -> Bool {
        let index = timeline.count
        guard index > 0, preparedOrder?.count == index + 1,
              messageById.count == index + 1, timelineSignature.count == index,
              transientTimelineItems.isEmpty, systemTimelineItems.isEmpty,
              displayIDByMessageID.isEmpty, confirmedPendingTimelineRecordIds.isEmpty,
              agentItemProjectionByMessageId.isEmpty, timelineIndexByMessageId[id] == nil,
              let item = visibleTimelineItem(forMessageId: id), rowIndexByRowFrameKey[item.rowFrameKey] == nil,
              case .message(let record, _) = item.kind else { return false }

        _ = markdownProjections.update(for: item, resolver: mentionDisplayNameResolver)
        _ = mediaProjections.update(for: item)
        messageByRowFrameKey[item.rowFrameKey] = record
        rowIndexByRowFrameKey[item.rowFrameKey] = index
        timelineIndexByMessageId[id] = index
        timelineSignature.append(signature(for: item))
        timeline.append(item)
        if affectsActivityCompletion(item) { answeredActivityRows = answeredActivities(in: timeline) }
        rebuildHistoryImportBoundariesAndInvalidateClusters()
        return true
    }

    private func orderedVisibleRows() -> [TimelineItem] {
        // A plain window already has its final order. Off-window confirmations
        // and local overlays still need the full display-ID merge below.
        if let preparedOrder, transientTimelineItems.isEmpty, systemTimelineItems.isEmpty,
           displayIDByMessageID.isEmpty, preparedOrder.count == messageById.count,
           Set(preparedOrder).isSuperset(of: messageById.keys) {
            return preparedOrder.compactMap { visibleTimelineItem(forMessageId: $0) }
        }
        var next: [TimelineItem] = messageById.values.compactMap { record in
            visibleTimelineItem(for: record, status: messageStatusById[record.messageIdHex])
        }
        // A claimed row whose durable record is already loaded is on screen under
        // the same display id; rendering the transient too would duplicate it.
        next.append(contentsOf: transientTimelineItems.values.filter {
            guard let claimed = localSendCorrelations[$0.id]?.claimedMessageId else { return true }
            return messageById[claimed] == nil || localSendPhases[$0.id] == .failed
        })
        next.append(contentsOf: systemTimelineItems)
        return orderedTimeline(next)
    }

    private func orderedTimeline(_ items: [TimelineItem]) -> [TimelineItem] {
        guard let preparedOrder else {
            return ConversationViewModel.normalizedTimeline(from: items, replyTargetId: { replyTargetId(for: $0) })
        }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let durableIDs = Set(preparedOrder.map { displayID(for: $0) })
        let durable = preparedOrder.compactMap { byID[displayID(for: $0)] }
        // Local sends and session previews follow retained history until MDK gives them a position.
        let overlays = items.filter { !durableIDs.contains($0.id) }.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            let left = localSendOrder[$0.id] ?? UInt64.max
            let right = localSendOrder[$1.id] ?? UInt64.max
            return left == right ? $0.id < $1.id : left < right
        }
        return durable + overlays
    }

    func refreshStreamingDebugPresentation() {
        if rebuildTimeline() {
            noteProjectionChanged()
        }
    }

    func refreshProfileDependentTimelineProjections(affectedMessageIDs: Set<String>? = nil) {
        let timing = timings.begin()
        defer { timings.record(.timelineProfiles, timing) }

        var changed = false
        if let affectedMessageIDs {
            guard !affectedMessageIDs.isEmpty else { return }
            for id in affectedMessageIDs {
                if replyPreviewDisplayCache.removeValue(forKey: id) != nil {
                    changed = true
                }
                if groupSystemDisplayCache.removeValue(forKey: id) != nil {
                    changed = true
                }
                if preparedOrder != nil, groupSystemByMessageId[id] != nil {
                    changed = true
                }
                if let item = visibleTimelineItem(forMessageId: id) {
                    changed = markdownProjections.update(for: item, force: true, resolver: mentionDisplayNameResolver) || changed
                }
            }
        } else {
            if !replyPreviewDisplayCache.isEmpty {
                replyPreviewDisplayCache.removeAll()
                changed = true
            }
            if !groupSystemDisplayCache.isEmpty {
                groupSystemDisplayCache.removeAll()
                changed = true
            }
            if preparedOrder != nil, !groupSystemByMessageId.isEmpty {
                changed = true
            }
            changed = markdownProjections.rebuild(for: timeline, onlyRowsWithMentions: true, resolver: mentionDisplayNameResolver) || changed
        }
        if changed {
            noteProjectionChanged()
        }
    }

    private func visibleTimelineItem(
        for record: AppMessageRecordFfi,
        status: MessageStatus?
    ) -> TimelineItem? {
        func row(_ value: AppMessageRecordFfi) -> TimelineItem {
            let item = TimelineItem.message(value, status: status)
            guard let displayID = displayIDByMessageID[value.messageIdHex] else { return item }
            return TimelineItem(id: displayID, kind: item.kind, timestamp: item.timestamp)
        }
        if !hiddenMessageIds.isEmpty, let messageId = Hex.normalized32Bytes(record.messageIdHex),
           hiddenMessageIds.contains(messageId) {
            return nil
        }
        if isBlockedAuthor(record.sender) {
            return nil
        }
        if subagentThreadIndex.hiddenFromMainTimeline.contains(record.messageIdHex) {
            return nil
        }
        if !streamingDebugEnabled,
           agentTranscriptFilter.hiddenFromMainTimeline.contains(record.messageIdHex) {
            return nil
        }
        switch MessageSemantics.classify(record) {
        case .chat, .reply, .media:
            return row(editProjections.displayRecord(for: record))
        case .agentActivity:
            return row(record)
        case .agentOperation:
            let item = row(record)
            guard agentEventProjections.display(for: item) != nil else { return nil }
            return item
        case .poll:
            // A malformed poll has no projection; the bubble shows the unsupported state.
            return row(record)
        case .unsupportedEvent:
            // Another client's kind: a card says something arrived and shows its raw event.
            return row(record)
        case .groupSystem:
            if preparedOrder != nil,
               groupSystemByMessageId[record.messageIdHex]?.provenance != .authenticatedGroupState {
                return nil
            }
            guard GroupSystemEventPresentation.isDisplayable(
                record,
                groupSystem: groupSystemByMessageId[record.messageIdHex]
            ) else { return nil }
            return row(record)
        case .reaction, .delete, .edit, .unknown:
            guard streamingDebugEnabled else { return nil }
            return row(record)
        }
    }

    @discardableResult
    private func upsertTimelineItem(_ item: TimelineItem, replyTargetChanged: Bool = false) -> Bool {
        if !replyTargetChanged, let existingIndex = timeline.firstIndex(where: { $0.id == item.id }),
           canReplaceTimelineItemInPlace(old: timeline[existingIndex], next: item) {
            let markdownChanged = markdownProjections.update(for: item, resolver: mentionDisplayNameResolver)
            let mediaChanged = mediaProjections.update(for: item)
            return replaceTimelineItem(item, at: existingIndex) || markdownChanged || mediaChanged
        }
        var next = timeline.filter { $0.id != item.id }
        next.append(item)
        next = orderedTimeline(next)
        let markdownChanged = markdownProjections.update(for: item, resolver: mentionDisplayNameResolver)
        let mediaChanged = mediaProjections.update(for: item)
        return assignTimeline(next) || markdownChanged || mediaChanged
    }

    @discardableResult
    private func removeTimelineItem(id: String) -> Bool {
        let next = timeline.filter { $0.id != id }
        let markdownChanged = markdownProjections.remove(rowId: id)
        let mediaChanged = mediaProjections.remove(rowId: id)
        agentEventProjections.remove(rowId: id)
        return assignTimeline(next) || markdownChanged || mediaChanged
    }

    private func signature(for item: TimelineItem) -> TimelineItemSignature {
        if case .message(let record, _) = item.kind {
            return TimelineItemSignature(item, agentItem: agentItemProjectionByMessageId[record.messageIdHex])
        }
        return TimelineItemSignature(item)
    }

    @discardableResult
    private func assignTimeline(_ next: [TimelineItem]) -> Bool {
        let signpost = Self.performanceSignposter.beginInterval("TimelineStore.assignTimeline")
        defer { Self.performanceSignposter.endInterval("TimelineStore.assignTimeline", signpost) }

        let nextSignature = next.map { signature(for: $0) }
        var recordsByFrameKey: [String: AppMessageRecordFfi] = [:]
        var indexesByMessageId: [String: Int] = [:]
        var indexesByFrameKey: [String: Int] = [:]
        recordsByFrameKey.reserveCapacity(next.count)
        indexesByMessageId.reserveCapacity(next.count)
        indexesByFrameKey.reserveCapacity(next.count)
        for (index, item) in next.enumerated() {
            indexesByFrameKey[item.rowFrameKey] = index
            if case .message(let record, _) = item.kind {
                recordsByFrameKey[item.rowFrameKey] = record
                if !record.messageIdHex.isEmpty {
                    indexesByMessageId[record.messageIdHex] = index
                }
            }
        }
        messageByRowFrameKey = recordsByFrameKey
        timelineIndexByMessageId = indexesByMessageId
        rowIndexByRowFrameKey = indexesByFrameKey
        tailWatermarkCandidateCache = nil
        // MDK's projected reply target can change independently of the visible record.
        let answered = answeredActivities(in: next)
        let answersChanged = answered != answeredActivityRows
        answeredActivityRows = answered
        guard timelineSignature != nextSignature else { return answersChanged }
        timeline = next
        timelineSignature = nextSignature
        rebuildHistoryImportBoundariesAndInvalidateClusters()
        return true
    }

    private func replaceTimelineItem(_ item: TimelineItem, at index: Int) -> Bool {
        let signature = signature(for: item)
        if index < timelineSignature.count, timelineSignature[index] == signature {
            return false
        }
        let previous = timeline[index]
        if previous.rowFrameKey != item.rowFrameKey,
           rowIndexByRowFrameKey[previous.rowFrameKey] == index {
            rowIndexByRowFrameKey[previous.rowFrameKey] = nil
            messageByRowFrameKey[previous.rowFrameKey] = nil
        }
        if case .message(let replaced, _) = previous.kind,
           timelineIndexByMessageId[replaced.messageIdHex] == index {
            timelineIndexByMessageId[replaced.messageIdHex] = nil
        }
        timeline[index] = item
        rowIndexByRowFrameKey[item.rowFrameKey] = index
        if case .message(let record, _) = item.kind {
            messageByRowFrameKey[item.rowFrameKey] = record
            if !record.messageIdHex.isEmpty {
                timelineIndexByMessageId[record.messageIdHex] = index
            }
        } else {
            messageByRowFrameKey[item.rowFrameKey] = nil
        }
        tailWatermarkCandidateCache = nil
        if timelineSignature.count == timeline.count {
            timelineSignature[index] = signature
        } else {
            timelineSignature = timeline.map { self.signature(for: $0) }
        }
        rebuildHistoryImportBoundariesAndInvalidateClusters()
        if affectsActivityCompletion(previous) || affectsActivityCompletion(item) {
            answeredActivityRows = answeredActivities(in: timeline)
        }
        return true
    }

    private func agentAnswerTarget(for record: AppMessageRecordFfi) -> String? {
        guard record.kind == MessageSemantics.kindChat ||
                (record.kind == MessageSemantics.kindComment && MessageSemantics.isChatActivity(record)) else { return nil }
        return replyTargetId(for: record)
    }

    private func affectsActivityCompletion(_ item: TimelineItem) -> Bool {
        guard case .message(let record, let status) = item.kind else { return false }
        if record.kind == MessageSemantics.kindAgentActivity { return true }
        return (status == .sent || status == .received) && agentAnswerTarget(for: record) != nil
    }

    /// An answer closes progress only for the same author and the same request.
    private func answeredActivities(in visibleRows: [TimelineItem]) -> Set<String> {
        guard visibleRows.contains(where: { item in
            if case .message(let record, _) = item.kind { return record.kind == MessageSemantics.kindAgentActivity }
            return false
        }) else { return [] }
        // Delete for me hides an answer without undoing the work. Preserve timeline
        // ordering so an earlier answer cannot complete a later activity.
        var rows = visibleRows
        if !hiddenMessageIds.isEmpty {
            let hiddenAnswers = messageById.values.compactMap { record -> TimelineItem? in
                guard isHidden(record.messageIdHex), !isBlockedAuthor(record.sender),
                      agentAnswerTarget(for: record) != nil else { return nil }
                let item = TimelineItem.message(record, status: messageStatusById[record.messageIdHex])
                return TimelineItem(id: displayID(for: record.messageIdHex), kind: item.kind, timestamp: item.timestamp)
            }
            if !hiddenAnswers.isEmpty { rows = orderedTimeline(visibleRows + hiddenAnswers) }
        }
        struct Request: Hashable {
            let sender: String
            let messageID: String
        }
        var pending: [Request: [String]] = [:]
        var answered: Set<String> = []
        for item in rows {
            guard case let .message(record, status) = item.kind else { continue }
            if record.kind == MessageSemantics.kindAgentActivity,
               let target = MessageSemantics.firstValue(of: MessageSemantics.eventRefTag, in: record.tags), !target.isEmpty {
                pending[Request(sender: record.sender, messageID: target), default: []].append(item.id)
            } else if !pending.isEmpty, status == .received || status == .sent,
                      let target = agentAnswerTarget(for: record),
                      let rows = pending.removeValue(forKey: Request(sender: record.sender, messageID: target)) {
                answered.formUnion(rows)
            }
        }
        return answered
    }

    private func rebuildHistoryImportBoundariesAndInvalidateClusters() {
        historyImportBoundaries = HistoryImportBoundaryProjection.boundaries(for: timeline, origins: historyImportOrigins)
        clusterCalendar = nil
    }

    private func canReplaceTimelineItemInPlace(old: TimelineItem, next: TimelineItem) -> Bool {
        guard old.id == next.id, old.timestamp == next.timestamp else { return false }
        switch (old.kind, next.kind) {
        case (.message(let oldRecord, _), .message(let nextRecord, _)):
            return replyTargetId(for: oldRecord) == replyTargetId(for: nextRecord)
        case (.systemEvent, .systemEvent):
            return true
        default:
            return false
        }
    }

    @ObservationIgnored var onAgentProjectionUpdated: (() -> Void)?

    func noteProjectionChanged() {
        tailWatermarkCandidateCache = nil
        let hasAgents = !agentItemProjectionByMessageId.isEmpty || !retainedAgentSessionsByAgent.isEmpty
            || !retainedAgentLivenessByAgent.isEmpty
        if hasAgentContent != hasAgents { hasAgentContent = hasAgents }
        let capacity = hasLocalEchoCapacity
        if capacity != lastPublishedCapacity {
            withMutation(keyPath: \.canStageOutgoingMessage) { lastPublishedCapacity = capacity }
        }
        timelineProjectionGeneration += 1
        onAgentProjectionUpdated?()
        relativeTimestampRefresh.reschedule()
    }

    // MARK: - Markdown timestamps

    /// Rebuilds only rows that render a timestamp when the locale, time zone,
    /// clock or app foreground state changed how instants read.
    @discardableResult
    func applyTimestampRenderGeneration(_ generation: Int, formatGeneration: Int? = nil) -> Bool {
        let formatChanged = formatGeneration.map { $0 != lastTimestampFormatGeneration } ?? true
        if let formatGeneration {
            lastTimestampFormatGeneration = formatGeneration
        }
        let markdownChanged = markdownProjections.applyTimestampGeneration(
            generation,
            to: timeline,
            resolver: mentionDisplayNameResolver
        )
        // Reply quotes flatten timestamps to static absolute text, so they only
        // depend on locale/timezone/language format changes, not foreground resume.
        var clearedReplyPreviews = false
        if formatChanged, !replyPreviewDisplayCache.isEmpty {
            replyPreviewDisplayCache.removeAll()
            clearedReplyPreviews = true
        }
        if markdownChanged || clearedReplyPreviews {
            noteProjectionChanged()
        }
        return formatChanged
    }

    func setTimestampRowVisible(_ rowId: String, isVisible: Bool) {
        relativeTimestampRefresh.setRowVisible(rowId, isVisible: isVisible)
    }

    func setRelativeTimestampRefreshActive(_ active: Bool) {
        relativeTimestampRefresh.setActive(active)
    }

    private func refreshRelativeTimestampRows(_ rowIds: Set<String>) {
        if markdownProjections.refreshRelativeTimestamps(
            rowIds: rowIds,
            in: timeline,
            resolver: mentionDisplayNameResolver
        ) {
            noteProjectionChanged()
        }
    }

    /// Resolves a loaded message id to its current visible timeline row, for the
    /// media cache's by-message-id projection refresh.
    private func visibleTimelineItem(forMessageId messageIdHex: String) -> TimelineItem? {
        guard let record = messageById[messageIdHex] else { return nil }
        return visibleTimelineItem(for: record, status: messageStatusById[messageIdHex])
    }

    private func replyTargetId(for record: AppMessageRecordFfi) -> String? {
        if replyProjectionKnownMessageIds.contains(record.messageIdHex) {
            return replyTargetByMessageId[record.messageIdHex]
        }
        return ConversationViewModel.replyTargetMessageId(in: record)
    }

    // MARK: - Reactions

    /// All aggregated reaction tallies, keyed by target.
    var reactions: [String: [ConversationViewModel.ReactionTally]] { reactionProjections.allTallies }

    private func collectReactionTargets(affectedBy record: AppMessageRecordFfi, into targets: inout Set<String>) {
        if !record.messageIdHex.isEmpty {
            targets.insert(record.messageIdHex)
        }
        if case .reaction(let target) = MessageSemantics.classify(record), !target.isEmpty {
            targets.insert(target)
        }
    }

    @discardableResult
    func recomputeReactions() -> Bool {
        reactionProjections.recompute(deletedMessageIds: deletedProjections.deletedMessageIds, me: myAccountId ?? "")
    }

    @discardableResult
    func recomputeReactions(for targets: Set<String>) -> Bool {
        reactionProjections.recompute(targets: targets, deletedMessageIds: deletedProjections.deletedMessageIds, me: myAccountId ?? "")
    }

    func beginMessageVisibility(rowID: String, operation: HostPerformanceOperationFfi) {
        guard let appState, appState.canUseRuntimeForForegroundWork,
              appState.visibleChat == VisibleChatRoute(accountRef: appState.activeAccountRef ?? "", groupIdHex: groupIdHex) else { return }
        visibilityPerformance.begin(rowID: rowID, operation: operation, ticket: appState.productAnalytics.ticket())
    }

    func recordVisibleRows(_ rowIDs: Set<String>) {
        guard let appState, appState.canUseRuntimeForForegroundWork else { return }
        for sample in visibilityPerformance.takeVisible(rowIDs) {
            appState.productAnalytics.recordPerformance(sample.operation, milliseconds: sample.milliseconds, ticket: sample.ticket)
        }
    }

    // MARK: - Optimistic send overlay

    func applyPendingOutgoingMessage(tempId: String, record: AppMessageRecordFfi, clientToken: String? = nil) {
        let timing = timings.begin()
        defer { timings.record(.outgoingProjection, timing) }

        let rowID = "msg:\(tempId)"
        localSendPhases[rowID] = .pending
        if localSendOrder[rowID] == nil {
            nextLocalSendOrder &+= 1
            localSendOrder[rowID] = nextLocalSendOrder
        }
        // A fresh staging (including a retry reusing this row) starts unsubmitted:
        // only the attempt now in flight may claim a projected row.
        releaseLocalSendCorrelation(rowID: rowID)
        localSendCorrelations[rowID] = LocalSendCorrelation(
            clientToken: clientToken ?? tempId,
            stagedAt: timings.begin()
        )
        let item = TimelineItem.pendingMessage(tempId: tempId, record: record)
        transientTimelineItems[item.id] = item
        let changed = upsertTimelineItem(item)
        if changed {
            noteProjectionChanged()
        }
    }

    // MARK: - Local send / durable row correlation

    private func claimedRowID(forMessageID messageID: String) -> String? {
        localSendRowIDByClaimedMessageID[messageID]
    }

    /// Points `messageID`'s durable row at the optimistic row that produced it.
    /// The display id never changes, so the bubble keeps its SwiftUI identity
    /// (and its pending visibility observation) straight through the handover.
    private func bindLocalSend(rowID: String, toMessageID messageID: String, authoritative: Bool) {
        guard localSendCorrelations[rowID] != nil else { return }
        // A send response already named this row's owner; a fingerprint guess
        // never overrides it.
        if let previousRow = claimedRowID(forMessageID: messageID), previousRow != rowID,
           localSendCorrelations[previousRow]?.claimIsAuthoritative == true, !authoritative { return }
        if let previous = localSendCorrelations[rowID]?.claimedMessageId, previous != messageID {
            displayIDByMessageID[previous] = nil
            localSendRowIDByClaimedMessageID[previous] = nil
        }
        if let previousRow = claimedRowID(forMessageID: messageID), previousRow != rowID {
            localSendCorrelations[previousRow]?.claimedMessageId = nil
            localSendCorrelations[previousRow]?.claimIsAuthoritative = false
        }
        localSendCorrelations[rowID]?.claimedMessageId = messageID
        localSendCorrelations[rowID]?.claimIsAuthoritative = authoritative
        localSendRowIDByClaimedMessageID[messageID] = rowID
        displayIDByMessageID[messageID] = rowID
    }

    /// Closes the tap -> MDK-window-update phase for the bubble this durable row
    /// belongs to. Aggregate elapsed/outcome only — no ids, no content.
    private func recordLocalSendProjectionTiming(messageID: String) {
        guard let rowID = claimedRowID(forMessageID: messageID),
              let timing = localSendCorrelations[rowID]?.stagedAt else { return }
        localSendCorrelations[rowID]?.stagedAt = nil
        timings.record(.sendProjection, timing)
    }

    private func releaseLocalSendCorrelation(rowID: String, clearDisplayID: Bool = true) {
        guard let correlation = localSendCorrelations.removeValue(forKey: rowID) else { return }
        guard let messageID = correlation.claimedMessageId else { return }
        localSendRowIDByClaimedMessageID[messageID] = nil
        if clearDisplayID { displayIDByMessageID[messageID] = nil }
    }

    /// Binds MDK's own pending rows to the bubbles already on screen, before the
    /// records are applied, so `displayID(for:)` resolves to the optimistic row.
    private func claimProjectedLocalSends(in messages: [TimelineMessageRecordFfi]) {
        guard localSendCorrelations.values.contains(where: { $0.submitted && $0.claimedMessageId == nil }) else { return }
        for record in messages where record.direction == "sent" {
            let messageID = record.messageIdHex
            guard !messageID.isEmpty,
                  messageById[messageID] == nil,
                  displayIDByMessageID[messageID] == nil,
                  claimedRowID(forMessageID: messageID) == nil else { continue }
            guard let token = record.clientToken,
                  let rowID = localSendCorrelations.first(where: { _, correlation in
                      correlation.submitted && correlation.clientToken == token
                  })?.key else { continue }
            bindLocalSend(rowID: rowID, toMessageID: messageID, authoritative: true)
            // The row's first layout may already have been measured under this
            // id; the observation stays put because the id does not move.
            localSendPhases[rowID] = .accepted
        }
    }

    func confirmSent(tempId: String, record: AppMessageRecordFfi, messageId: String?, published: Bool = true) {
        let timing = timings.begin()
        defer { timings.record(.outgoingConfirmation, timing) }

        guard localSendPhases["msg:\(tempId)"] != nil else { return }
        var projectionChanged = false
        let realId = messageId ?? ""
        // An id-less confirmation carries no more truth than the durable row a
        // projection already bound to this bubble; re-staging the transient
        // would replace that row with a stale local copy.
        guard !realId.isEmpty || localSendCorrelations["msg:\(tempId)"]?.claimedMessageId == nil else { return }
        // The send response is the authoritative answer to "which durable row is
        // this bubble?". It may confirm a speculative claim, or correct it —
        // both rows matched the same fingerprint, so a correction is invisible.
        if !realId.isEmpty {
            bindLocalSend(rowID: "msg:\(tempId)", toMessageID: realId, authoritative: true)
        }
        let durableRowAlreadyLoaded = !realId.isEmpty && messageById[realId] != nil
        let confirmed = AppMessageRecordFfi(
            messageIdHex: realId,
            direction: "sent",
            groupIdHex: record.groupIdHex,
            sender: record.sender,
            plaintext: record.plaintext,
            contentTokens: record.contentTokens,
            kind: record.kind,
            tags: record.tags,
            sticker: record.sticker,
            sourceEpoch: record.sourceEpoch,
            retentionSeconds: record.retentionSeconds,
            retentionExpiresAt: record.retentionExpiresAt,
            recordedAt: record.recordedAt,
            receivedAt: record.receivedAt,
            invalidated: false
        )
        if !realId.isEmpty {
            // A confirmed real-id row is still an optimistic local echo until
            // Marmot mirrors the authoritative timeline row, so leave it out of
            // replyProjectionKnownMessageIds. See
            // confirmedPendingTimelineRecordIds for the eviction-immunity
            // lifecycle; reply fallbacks stay local-only in that window.
            if !replyProjectionKnownMessageIds.contains(realId) {
                confirmedPendingTimelineRecordIds.insert(realId)
            }
            if messageById[realId] == nil {
                messageById[realId] = confirmed
                updateAgentSettles(for: confirmed)
                projectionChanged = true
            }
            let needsProjectionAckGuard = !durableRowAlreadyLoaded
                || undeliveredOwnMessageIds.contains(realId)
            if needsProjectionAckGuard && published {
                publishedOutgoingMessageIdsAwaitingProjection.insert(realId)
            }
            if !durableRowAlreadyLoaded {
                if published { undeliveredOwnMessageIds.remove(realId) }
                else { undeliveredOwnMessageIds.insert(realId) }
                messageStatusById[realId] = published ? .sent : .sending
                projectionChanged = true
            }
        }
        let rowId = "msg:\(tempId)"
        visibilityPerformance.move(from: "msg:\(tempId)", to: rowId)
        projectionChanged = (transientTimelineItems.removeValue(forKey: "msg:\(tempId)") != nil) || projectionChanged
        let removedPendingMedia = mediaProjections.removePending(forRowId: "msg:\(tempId)")
        projectionChanged = (removedPendingMedia != nil) || projectionChanged
        if !realId.isEmpty {
            projectionChanged = removeTimelineItem(id: "msg:\(realId)") || projectionChanged
        }
        // Keep picked bytes under the stable display ID until canonical media owns the row.
        if let removedPendingMedia {
            mediaProjections.setPending(removedPendingMedia, forRowId: rowId)
        }
        if realId.isEmpty {
            // No server message id: the row stays transient under "msg:\(tempId)".
            let item = TimelineItem(
                id: rowId,
                kind: .message(record: confirmed, status: .sent),
                timestamp: confirmed.recordedAt
            )
            transientTimelineItems[rowId] = item
            projectionChanged = true
            projectionChanged = upsertTimelineItem(item) || projectionChanged
        } else if durableRowAlreadyLoaded {
            if let item = visibleTimelineItem(forMessageId: realId) {
                projectionChanged = upsertTimelineItem(item) || projectionChanged
            }
        } else {
            projectionChanged = upsertTimelineItem(
                TimelineItem(id: rowId, kind: .message(record: confirmed, status: messageStatusById[realId] ?? .sent), timestamp: confirmed.recordedAt)
            ) || projectionChanged
        }
        if durableRowAlreadyLoaded { mediaProjections.removePending(forRowId: rowId) }
        if projectionChanged {
            _ = rebuildTimeline()
            noteProjectionChanged()
        }
    }

    /// Whether an own send is committed but not yet known to have arrived.
    /// A peer's reaction to a send with no relay acceptance on record proves
    /// delivery (`recipientConfirmed`), though it names no source event.
    nonisolated static func ownSendAwaitsDelivery(_ record: TimelineMessageRecordFfi) -> Bool {
        record.direction == "sent" && record.sourceMessageIdHex == nil && !record.recipientConfirmed
    }

    /// Delivery-aware status for a durable row. A nil source is a durable,
    /// unresolved delivery state rather than a failure; Marmot invalidation is
    /// the definitive failure signal.
    private func durableRowStatus(
        for record: AppMessageRecordFfi,
        invalidated: Bool
    ) -> MessageStatus {
        // Another of this account's devices sent it (live or imported): sent, never pending.
        guard record.direction == "sent" else {
            let isMine = MessageOwnership.isMine(
                direction: record.direction, sender: record.sender, myAccountId: myAccountId
            )
            return isMine && !invalidated ? .sent : .received
        }
        guard !invalidated else { return .failed }
        guard undeliveredOwnMessageIds.contains(record.messageIdHex) else { return .sent }
        return .sending
    }

    /// The mirrored record for a durable timeline row, if loaded.
    func durableRecord(messageIdHex: String) -> AppMessageRecordFfi? {
        messageById[messageIdHex]
    }

    /// Marks a durable row delivered on the engine's publish ack when the
    /// healed row sits outside the refreshed window; the next mirrored
    /// record remains authoritative either way.
    func markDurableRowDelivered(messageIdHex: String) {
        undeliveredOwnMessageIds.remove(messageIdHex)
        setDurableRowStatus(.sent, messageIdHex: messageIdHex)
    }

    /// Captures the current presentation state before a durable retry applies
    /// its temporary sending status.
    func durableRowStatusBeforeRetry(messageIdHex: String) -> DurableRowRetryState? {
        guard undeliveredOwnMessageIds.contains(messageIdHex),
              let status = messageStatusById[messageIdHex]
        else { return nil }
        return DurableRowRetryState(
            status: status,
            projectionRevision: durableRowProjectionRevisionById[messageIdHex] ?? 0
        )
    }

    /// Rolls back only the retry's temporary status. A newer authoritative
    /// projection (including delivery) keeps precedence. Returns the status the
    /// row is left with.
    @discardableResult
    func restoreDurableRowStatusAfterRetry(
        _ retryState: DurableRowRetryState,
        messageIdHex: String
    ) -> MessageStatus? {
        if undeliveredOwnMessageIds.contains(messageIdHex),
           durableRowProjectionRevisionById[messageIdHex] == retryState.projectionRevision,
           messageStatusById[messageIdHex] == .sending {
            setDurableRowStatus(retryState.status, messageIdHex: messageIdHex)
        }
        return messageStatusById[messageIdHex]
    }

    /// Temporary UI status for a durable row during a user-driven retry —
    /// delivery truth still comes from the next mirrored timeline record.
    func setDurableRowStatus(_ status: MessageStatus, messageIdHex: String) {
        guard messageById[messageIdHex] != nil, messageStatusById[messageIdHex] != status else { return }
        messageStatusById[messageIdHex] = status
        if let item = visibleTimelineItem(forMessageId: messageIdHex) {
            _ = upsertTimelineItem(item)
        } else if isHidden(messageIdHex) {
            answeredActivityRows = answeredActivities(in: timeline)
        }
        noteProjectionChanged()
    }

    /// The message id of a durable own row that was committed but never
    /// delivered, if `rowId` names one. These retry through group
    /// convergence — re-sending the text would mint a duplicate message.
    func undeliveredDurableMessageId(rowId: String) -> String? {
        guard let messageIdHex = protocolID(forDisplayID: rowId) else { return nil }
        return undeliveredOwnMessageIds.contains(messageIdHex) ? messageIdHex : nil
    }

    /// The optimistic record still held for a failed outgoing row, if that
    /// row exists and is in the `.failed` state. Retry/discard key off the
    /// row id (`msg:<tempId>`), the only stable handle for an optimistic
    /// message whose real message id is still empty.
    func failedTransientRecord(rowId: String) -> AppMessageRecordFfi? {
        guard let item = transientTimelineItems[rowId],
              case .message(let record, let status) = item.kind,
              status == .failed
        else { return nil }
        return record
    }

    /// Removes a transient (optimistic) row outright — used to discard a
    /// failed send the user no longer wants.
    func discardTransientRow(rowId: String) {
        guard transientTimelineItems[rowId] != nil else { return }
        transientTimelineItems[rowId] = nil
        releaseLocalSendCorrelation(rowID: rowId)
        localSendPhases[rowId] = nil
        localSendOrder[rowId] = nil
        mediaProjections.removePending(forRowId: rowId)
        if removeTimelineItem(id: rowId) {
            noteProjectionChanged()
        }
    }

    func markFailed(tempId: String) {
        let rowId = "msg:\(tempId)"
        guard localSendPhases[rowId] == .pending || localSendPhases[rowId] == .completionUnknown,
              let item = transientTimelineItems[rowId],
              case .message(let record, _) = item.kind else { return }
        localSendPhases[rowId] = .failed
        let failedItem = TimelineItem(
            id: "msg:\(tempId)",
            kind: .message(record: record, status: .failed),
            timestamp: record.recordedAt
        )
        transientTimelineItems[rowId] = failedItem
        if upsertTimelineItem(failedItem) {
            noteProjectionChanged()
        }
    }

    /// Consumes the optimistic transient row the durable `record` confirms,
    /// returning the consumed row's status (nil when nothing matched) — the
    /// caller needs to know whether it swallowed an in-flight send or an
    /// already-settled failure.
    @discardableResult
    private func reconcilePendingOutgoingMessage(with record: AppMessageRecordFfi, replyTargetId: String?) -> MessageStatus? {
        guard record.direction == "sent" else { return nil }
        let projectedReplyTarget = replyTargetId ?? ConversationViewModel.replyTargetMessageId(in: record)
        let matchingPendingMessages = transientTimelineItems.filter { key, item in
            guard localSendCorrelations[key] == nil else { return false }
            return ConversationViewModel.pendingOutgoingMessage(
                item,
                matches: record,
                replyTargetId: projectedReplyTarget,
                pendingHasStagedMedia: mediaProjections.pending(forRowId: key)?.isEmpty == false
            )
        }
        guard let match = matchingPendingMessages.min(by: { lhs, rhs in
            ConversationViewModel.pendingOutgoingMessage(lhs.value, isCloserTo: record, than: rhs.value)
        }) else { return nil }
        transientTimelineItems[match.key] = nil
        mediaProjections.removePending(forRowId: match.key)
        _ = removeTimelineItem(id: match.value.id)
        guard case .message(_, let status) = match.value.kind else { return .sent }
        return status
    }

    /// Mirrors the resolved references for one message (from the timeline row, or
    /// from an upload result so a just-sent bubble renders before its row
    /// arrives) and refreshes that message's projection.
    @discardableResult
    func replaceMediaReferences(_ references: [MediaAttachmentReferenceFfi], forMessageId messageIdHex: String) -> Bool {
        mediaProjections.replaceReferences(
            references,
            forMessageId: messageIdHex,
            itemResolver: { [weak self] in self?.visibleTimelineItem(forMessageId: $0) }
        )
    }

    // MARK: - Optimistic edits

    func applyOptimisticEdit(
        to message: AppMessageRecordFfi,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi
    ) {
        editProjections.setOptimistic(
            targetMessageIdHex: message.messageIdHex,
            sender: message.sender,
            plaintext: plaintext,
            contentTokens: contentTokens
        )
        if let item = visibleTimelineItem(forMessageId: message.messageIdHex) {
            _ = upsertTimelineItem(item)
        }
        noteProjectionChanged()
    }

    func rollbackOptimisticEdit(messageIdHex: String) {
        editProjections.removeOptimistic(targetMessageIdHex: messageIdHex)
        if let item = visibleTimelineItem(forMessageId: messageIdHex) {
            _ = upsertTimelineItem(item)
        }
        noteProjectionChanged()
    }

    // MARK: - Session system events

    func appendSystemEvent(_ event: SystemEvent, timestamp: UInt64) {
        let item = TimelineItem.systemEvent(id: UUID().uuidString, event: event, timestamp: timestamp)
        let previousItems = systemTimelineItems
        systemTimelineItems = ConversationViewModel.retainedSystemTimelineItems(
            systemTimelineItems,
            appending: item,
            limit: ConversationViewModel.maxSystemTimelineItems
        )

        let retainedIds = Set(systemTimelineItems.map(\.id))
        var changed = false
        for previousItem in previousItems where !retainedIds.contains(previousItem.id) {
            changed = removeTimelineItem(id: previousItem.id) || changed
        }
        // Publish the last retained row, not `item`: a same-kind append collapses
        // into the previous row (keeping its id, taking the new timestamp), so
        // `item`'s fresh id is absent and its new timestamp would never reach the
        // timeline until an unrelated full rebuild.
        if let published = systemTimelineItems.last {
            changed = upsertTimelineItem(published) || changed
        }
        if changed {
            noteProjectionChanged()
        }
    }

    // MARK: - Optimistic deletes

    func applyOptimisticDelete(_ messageIdHex: String) {
        deletedProjections.insertOptimistic(messageIdHex)
        if deletedProjections.rebuild() {
            _ = rebuildAgentProjections()
            noteProjectionChanged()
        }
    }

    func rollbackOptimisticDelete(_ messageIdHex: String) {
        deletedProjections.removeOptimistic(messageIdHex)
        if deletedProjections.rebuild() {
            _ = rebuildAgentProjections()
            noteProjectionChanged()
        }
    }

    // MARK: - Optimistic reset

    /// Drops optimistic edits, deletes and reactions, and unless `keepingSends`
    /// every local send. Reconnecting the same chat keeps them: a send still on
    /// its way needs its row, and a failed one is the only copy of the message.
    func resetOptimisticState(keepingSends: Bool = false) {
        visibilityPerformance.reset()
        var backingChanged = deletedProjections.hasOptimistic ||
            reactionProjections.hasOptimistic ||
            editProjections.hasOptimistic ||
            !systemTimelineItems.isEmpty
        deletedProjections.removeAllOptimistic()
        reactionProjections.removeAllOptimistic()
        editProjections.removeAllOptimistic()
        systemTimelineItems.removeAll()
        if !keepingSends { backingChanged = retireLocalSends() || backingChanged }
        let deletedChanged = deletedProjections.rebuild()
        let agentChanged = rebuildAgentProjections()
        let reactionsChanged = preparedOrder == nil ? recomputeReactions() : false
        let timelineChanged = backingChanged ? rebuildTimeline() : false
        let changed = backingChanged || deletedChanged || agentChanged || reactionsChanged || timelineChanged
        if changed {
            noteProjectionChanged()
        }
    }

    /// Removes every local send. One still in flight finds its lifetime over
    /// and stops before it reaches MDK.
    private func retireLocalSends() -> Bool {
        outgoingLifetime = UUID()
        let changed = mediaProjections.hasPending ||
            !transientTimelineItems.isEmpty ||
            !confirmedPendingTimelineRecordIds.isEmpty ||
            !publishedOutgoingMessageIdsAwaitingProjection.isEmpty
        transientTimelineItems.removeAll()
        for rowID in Array(localSendCorrelations.keys) { releaseLocalSendCorrelation(rowID: rowID) }
        localSendPhases.removeAll()
        localSendOrder.removeAll()
        for id in Array(confirmedPendingTimelineRecordIds) {
            _ = removeTimelineRecord(messageIdHex: id, updateTimeline: false)
            displayIDByMessageID[id] = nil
        }
        publishedOutgoingMessageIdsAwaitingProjection.removeAll()
        mediaProjections.removeAllPending()
        return changed
    }
}
