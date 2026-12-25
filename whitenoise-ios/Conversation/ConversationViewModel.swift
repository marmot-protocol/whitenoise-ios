import Combine
import Foundation
import Observation
import MarmotKit
import os

nonisolated enum DurableConvergenceRetryAction: Equatable {
    case retry
    case refreshBeforeRetry
    case stop
}

nonisolated enum DurableConvergenceRetryPolicy {
    static func action(for error: Error) -> DurableConvergenceRetryAction {
        guard let marmotError = error as? MarmotKitError else { return .retry }
        if marmotError.isGroupUnrecoverableRepairRequired { return .stop }
        if marmotError.isAccountWorkerResponseTimedOut { return .refreshBeforeRetry }
        return .retry
    }
}

enum ConversationInviteAction: Equatable {
    case accepting
    case declining
}

enum ConversationRuntimeStartDecision: Equatable {
    case skipForegroundWork
    case loadLocalSnapshot(startLiveWork: Bool)

    static func evaluate(canLoadLocalSnapshot: Bool, canStartLiveWork: Bool) -> Self {
        guard canLoadLocalSnapshot || canStartLiveWork else {
            return .skipForegroundWork
        }
        return .loadLocalSnapshot(startLiveWork: canStartLiveWork)
    }
}

private struct TimelineTailRefreshRequest {
    let client: MarmotClient
    let accountRef: String
    let groupIdHex: String
}

typealias TimelineTailRefreshOperation = @MainActor () async -> Void

nonisolated struct ConversationGroupRosterProjection: Equatable {
    let memberRecords: [AppGroupMemberRecordFfi]
    let memberDetails: [GroupMemberDetailsFfi]
    let adminIdsHex: [String]
    let selfMembership: SelfMembershipFfi
    let isUnrecoverable: Bool
    let isDisbanded: Bool
    let revision: UInt64

    init(roster: GroupRosterFfi) {
        memberDetails = roster.members
        memberRecords = roster.members.map {
            AppGroupMemberRecordFfi(
                memberIdHex: $0.memberIdHex,
                account: $0.account,
                local: $0.local
            )
        }
        adminIdsHex = roster.members.filter(\.isAdmin).map(\.memberIdHex)
        selfMembership = roster.selfMembership
        isUnrecoverable = roster.lifecycleState == .unrecoverable
        isDisbanded = roster.lifecycleState == .disbanded
        revision = roster.rosterRevision
    }
}

/// Messages the reader opened with "Read more". A sent message's row id is
/// its optimistic send row only while that row is in the window, so each
/// opening is remembered under its durable message id as well.
nonisolated struct ExpandedMessageBodies: Equatable {
    private var ids: Set<String> = []

    func contains(rowID: String, messageID: String) -> Bool {
        ids.contains(rowID) || (!messageID.isEmpty && ids.contains(messageID))
    }

    mutating func insert(rowID: String, messageID: String) {
        ids.insert(rowID)
        if !messageID.isEmpty { ids.insert(messageID) }
    }
}

/// Owns the live state of a single conversation: the merged timeline of
/// message bubbles + system events, aggregated reactions, the group roster,
/// the in-progress reply, and the send pipeline.
@Observable
@MainActor
final class ConversationViewModel {

    typealias DeleteMessageOperation = @MainActor (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ messageIdHex: String
    ) async throws -> SendSummaryFfi

    nonisolated struct DurableRetryOperations {
        let isOnline: @MainActor () -> Bool
        let catchUp: @MainActor (MarmotClient) async throws -> Void
        let converge: @MainActor (MarmotClient, String, String) async throws -> SendSummaryFfi
        let sleep: @MainActor (UInt64) async throws -> Void
        let refresh: @MainActor (ConversationViewModel) async -> Void

        static let live = DurableRetryOperations(
            isOnline: { MediaAutoDownloadStore.shared.isOnline },
            catchUp: { try await $0.catchUpAccounts() },
            converge: { client, accountRef, groupIdHex in
                try await client.retryGroupConvergence(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex
                )
            },
            sleep: { try await Task.sleep(nanoseconds: $0) },
            refresh: { viewModel in await viewModel.refreshTimelineTail() }
        )
    }

    /// One emoji's tally on a target message.
    nonisolated struct ReactionTally: Identifiable, Hashable {
        let emoji: String
        let count: Int
        let mine: Bool
        /// Earliest active kind-7 carrying this emoji; names a `:shortcode:`
        /// reaction's image for `reactionAttachment`.
        var reactionMessageIdHex: String? = nil
        var id: String { emoji }
    }

    /// Sender-level reaction data for one message. The bubble uses `tallies`,
    /// while the reaction details sheet groups the same data by user. Keeping
    /// both projections on this one model prevents optimistic react/un-react
    /// state from disagreeing between the bubble and the sheet.
    nonisolated struct ReactionDetails: Hashable {
        struct EmojiGroup: Identifiable, Hashable {
            let emoji: String
            let senders: [String]
            let mine: Bool
            var totalCount: Int? = nil
            var reactionMessageIdHex: String? = nil

            var id: String { emoji }
            var count: Int { totalCount ?? senders.count }
        }

        struct User: Identifiable, Hashable {
            let sender: String
            let emojis: [String]

            var id: String { sender }
        }

        let groups: [EmojiGroup]
        var omittedKinds: UInt64 = 0
        var totalCount: Int? = nil
        var isTruncated: Bool { omittedKinds > 0 || groups.contains { $0.count > $0.senders.count } }

        var tallies: [ReactionTally] {
            groups.map { group in
                ReactionTally(emoji: group.emoji, count: group.count, mine: group.mine,
                    reactionMessageIdHex: group.reactionMessageIdHex)
            }
        }

        var totalReactionCount: Int {
            totalCount ?? groups.reduce(0) { $0 + $1.count }
        }

        func reactionMessageIdHex(for emoji: String) -> String? {
            groups.first { $0.emoji == emoji }?.reactionMessageIdHex
        }

        func users(filteredBy emoji: String?) -> [User] {
            var emojisBySender: [String: [String]] = [:]

            for group in groups where emoji == nil || group.emoji == emoji {
                for sender in group.senders {
                    emojisBySender[sender, default: []].append(group.emoji)
                }
            }

            return emojisBySender
                .map { User(sender: $0.key, emojis: $0.value) }
                .sorted { $0.sender < $1.sender }
        }
    }

    /// The merged timeline, mirror, overlays, projection caches, and rebuild
    /// engine. The view model drives it (feeds pages, hands it optimistic rows)
    /// and reads projections back out. See `TimelineStore`.
    @ObservationIgnored let timelineStore: TimelineStore

    /// The send pipeline: reply target, synchronous staging, text/media send
    /// FFI. Hands optimistic rows to `timelineStore`. See `ComposerModel`.
    @ObservationIgnored let composer: ComposerModel
    /// Tail of this conversation's serialized draft-bound submissions.
    @ObservationIgnored private var submissionTail: Task<Void, Never>?

    /// In-conversation message search: query, ordered matches over the loaded
    /// window, current-match cursor, and the budgeted older-history step.
    @ObservationIgnored let search: ConversationSearchModel

    /// Tracks pending kind-1202 answers/controls until settled by an agent item,
    /// and resolves who answered settled items.
    let agentInteractions = AgentInteractionStore()
    @ObservationIgnored private var agentRequestSenderLoadTask: Task<Void, Never>?
    @ObservationIgnored private var agentStateHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var agentProjectionCancellable: AnyCancellable?
    @ObservationIgnored private var agentParticipantsCache: (
        timelineGeneration: Int,
        pendingRevision: Int,
        isTwoPersonChat: Bool,
        participants: [AgentChatParticipant]
    )?

    // Timeline surface forwarded from `timelineStore` (observation propagates
    // through these computed reads because `timelineStore` is `@Observable`).
    var timeline: [TimelineItem] { timelineStore.timeline }
    var timelineProjectionGeneration: Int { timelineStore.timelineProjectionGeneration }
    var hasMoreBefore: Bool { timelineStore.hasMoreBefore }
    var hasMoreAfter: Bool { timelineStore.hasMoreAfter }
    var isLoading: Bool { timelineStore.isLoading }
    var canLoadOlderTimelinePage: Bool {
        hasMoreBefore && !isLoadingOlder && windowSubscription != nil
    }

    let recovery = GroupRecoveryModel()

    private(set) var group: AppGroupRecordFfi
    /// Whether the live block list has loaded (`applyBlockedAuthors`).
    private var blockListLoaded = false
    private(set) var leaveRequestPending: Bool
    private(set) var members: [AppGroupMemberRecordFfi] = []
    private(set) var groupMemberDetails: [GroupMemberDetailsFfi] = []
    private(set) var mentionRosterResolution: ComposerMentionRosterResolution = .unresolved
    private(set) var groupMlsRefreshGeneration: UInt64 = 0
    private(set) var groupRosterRevision: UInt64?
    private(set) var managementState: GroupManagementStateFfi?
    /// Readiness to turn on linked devices for this chat (group reason, self
    /// blocker if any, and blocking accounts for active admins); nil until read.
    private(set) var accountDevicesReadiness: AccountDevicesReadinessFfi?
    var accountDevicesActivation: AccountDevicesActivationFfi? { accountDevicesReadiness?.activation }
    @ObservationIgnored private var activationReadSequence = 0
    private(set) var isEnablingAccountDevices = false
    private(set) var isLoadingOlder = false
    private(set) var olderSearch = OlderMessageSearch.looking
    /// The oldest message that search has read.
    @ObservationIgnored private var olderSearchPosition: (timelineAt: UInt64, messageIdHex: String)?
    private(set) var isLoadingNewer = false
    private(set) var error: String?
    private(set) var inviteActionInFlight: ConversationInviteAction?

    // Composer surface forwarded from `composer`.
    /// The message the composer is currently replying to (set by swipe / menu).
    var replyingTo: AppMessageRecordFfi? {
        get { composer.replyingTo }
        set { composer.replyingTo = newValue }
    }
    var replyTargetMessageIdHex: String? { composer.replyTargetMessageIdHex }

    private weak var appState: AppState?
    private let moderationAccountRef: String?
    private let initialTitle: String?
    private let initialOtherMember: String?
    private let initialMemberCount: Int?
    private let onChatListRowUpdated: ((ChatListRowFfi) -> Void)?
    private var timelineTask: Task<Void, Never>?
    private var groupStateTask: Task<Void, Never>?
    private var groupDetailsTask: Task<Void, Never>?
    private var tailRefreshTask = OwnedTask()

    private static let timelinePageLimit: UInt32 = 50
    private static let liveSubscriptionInitialRetryDelayNanoseconds: UInt64 = 500_000_000
    private static let liveSubscriptionMaximumRetryDelayNanoseconds: UInt64 = 8_000_000_000
    nonisolated static let maxSystemTimelineItems = 64

    private var usesConversationWindow = false
    private var hasComposerLoadingGraceExpired = false
    @ObservationIgnored var openingMessageId: String?
    private(set) var openingTargetUnavailable = false
    var suppressesInitialUnreadDivider = false
    var visibleUnreadDividerID: String? { suppressesInitialUnreadDivider ? nil : initialWindowUnreadMessageId }
    private(set) var initialWindowUnreadMessageId: String?
    /// Observed token bumped when the conversation's read anchor advances.
    private(set) var readAnchorGeneration = 0
    enum WindowRuntime: Equatable { case ready(Int), failed(Int) }
    private(set) var windowRuntime: WindowRuntime?
    private(set) var conversationWindow: ConversationWindowSnapshotFfi?
    // Keep the header and composer independent of the window's message revision.
    private(set) var windowHeader: ConversationHeaderFfi?
    private(set) var windowInvitePending: Bool?
    /// Send capability from the last window snapshot that had a live epoch.
    private(set) var lastLiveCanSend: Bool?
    private var windowSubscription: ConversationWindowSubscription?
    @ObservationIgnored private var windowCursor: ProjectionSequenceCursor?
    @ObservationIgnored private var windowLifetime = UUID()
    private var startRequest = UUID()
    /// The profile whose local sends the timeline holds.
    @ObservationIgnored private var sendsAccountRef: String?
    @ObservationIgnored private var windowCommandTask: Task<Void, Never>?
    private(set) var viewportIntent: ConversationViewportIntent = .followingLatest {
        didSet {
            guard viewportIntent != oldValue, let onReaderPlaceChanged else { return }
            switch viewportIntent {
            case .followingLatest: onReaderPlaceChanged(nil)
            case .history(let messageId): onReaderPlaceChanged(messageId)
            }
        }
    }
    /// Reports the reader's place (nil at the live tail) to the view that owns this model.
    @ObservationIgnored var onReaderPlaceChanged: ((String?) -> Void)?
    private(set) var expandedBodies = ExpandedMessageBodies()
    @ObservationIgnored private var agentAutoExpandTracker = AgentAutoExpandTracker()
    private(set) var paginationRetryToken = 0
    private var pageAdmission = ConversationPageAdmission()
    var isAwaitingPageCompletion: Bool { pageAdmission.unresolvedRevision != nil }
    @ObservationIgnored private var navigationIntentRevision = 0
    @ObservationIgnored private var latestAnchorIntent: String?
    @ObservationIgnored private var navigationFailure: String?
    private(set) var windowAnchorMessageId: String?
    /// Cached canonical order-key range of `conversationWindow?.messages`,
    /// recomputed only when the window's messages change.
    @ObservationIgnored private(set) var loadedOrderKeys: ClosedRange<TimelineHistoryOrderKey>?
    @ObservationIgnored var windowWillChange: ((ConversationWindowSnapshotFfi) -> Void)?
    /// Runs once an installed window's rows are in the timeline, before they render.
    @ObservationIgnored var windowDidChange: (() -> Void)?
    private(set) var windowIdentities: [String: ConversationIdentityFfi] = [:]
    private(set) var windowReactions: [String: ConversationReactionsFfi] = [:]
    private(set) var windowMentionsViewer: Set<String> = []
    @ObservationIgnored private let mediaDownloader = ConversationMediaDownloader()
    /// Captures no view model: a fetch can outlast the conversation's screen.
    @ObservationIgnored private lazy var mediaPrefetcher = ConversationMediaPrefetcher {
        [mediaDownloader, groupIdHex = group.groupIdHex, weak appState] media in
        await mediaDownloader.fetchAhead(media, groupIdHex: groupIdHex, appState: appState)
    }
    @ObservationIgnored private var prefetchableImages: (generation: Int, byRow: [String: [MessageMediaAttachment]]) = (0, [:])
    /// Decoded inline NIP-30 custom emoji for this conversation's rows.
    @ObservationIgnored lazy var customEmojiStore = ConversationCustomEmojiStore(
        scopeProvider: { [weak self] in self?.customEmojiScope },
        loadData: { [weak self] item in
            guard let self else { throw CancellationError() }
            return try await self.data(for: item)
        },
        resolveReaction: { [weak self] emoji, reactionMessageIdHex in
            guard let self else { throw CancellationError() }
            return try await self.reactionEmojiArtwork(emoji: emoji, reactionMessageIdHex: reactionMessageIdHex)
        }
    )
    /// Resolved `:shortcode:` reaction artwork, by reaction event id, for
    /// `reactionArtworkScope`. Feeds the custom emoji catalog.
    private(set) var reactionArtwork: [String: CustomEmojiReactionArtwork] = [:]
    @ObservationIgnored private var reactionArtworkScope: CustomEmojiScope?
    /// Reaction events MDK reported no usable artwork for, in this scope.
    @ObservationIgnored private var reactionArtworkMisses: Set<String> = []
    @ObservationIgnored private var reactionArtworkLookups: [String: Task<CustomEmojiReactionArtwork?, Error>] = [:]
    @ObservationIgnored private let daySectionProjections = ConversationDaySectionProjectionCache()
    @ObservationIgnored private let deleteMessageOperation: DeleteMessageOperation
    @ObservationIgnored private let durableRetryOperations: DurableRetryOperations
    @ObservationIgnored private let inviteDeclineCalls: InviteDeclineCalls
    @ObservationIgnored private let groupCalls: ConversationGroupCalls
    @ObservationIgnored private let agentRequestCalls: AgentRequestCalls
    @ObservationIgnored private let readMarkerSleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let readMarkerMarkRead: ConversationReadMarker.MarkReadHandler
    @ObservationIgnored let advisoryPrompter = GroupChangeAdvisoryPrompter()
    /// Sends NIP-30 custom emoji drawn from `customEmojiCatalog`; holds the
    /// uploaded references retries reuse.
    @ObservationIgnored lazy var customEmojiSender = ConversationCustomEmojiSender(
        scopeProvider: { [weak self] in self?.customEmojiSendScope },
        currentEpoch: { [weak self] in self?.conversationWindow?.header.epoch },
        loadBytes: { [weak self] item in
            guard let self else { throw CancellationError() }
            return try await self.data(for: item)
        },
        readInstalled: { [weak self] accountRef, emoji in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().readInstalledCustomEmoji(
                accountRef: accountRef, coordinate: emoji.setCoordinate, shortcode: emoji.shortcode).bytes
        },
        upload: { [weak self] scope, request in
            guard let self else { throw CancellationError() }
            return try await self.uploadCustomEmoji(request, scope: scope)
        },
        sendMessage: { [weak self] scope, caption, attachments, tags in
            guard let self, let appState = self.appState else { throw CancellationError() }
            let client = try appState.currentMarmotClient()
            _ = try await client.sendTaggedMedia(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
                                                 attachments: attachments, caption: caption, tags: tags)
        },
        sendReaction: { [weak self] scope, target, emoji, attachments, tags in
            guard let self, let appState = self.appState else { throw CancellationError() }
            let client = try appState.currentMarmotClient()
            _ = try await client.reactWithMedia(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
                                                targetMessageId: target, emoji: emoji, tags: tags,
                                                attachments: attachments)
        }
    )
    /// Decoded sticker images for this conversation's rows and sticker picker.
    @ObservationIgnored lazy var stickerAssets = StickerAssetStore(
        scopeProvider: { [weak self] in self?.stickerScope },
        fetch: { [weak self] accountRef, ref in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().fetchStickerAsset(accountRef: accountRef, stickerRef: ref)
        }
    )
    /// The account's sticker packs, for the picker and for deciding which
    /// received stickers load without a tap.
    @ObservationIgnored lazy var stickerLibrary = StickerLibrary(
        scopeProvider: { [weak self] in self?.stickerScope },
        packs: { [weak self] accountRef, installedOnly, search in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().stickerPacks(
                accountRef: accountRef, installedOnly: installedOnly, search: search, limit: 100)
        },
        sync: { [weak self] accountRef in
            guard let self, let appState = self.appState else { throw CancellationError() }
            _ = try await appState.currentMarmotClient().syncStickerPacks(accountRef: accountRef)
        },
        fetchPack: { [weak self] accountRef, input in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().fetchStickerPack(accountRef: accountRef, input: input)
        },
        install: { [weak self] accountRef, input in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().installStickerPack(accountRef: accountRef, input: input)
        },
        uninstall: { [weak self] accountRef, input in
            guard let self, let appState = self.appState else { throw CancellationError() }
            try await appState.currentMarmotClient().uninstallStickerPack(accountRef: accountRef, input: input)
        },
        shareLink: { [weak self] accountRef, coordinate in
            guard let self, let appState = self.appState else { throw CancellationError() }
            return try await appState.currentMarmotClient().stickerPackShareLink(
                accountRef: accountRef, coordinate: coordinate)
        }
    )
    /// Composer progress, saved-draft cleanup and the inline error for a
    /// custom emoji message.
    @ObservationIgnored lazy var customEmojiComposer = CustomEmojiComposerSubmitter(
        send: { [weak self] text, replyTargetId, emoji in
            guard let self else { throw CancellationError() }
            return try await self.customEmojiSender.sendMessage(text: text, replyTargetId: replyTargetId, emoji: emoji)
        },
        claim: { [weak self] submission in
            self?.appState?.conversationDraftStore.beginUnrevisionedSend(
                submission.draft, accountRef: submission.accountRef, groupIdHex: submission.groupIdHex)
        },
        finish: { [weak self] claim, submission, accepted in
            await self?.appState?.conversationDraftStore.finishUnrevisionedSend(
                claim, accepted: accepted, accountRef: submission.accountRef, groupIdHex: submission.groupIdHex)
        },
        storeSentBytes: { uploaded, generation in
            for item in uploaded {
                guard let plaintext = item.plaintext else { continue }
                await MessageMediaCache.store(plaintext, for: item.reference, producerGeneration: generation)
            }
        },
        cacheGeneration: { MessageMediaCache.currentProducerEpoch() }
    )
    @ObservationIgnored private var customEmojiAvailability: (generation: Int, reactionArtwork: Int, scope: CustomEmojiScope,
                                                              available: Bool)?
    // Lazy so its order-key closure can capture a fully initialized
    // store; first touched on the post-start apply/mark paths.
    @ObservationIgnored private lazy var readMarker = ConversationReadMarker(
        groupIdHex: group.groupIdHex,
        appState: appState,
        orderKey: { [weak timelineStore] messageIdHex in
            timelineStore?.historyOrderKey(forMessageIdHex: messageIdHex)
        },
        onChatListRowUpdated: onChatListRowUpdated,
        onReadBoundaryChanged: { [weak self] in
            self?.readAnchorGeneration &+= 1
        },
        sleep: readMarkerSleep,
        markRead: readMarkerMarkRead
    )
    /// Cached `@`-mention autocomplete candidates and the generation pair they
    /// were built from. `mentionCandidates(for:)` runs on every composer
    /// keystroke; rebuilding the candidate array (and re-deriving each
    /// candidate's lowercased match fields) per keystroke is avoidable work on
    /// the MainActor typing hot path (see issue #300). The cache is rebuilt only
    /// when the group roster (`groupMlsRefreshGeneration`) or resolved profile
    /// data (`AppState.profileRefreshGeneration`) actually changes.
    @ObservationIgnored private let mentionController = ComposerMentionController()

    /// First-open load timings. Visible under category "conversation-load" in
    /// Console.app. Measures how long each Marmot read on the open path takes so
    /// we can tell whether the storage-backed timeline snapshot or the
    /// worker-backed group details dominate first-open latency. Durations only —
    /// no chat content.
    private static let loadLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise",
        category: "conversation-load"
    )

    private static let readStateLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise",
        category: "read-state"
    )

    private func logLoadDuration(_ label: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: ContinuousClock.now).components
        let elapsedMs = Double(elapsed.seconds) * 1000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        Self.loadLog.debug("\(label, privacy: .public): \(elapsedMs, format: .fixed(precision: 0), privacy: .public)ms")
    }

    enum TimelinePagePlacement {
        case window
        case tailRefresh
    }

    private struct GroupMlsRefreshIdentity: Equatable {
        let groupIdHex: String
        let admins: [String]
        let memberIds: [String]
        let memberAdminStates: [GroupMemberAdminIdentity]
    }

    private struct GroupMemberAdminIdentity: Equatable {
        let memberIdHex: String
        let isAdmin: Bool
    }

    private var groupMlsRefreshIdentity: GroupMlsRefreshIdentity {
        GroupMlsRefreshIdentity(
            groupIdHex: group.groupIdHex,
            admins: group.admins,
            memberIds: members.map(\.memberIdHex),
            memberAdminStates: groupMemberDetails.map {
                GroupMemberAdminIdentity(memberIdHex: $0.memberIdHex, isAdmin: $0.isAdmin)
            }
        )
    }

    private func applyGroupMlsTrackedChanges(_ update: () -> Void) {
        let previousIdentity = groupMlsRefreshIdentity
        update()
        bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: previousIdentity)
    }

    private func bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: GroupMlsRefreshIdentity) {
        if groupMlsRefreshIdentity != previousIdentity {
            groupMlsRefreshGeneration &+= 1
        }
    }


    var myAccountId: String? { appState?.activeAccount?.accountIdHex }

    /// The other participant's account id (pubkey hex) in a 1:1 chat: the first
    /// member that isn't us. `memberIdHex` is the pubkey hex (same space as
    /// `accountIdHex`); `member.account` is a local-only label, not comparable.
    var otherMember: String? {
        windowHeader?.selected.peerId
            ?? GroupDisplay.otherMemberAccount(in: members, myAccountId: myAccountId)
            ?? initialOtherMember
    }

    private var displayMemberCount: Int {
        if let count = windowHeader?.memberCount { return Int(clamping: count) }
        if !members.isEmpty { return members.count }
        if !groupMemberDetails.isEmpty { return groupMemberDetails.count }
        return initialMemberCount ?? 0
    }

    /// Lazily resolves display inputs from the current group/member state.
    /// Call sites that need multiple title/avatar values should capture this
    /// once and pass it through rather than reading the property repeatedly.
    var groupDisplay: GroupDisplay.Resolved {
        GroupDisplay.resolve(
            group: group,
            otherMember: otherMember,
            memberCount: displayMemberCount
        )
    }

    var displayTitle: String {
        displayTitle(for: groupDisplay)
    }

    func displayTitle(for groupDisplay: GroupDisplay.Resolved) -> String {
        if let selected = windowHeader?.selected {
            return SelectedChatPresentation.headerTitle(
                for: selected,
                nickname: selected.peerId.flatMap { appState?.contactNickname(forAccountIdHex: $0) }
            )
        }
        guard let appState else {
            if let name = groupDisplay.sanitizedName { return name }
            if let initialTitle = ContentSanitizer.groupName(initialTitle) { return initialTitle }
            return IdentityFormatter.short(group.groupIdHex)
        }
        if members.isEmpty,
           groupMemberDetails.isEmpty,
           let initialTitle = ContentSanitizer.groupName(initialTitle),
           groupDisplay.sanitizedName == nil {
            return initialTitle
        }
        return GroupDisplay.title(for: groupDisplay, appState: appState)
    }

    var displaySubtitle: String? {
        // A DM header shows just the contact's name — no member count.
        if groupDisplay.isDirectMessage { return nil }
        let memberCount = displayMemberCount
        if memberCount == 0 { return L10n.string("Just you") }
        return L10n.plural("%lld members", Int64(memberCount))
    }

    /// Mirrors Android's empty-group affordance: only a confirmed sole-member
    /// admin sees the invite CTA, never a roster that simply has not loaded yet.
    var canInviteFromEmptyGroup: Bool {
        if windowHeader?.capabilities.canInvite == false { return false }
        return EmptyGroupConversationPresentation.canInvite(
            isSelfMember: group.selfMembership == .member,
            isSelfAdmin: isSelfAdmin,
            membersLoaded: !groupMemberDetails.isEmpty,
            memberCount: groupMemberDetails.count,
            onlyMemberIsSelf: groupMemberDetails.first?.isSelf == true
        )
    }

    /// The other participant's npub in a DM, so the conversation header can open
    /// their profile. `nil` for groups or before member details have loaded.
    var directMessageCounterpartNpub: String? {
        guard groupDisplay.isDirectMessage else { return nil }
        return groupMemberDetails.first { !$0.isSelf }?.npub
    }

    var isSelfAdmin: Bool {
        if let header = windowHeader { return header.capabilities.isSelfAdmin }
        if let managementState { return managementState.isSelfAdmin }
        guard let me = myAccountId else { return false }
        return group.admins.contains(me)
    }

    var isLastAdmin: Bool {
        if let header = windowHeader { return header.capabilities.isLastAdmin }
        if let managementState { return managementState.isLastAdmin }
        return isSelfAdmin && group.admins.count <= 1
    }

    var otherActiveMemberCount: Int? {
        if !groupMemberDetails.isEmpty {
            return groupMemberDetails.count(where: { !$0.isSelf })
        }
        if let memberActions = managementState?.memberActions, !memberActions.isEmpty {
            return memberActions.count(where: { !$0.isSelf })
        }
        if !members.isEmpty {
            let selfId = myAccountId
            return members.count(where: { !$0.local && $0.memberIdHex != selfId })
        }
        return nil
    }

    var isGroupDisbanding: Bool {
        windowHeader?.disbanding ?? (group.disbanding || managementState?.disbanding == true)
    }

    var isGroupDisbanded: Bool {
        windowHeader.map { $0.lifecycle == .disbanded } ?? (group.disbanded || managementState?.lifecycleState == .disbanded)
    }

    var isGroupReinitialized: Bool {
        windowHeader.map { $0.lifecycle == .reinitialized }
            ?? (group.reinitialized || managementState?.lifecycleState == .reinitialized)
    }

    var isGroupDisbandingOrDisbanded: Bool {
        isGroupDisbanding || isGroupDisbanded || isGroupReinitialized
    }

    var isGroupUnrecoverable: Bool {
        windowHeader?.unrecoverable ?? (group.unrecoverable || managementState?.lifecycleState == .unrecoverable)
    }

    var canInviteMembers: Bool {
        windowHeader?.capabilities.canInvite ?? GroupManagementPresentation.canInvite(
            state: managementState, fallbackIsAdmin: isSelfAdmin)
    }

    var canEditGroup: Bool {
        windowHeader?.capabilities.canEditGroup ?? isSelfAdmin
    }

    var canEndGroup: Bool {
        if let capabilities = windowHeader?.capabilities {
            return capabilities.canEnableDisbanding || capabilities.canDisband
        }
        return GroupManagementPresentation.canEndGroup(state: managementState)
    }

    var canLeaveGroup: Bool {
        windowHeader?.capabilities.canLeave ?? GroupManagementPresentation.canLeave(
            state: managementState, fallbackIsLastAdmin: isLastAdmin)
    }

    var isActiveParticipant: Bool {
        if let capabilities = windowHeader?.capabilities {
            return capabilities.participation == .active || capabilities.participation == .leaving
        }
        return GroupManagementPresentation.isActiveMember(state: managementState, members: members,
            groupMemberDetails: groupMemberDetails, myAccountId: myAccountId, fallbackSelfMembership: group.selfMembership)
    }

    var isAwaitingLiveConversationState: Bool {
        awaitsLiveConversationState(hasLoadingGraceExpired: hasComposerLoadingGraceExpired)
    }

    private var needsLiveConversationState: Bool {
        awaitsLiveConversationState(hasLoadingGraceExpired: false)
    }

    // Explicit starts renew the grace period; automatic subscription retries do not.
    var composerLoadingTaskID: UUID? {
        needsLiveConversationState ? startRequest : nil
    }

    func waitForComposerLoadingGracePeriod() async {
        hasComposerLoadingGraceExpired = false
        guard let attempt = composerLoadingTaskID else { return }
        do {
            try await Task.sleep(for: .seconds(5))
        } catch {
            return
        }
        guard !Task.isCancelled, composerLoadingTaskID == attempt else { return }
        hasComposerLoadingGraceExpired = true
    }

    private func awaitsLiveConversationState(hasLoadingGraceExpired: Bool) -> Bool {
        ComposerAvailabilityPresentation.awaitsLiveConversationState(
            usesLiveWindow: usesConversationWindow,
            hasWindowSnapshot: windowHeader != nil,
            hasLiveEpoch: windowHeader?.epoch != nil,
            hasWindowSubscription: windowSubscription != nil,
            isLocallyReset: isLocallyReset,
            isActiveParticipant: isActiveParticipant,
            hasLoadingGraceExpired: hasLoadingGraceExpired
        )
    }

    /// Whether the message menu offers actions that need sending: also true while the
    /// conversation window is reconnecting (no subscription, or no live epoch yet) and
    /// the last live snapshot allowed sending.
    var offersSendActions: Bool {
        MessageActionsReconnect.offersSendActions(
            canSendNow: canSendMessages,
            isSubscribed: windowSubscription != nil,
            hasLiveEpoch: windowHeader?.epoch != nil,
            isLocallyReset: isLocallyReset,
            isInactive: inactiveGroupMessage != nil,
            lastLiveCanSend: lastLiveCanSend
        )
    }

    var canSendMessages: Bool {
        guard timelineStore.canStageOutgoingMessage else { return false }
        if let header = windowHeader { return !isLocallyReset && header.capabilities.canSend && windowSubscription != nil }
        if usesConversationWindow { return false }
        guard !isLocallyReset, !group.pendingConfirmation else { return false }
        guard !leaveRequestPending else { return false }
        guard !isGroupDisbandingOrDisbanded else { return false }
        guard !isGroupUnrecoverable else { return false }
        return GroupManagementPresentation.isActiveMember(
            state: managementState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            myAccountId: myAccountId,
            fallbackSelfMembership: group.selfMembership
        )
    }

    /// One reading of the departure state, shared with the chat list so a
    /// settled `left` / `removed` is never reported as a leave still in flight.
    var departureStatus: ChatDepartureStatus? {
        ChatDepartureStatus.status(
            membership: group.selfMembership,
            leaveRequestPending: leaveRequestPending,
            pendingConfirmation: group.pendingConfirmation
        )
    }

    var inactiveGroupMessage: String? {
        guard !canSendMessages else { return nil }
        if !timelineStore.canStageOutgoingMessage { return L10n.string("Waiting for pending messages to resolve.") }
        if isGroupReinitialized {
            let effectiveStatus: ReInitSuccessorStatusFfi? =
                recovery.reinitSuccessorNotReceived ? .notReceived : group.successorStatus
            return GroupManagementPresentation.reinitializedComposerMessage(
                successorStatus: effectiveStatus
            )
        }
        if isGroupDisbanded {
            return GroupManagementPresentation.disbandedComposerMessage
        }
        if isGroupDisbanding {
            return GroupManagementPresentation.disbandingComposerMessage
        }
        if departureStatus == .leaving {
            return isLeaveBlocked
                ? BlockedLeavePresentation.title
                : GroupManagementPresentation.leavingGroupComposerMessage
        }
        if isGroupUnrecoverable {
            return L10n.string("This conversation needs to be rejoined before you can send messages.")
        }
        if group.selfMembership == .left {
            return GroupManagementPresentation.leftGroupComposerMessage
        }
        if isAwaitingLiveConversationState || isActiveParticipant { return nil }
        return GroupManagementPresentation.inactiveGroupComposerMessage
    }

    /// MDK cannot finish this leave because the account is the last admin.
    var isLeaveBlocked: Bool {
        departureStatus == .leaving && BlockedLeavePresentation.isBlocked(
            leaveRequestPending: leaveRequestPending,
            leaveBlocked: managementState?.leaveBlocked ?? group.leaveBlocked
        )
    }

    var canCancelBlockedLeave: Bool {
        isLeaveBlocked && (
            windowHeader?.capabilities.canCancelLeave
                ?? managementState?.canCancelLeave
                ?? false
        )
    }

    private(set) var blockedLeaveCancelInFlight = false

    /// Cancels a leave MDK blocked because this account is the last admin.
    /// Local to this device: nothing is published, so no advisory retry.
    func cancelBlockedLeave() async {
        guard let appState, let accountRef = appState.activeAccountRef,
              canCancelBlockedLeave, !blockedLeaveCancelInFlight else { return }
        blockedLeaveCancelInFlight = true
        defer { blockedLeaveCancelInFlight = false }
        let groupIdHex = group.groupIdHex
        let outcome = await BlockedLeaveCancellation.perform(
            cancelLeave: {
                try await appState.currentMarmotClient().cancelLeave(accountRef: accountRef, groupIdHex: groupIdHex)
            },
            refresh: { _ = await refreshGroupManagement() }
        )
        guard appState.activeAccountRef == accountRef else { return }
        switch outcome {
        case .rejoined: Haptics.success()
        case .noLongerBlocked, .failed: Haptics.error()
        case .cancelled: break
        }
        if let toast = BlockedLeaveCancellation.toast(for: outcome) {
            appState.present(toast)
        }
    }

    var sendBlockedMessage: String? {
        guard !canSendMessages, !hasPendingInvite, inactiveGroupMessage == nil else { return nil }
        return L10n.string("This chat is still getting ready. Give it a moment.")
    }

    private var groupSupportsEncryptedMedia: Bool {
        group.encryptedMedia.required
            && MessageSemantics.supportsEncryptedMediaVersion(group.encryptedMedia.version)
            && group.encryptedMedia.allowedLocatorKinds.contains("blossom-v1")
    }

    var canSendMediaAttachments: Bool {
        canSendMessages && groupSupportsEncryptedMedia
    }

    var canAddMediaAttachments: Bool {
        groupSupportsEncryptedMedia && !hasPendingInvite && inactiveGroupMessage == nil
    }

    var hasPendingInvite: Bool {
        windowInvitePending ?? group.pendingConfirmation
    }

    /// An unaccepted invite shows initials until the user taps to load its
    /// avatars and group image, for the same reason media waits.
    var showsAvatars: Bool {
        appState?.pendingInviteAvatarReveals.showsAvatars(
            pendingInvite: hasPendingInvite, account: appState?.activeAccountRef, groupIdHex: group.groupIdHex
        ) ?? !hasPendingInvite
    }

    /// The peer account id when this chat's header avatar represents a person
    /// (direct message), or nil for a multi-member group avatar.
    var headerAvatarOwnerAccountIdHex: String? {
        windowHeader?.selected.peerId
            ?? (groupDisplay.isDirectMessage ? otherMember : nil)
    }

    var isHeaderAvatarManuallyRevealed: Bool {
        let viewerRef = appState?.activeAccountRef
        return (appState?.avatarManualReveals.isChatRevealed(
            account: viewerRef,
            groupIdHex: group.groupIdHex
        ) == true) || (appState?.avatarManualReveals.isProfileRevealed(
            account: viewerRef,
            profileAccountIdHex: headerAvatarOwnerAccountIdHex
        ) == true)
    }

    var isHeaderAvatarSuppressedByLockdown: Bool {
        !LockdownModeStore.shared.allowsAvatar(
            viewerAccountKey: appState?.activeAccountRef,
            viewerAccountIdHex: appState?.activeAccount?.accountIdHex,
            ownerAccountIdHex: headerAvatarOwnerAccountIdHex,
            isManuallyRevealed: isHeaderAvatarManuallyRevealed
        )
    }

    /// True when MDK holds the chat header avatar or a non-blocked member's
    /// avatar under automatic fetch policy (`.heldForPolicy`) without stored
    /// bytes, mixed-scope auto-fallback is not active, and a tap can load it.
    private var hasPolicyHeldAvatarNeedingReveal: Bool {
        guard fetchesAvatars else { return false }
        let viewerRef = appState?.activeAccountRef
        if appState?.avatarManualReveals.isChatRevealed(
            account: viewerRef,
            groupIdHex: group.groupIdHex
        ) == true {
            return false
        }
        let lockdown = LockdownModeStore.shared
        let usesMixedFallback = AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(
            avatarScope: lockdown.avatarScope,
            attachmentScope: lockdown.attachmentScope
        )
        guard !usesMixedFallback else { return false }

        let headerHasFallbackSource = selectedAvatarURL != nil || (selectedImageHash?.isEmpty == false)
        if AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: !isHeaderAvatarSuppressedByLockdown,
            requestsAssets: fetchesAvatars,
            isManuallyRevealed: isHeaderAvatarManuallyRevealed,
            asset: windowHeader?.avatarAsset,
            hasFallbackSource: headerHasFallbackSource,
            usesMixedAvatarFallback: usesMixedFallback
        ) {
            return true
        }

        let viewerIdHex = appState?.activeAccount?.accountIdHex
        return windowIdentities.values.contains { identity in
            guard let asset = identity.avatarAsset,
                  asset.acquisition == .heldForPolicy,
                  asset.availability != .ready,
                  asset.availability != .stale
            else { return false }
            let accountId = identity.accountIdHex
            let revealed = appState?.avatarManualReveals.isProfileRevealed(
                account: viewerRef,
                profileAccountIdHex: accountId
            ) == true
            let allowsAvatar = lockdown.allowsAvatar(
                viewerAccountKey: viewerRef,
                viewerAccountIdHex: viewerIdHex,
                ownerAccountIdHex: accountId,
                isManuallyRevealed: revealed
            )
            return AvatarExplicitFallbackPolicy.needsManualReveal(
                allowsAvatar: allowsAvatar,
                requestsAssets: fetchesAvatar(for: accountId),
                isManuallyRevealed: revealed,
                asset: asset,
                hasFallbackSource: windowAvatarURL(for: accountId) != nil,
                usesMixedAvatarFallback: usesMixedFallback
            )
        }
    }

    /// Whether the header offers a tap to load: avatars are held by a pending
    /// invite, Lockdown Mode, or MDK's automatic fetch policy (`.heldForPolicy`),
    /// and the chat or someone in it has a picture.
    var offersAvatarReveal: Bool {
        let hasAnyPicture = windowHeader?.avatarAsset != nil
            || group.imageHashHex != nil
            || selectedAvatarURL != nil
            || windowIdentities.values.contains { $0.avatarAsset != nil }
        guard hasAnyPicture else { return false }
        if !showsAvatars { return true }
        return isHeaderAvatarSuppressedByLockdown || hasPolicyHeldAvatarNeedingReveal
    }

    /// MDK holds the avatars of a chat this account left or was removed from,
    /// or whose picture is a blocked peer's, until the host asks for them. The
    /// app never asks: those chats show only pictures MDK already stored.
    /// Until the block list and the window's header say whose picture this
    /// is, it waits too.
    var avatarsHeld: Bool {
        if group.selfMembership != .member || !blockListLoaded { return true }
        guard let selected = windowHeader?.selected else { return true }
        return SelectedChatPresentation.avatarPeer(for: selected).map(timelineStore.isBlockedAuthor) ?? false
    }

    /// Whether host image fetches may run: a held chat's pictures come only from MDK's store.
    var fetchesAvatars: Bool { showsAvatars && !avatarsHeld }

    /// Whether the host may fetch the picture of `accountId` (a pubkey hex,
    /// such as `memberIdHex`) here; never a blocked person's.
    func fetchesAvatar(for accountId: String) -> Bool {
        fetchesAvatars && !timelineStore.isBlockedAuthor(accountId)
    }

    func revealAvatars() {
        appState?.pendingInviteAvatarReveals.reveal(account: appState?.activeAccountRef, groupIdHex: group.groupIdHex)
        appState?.avatarManualReveals.revealChat(
            account: appState?.activeAccountRef,
            groupIdHex: group.groupIdHex,
            directPeerAccountIdHex: headerAvatarOwnerAccountIdHex
        )
    }

    func identityAvatarAsset(for accountId: String) -> AvatarAssetFfi? {
        guard showsAvatars, !timelineStore.isBlockedAuthor(accountId) else { return nil }
        return windowIdentities[accountId]?.avatarAsset
    }

    var inviterAccountIdHex: String? {
        ConversationInvitePresentation.normalizedInviterAccountId(group.welcomerAccountIdHex)
    }

    func isAdmin(_ member: AppGroupMemberRecordFfi) -> Bool {
        if let detail = groupMemberDetails.first(where: { $0.memberIdHex == member.memberIdHex }) {
            return detail.isAdmin
        }
        if group.admins.contains(member.memberIdHex) { return true }
        return false
    }

    /// Members eligible for `@` mention autocomplete in the composer.
    func mentionCandidates(for draft: String) -> [ComposerMentionCandidate] {
        mentionController.candidates(
            for: draft,
            appState: appState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            rosterGeneration: groupMlsRefreshGeneration
        )
    }

    func applyMentionSelection(_ candidate: ComposerMentionCandidate, to draft: inout String) {
        mentionController.applySelection(candidate, to: &draft)
    }

    func managementAction(for memberIdHex: String) -> GroupMemberActionStateFfi? {
        managementState?.memberActions.first { $0.memberIdHex == memberIdHex }
    }

    // Timeline projection accessors — forwarded to `timelineStore`.
    func reactions(for messageIdHex: String) -> [ReactionTally] {
        _ = timelineStore.timelineProjectionGeneration
        if let reactions = windowReactions[messageIdHex] {
            return timelineStore.reactionProjections.preparedTallies(reactions, target: messageIdHex, me: myAccountId ?? "")
        }
        return timelineStore.reactions(for: messageIdHex)
    }

    func windowDisplayName(for accountId: String) -> String {
        guard windowHeader != nil else { return appState?.displayName(forAccountIdHex: accountId) ?? L10n.string("Unknown user") }
        return IdentityPresentation.resolve(accountIdHex: accountId, knownName: windowIdentities[accountId]?.displayName).text
    }

    func reactionDetails(for messageIdHex: String) -> ReactionDetails {
        _ = timelineStore.timelineProjectionGeneration
        if let value = windowReactions[messageIdHex] {
            return timelineStore.reactionProjections.preparedDetails(value, target: messageIdHex, me: myAccountId ?? "")
        }
        return timelineStore.reactionDetails(for: messageIdHex)
    }

    /// The window's bounded reaction preview for a message, with local
    /// optimistic changes, or nil when the message is not in the window.
    func projectedReactionDetails(for messageIdHex: String) -> ReactionDetails? {
        _ = timelineStore.timelineProjectionGeneration
        guard let value = windowReactions[messageIdHex] else { return nil }
        return timelineStore.reactionProjections.preparedDetails(value, target: messageIdHex, me: myAccountId ?? "")
    }

    /// The complete-reactions read for a message in the active account and
    /// runtime, or nil when there is no account or durable message id.
    func messageReactionsSubject(for messageIdHex: String) -> MessageReactionsSubject? {
        guard let appState, let accountRef = appState.activeAccountRef, !messageIdHex.isEmpty else { return nil }
        return MessageReactionsSubject(accountRef: accountRef, groupIdHex: group.groupIdHex,
                                       messageIdHex: messageIdHex, runtimeGeneration: appState.runtimeGeneration)
    }

    /// Changes with every installed conversation revision; MDK bumps it even
    /// when only reactions outside the bounded preview change.
    var conversationWindowRevision: ConversationWindowRevisionFfi? {
        conversationWindow?.revision
    }

    func windowAvatarURL(for accountId: String) -> URL? {
        guard fetchesAvatar(for: accountId) else { return nil }
        guard windowHeader != nil else { return appState?.avatarURL(forAccountIdHex: accountId) }
        if case .remoteImage(let url, _) = windowIdentities[accountId]?.avatar { return ContentSanitizer.imageURL(url) }
        return nil
    }

    var selectedAvatarSeed: String {
        if let selected = windowHeader?.selected {
            return SelectedChatPresentation.avatarSeed(for: selected)
        }
        return GroupDisplay.avatarSeed(for: groupDisplay)
    }

    var selectedAvatarURL: URL? {
        guard fetchesAvatars else { return nil }
        guard let avatar = windowHeader?.selected.avatar else { return appState.flatMap { GroupDisplay.avatarURL(for: groupDisplay, appState: $0) } }
        if case .remoteImage(let url, _) = avatar { return ContentSanitizer.imageURL(url) }
        return nil
    }

    var selectedImageHash: String? {
        guard fetchesAvatars else { return nil }
        guard let avatar = windowHeader?.selected.avatar else { return group.imageHashHex }
        if case .encryptedGroupImage(let image, _) = avatar { return image.imageHashHex }
        return nil
    }

    func messageClusterPresentation(for item: TimelineItem) -> MessageClusterPresentation {
        timelineStore.messageClusterPresentation(for: item)
    }

    func historyImportBoundary(before item: TimelineItem) -> HistoryImportOrigin? {
        timelineStore.historyImportBoundary(before: item)
    }

    /// All aggregated reaction tallies (full dict). Used by reaction tests.
    var reactions: [String: [ReactionTally]] { timelineStore.reactions }

    func markdownDisplayBlocks(for item: TimelineItem) -> [MarkdownDisplayBlock]? {
        timelineStore.markdownDisplayBlocks(for: item)
    }

    func messageLinkCopyActions(for item: TimelineItem) -> [MessageLinkCopyAccessibilityAction] {
        timelineStore.messageLinkCopyActions(for: item)
    }

    func historyOrderKey(for messageIdHex: String) -> TimelineHistoryOrderKey? {
        timelineStore.historyOrderKey(forMessageIdHex: messageIdHex)
    }

    func groupSystemDisplayText(for record: AppMessageRecordFfi) -> String? {
        timelineStore.groupSystemDisplayText(for: record)
    }

    /// Withhold rows authored by people this account blocks. Driven by the
    /// live block-list subscription the conversation screen owns, so the
    /// timeline reacts to a block or unblock without a stored copy of the list.
    /// `nil` while the block list hasn't loaded: nothing is hidden yet, but
    /// avatars wait (`avatarsHeld`).
    func applyBlockedAuthors(_ accountIdHexes: Set<String>?) {
        if blockListLoaded != (accountIdHexes != nil) { blockListLoaded = accountIdHexes != nil }
        let previous = timelineStore.blockedAuthorIds
        timelineStore.setBlockedAuthorIds(accountIdHexes ?? [])
        if timelineStore.blockedAuthorIds != previous {
            // Unblocking can bring back messages the search has passed.
            olderSearch = .looking
            olderSearchPosition = nil
        }
    }

    func record(for messageIdHex: String) -> AppMessageRecordFfi? {
        timelineStore.record(for: messageIdHex)
    }

    func readerMessage(rowID: String, messageID: String) -> (item: TimelineItem, record: AppMessageRecordFfi, status: MessageStatus)? {
        guard let item = timeline.first(where: { item in
            guard case .message(let record, _) = item.kind else { return false }
            return rowID == item.id || (!messageID.isEmpty && record.messageIdHex == messageID)
        }), case .message(let row, let status) = item.kind, !isDeleted(row.messageIdHex),
        !timelineStore.isBlockedAuthor(row.sender) else { return nil }

        // The timeline signature can consider a byte-distinct spelling equal to the previous text.
        return (item, record(for: row.messageIdHex) ?? row, status)
    }

    func records(forRowFrameKeys rowFrameKeys: Set<String>) -> [AppMessageRecordFfi] {
        timelineStore.records(forRowFrameKeys: rowFrameKeys)
    }

    func replyPreview(for record: AppMessageRecordFfi) -> ConversationReplyPreview? {
        timelineStore.replyPreview(for: record)
    }

    func replyTargetMessageId(for record: AppMessageRecordFfi) -> String? {
        timelineStore.replyTargetMessageId(for: record)
    }

    func displayBody(of record: AppMessageRecordFfi) -> String {
        timelineStore.displayBody(of: record)
    }

    func copyBody(of record: AppMessageRecordFfi) -> String {
        timelineStore.copyBody(of: record)
    }

    func composerMentionDraftState(for draft: String) -> ComposerMentionDraftState {
        mentionController.captureDraftState(for: draft)
    }

    func restoreComposerMentionDraftState(_ state: ComposerMentionDraftState) {
        mentionController.restoreDraftState(state)
    }

    func restoreReplyTarget(messageIdHex: String?) {
        composer.restoreReplyTarget(
            messageIdHex: messageIdHex,
            record: messageIdHex.flatMap { record(for: $0) }
        )
    }

    func editingText(for message: AppMessageRecordFfi) -> String {
        mentionController.prepareEditingText(
            message.plaintext,
            appState: appState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            rosterGeneration: groupMlsRefreshGeneration
        )
    }

    func preparedComposerText(_ text: String) -> String? {
        mentionController.outgoingText(
            for: text,
            appState: appState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            rosterGeneration: groupMlsRefreshGeneration,
            rosterResolution: mentionRosterResolution
        )
    }

    func consumeComposerText(_ text: String) -> String? {
        let outgoing = preparedComposerText(text)
        mentionController.clearSelections()
        return outgoing
    }

    func isDeleted(_ messageIdHex: String) -> Bool {
        timelineStore.isDeleted(messageIdHex)
    }

    func deletionSource(for messageIdHex: String) -> DeletionSourceFfi {
        timelineStore.deletedProjections.source(for: messageIdHex)
    }

    func isEdited(_ messageIdHex: String) -> Bool {
        timelineStore.isEdited(messageIdHex)
    }

    func hasEditHistory(_ messageIdHex: String) -> Bool {
        timelineStore.hasEditHistory(messageIdHex)
    }

    func loadEditHistory(messageID: String, before: TimelineEditVersionFfi?) async throws -> TimelineEditHistoryPageFfi {
        guard let appState, let account = appState.activeAccountRef else { throw CancellationError() }
        let client = try appState.currentMarmotClient()
        let page = try await client.messageEditHistory(accountRef: account, groupID: group.groupIdHex,
            messageID: messageID, before: before)
        guard appState.activeAccountRef == account, appState.client === client else { throw CancellationError() }
        return page
    }

    func editCount(for messageID: String) -> UInt64 {
        timelineStore.editProjections.preparedEditCount(messageID) ?? 0
    }

    func editHistory(for messageIdHex: String) -> [EditHistoryPresentation.Row] {
        timelineStore.editHistory(for: messageIdHex)
    }

    /// Window and retained pages share this cache-only caption. Opening the gallery never requests a profile.
    func gallerySenderName(_ sender: String, direction: String = "received") -> String {
        if MessageOwnership.isMine(direction: direction, sender: sender, myAccountId: myAccountId) { return L10n.string("You") }
        let name = windowIdentities[sender]?.displayName ?? appState?.cachedKnownDisplayName(forAccountIdHex: sender)
        return IdentityPresentation.resolve(accountIdHex: sender, knownName: name).text
    }

    func firstGalleryGIF(in row: TimelineItem) -> MessageMediaAttachment? {
        mediaItems(for: row).first { $0.isGIF && $0.rejectionKind == nil }
    }

    /// Project the currently loaded transcript only while its media sheet is open.
    /// Keep the row's original media objects so opening a page addresses its original slot.
    func transcriptMediaGallery(opening itemID: String, initialData: Data?, openingItem: MessageMediaAttachment? = nil,
                                includingGIFsIn gifRowID: String? = nil,
                                allowsEmptyWindow: Bool = false) -> MessageMediaGallery? {
        var items: [MessageMediaAttachment] = []
        var messages: [String: String] = [:]
        var captions: [String: MessageMediaGallery.Caption] = [:]
        for row in timeline {
            guard case .message(let record, _) = row.kind, !isDeleted(record.messageIdHex),
                  (record.kind != MessageSemantics.kindPoll || record.sticker != nil),
                  !(appState?.streamingDebugEnabled == true && MessageSemantics.debugStyle(for: record).isUserVisibleBubble == false),
                  groupSystemDisplayText(for: record) == nil, agentEventDisplay(for: row)?.kind != .operation else { continue }
            guard !timelineStore.isHidden(record.messageIdHex), !timelineStore.isBlockedAuthor(record.sender) else { continue }
            for (index, attachment) in mediaItems(for: row).enumerated() {
                guard attachment.isTranscriptGalleryMedia || (row.id == gifRowID && attachment.isGIF && attachment.rejectionKind == nil) else { continue }
                let media = attachment.transcriptItem(in: record.messageIdHex)
                guard captions[media.id] == nil else { continue }
                items.append(media)
                if !record.messageIdHex.isEmpty { messages[media.id] = record.messageIdHex }
                captions[media.id] = .init(sender: gallerySenderName(record.sender, direction: record.direction),
                    date: Date(timeIntervalSince1970: TimeInterval(row.timestamp)),
                    outgoingSlot: record.direction == "sent" ? .init(rowID: row.id, index: media.originalSlot(at: index)) : nil)
            }
        }
        let openingBytes = openingItem.flatMap { original in
            items.contains { $0.canUseBytesPrepared(for: original) && $0.localTarget == original.localTarget } ? initialData : nil
        }
        return MessageMediaGallery(transcriptItems: items, openingID: itemID, initialData: openingBytes,
            messages: messages, captions: captions, allowsEmptyWindow: allowsEmptyWindow)
    }

    private(set) var verifiedMediaKindsByHash: [String: AttachmentKindFfi] = [:]

    func mediaItems(for item: TimelineItem, customEmoji: CustomEmojiRowResolution? = nil) -> [MessageMediaAttachment] {
        applyingVerifiedKinds(to: timelineStore.mediaItems(for: item, customEmoji: customEmoji))
    }

    func mediaItems(for record: AppMessageRecordFfi) -> [MessageMediaAttachment] {
        applyingVerifiedKinds(to: timelineStore.mediaItems(for: record))
    }

    private func applyingVerifiedKinds(to items: [MessageMediaAttachment]) -> [MessageMediaAttachment] {
        guard !verifiedMediaKindsByHash.isEmpty else { return items }
        return items.map { item in
            guard item.verifiedKind == nil,
                  let hash = item.reference?.plaintextSha256.lowercased(),
                  let verified = verifiedMediaKindsByHash[hash]
            else { return item }
            var updated = item
            updated.verifiedKind = verified
            return updated
        }
    }

    // Timeline drive points — forwarded to `timelineStore`.
    func applyTimelinePage(_ page: TimelinePageFfi, placement: TimelinePagePlacement) {
        guard !isLocallyReset else { return }
        timelineStore.applyTimelinePage(page, placement: placement)
    }

    func applyTimelineSubscriptionUpdate(_ update: TimelineSubscriptionUpdateFfi) {
        timelineStore.applyTimelineSubscriptionUpdate(update)
    }

    func applyPendingOutgoingMessage(tempId: String, record: AppMessageRecordFfi) {
        timelineStore.applyPendingOutgoingMessage(tempId: tempId, record: record)
    }

    func confirmSent(tempId: String, record: AppMessageRecordFfi, messageId: String?) {
        timelineStore.confirmSent(tempId: tempId, record: record, messageId: messageId)
    }

    private func resetOptimisticState() {
        composer.clearAllFailedRetryState()
        timelineStore.resetOptimisticState()
    }

    func refreshStreamingDebugPresentation() {
        timelineStore.refreshStreamingDebugPresentation()
    }

    func refreshProfileDependentTimelineProjections(affectedMessageIDs: Set<String>? = nil,
                                                    allowScrollTo: (String) -> Bool = { _ in true }) {
        timelineStore.refreshProfileDependentTimelineProjections(affectedMessageIDs: affectedMessageIDs)
        guard affectedMessageIDs?.isEmpty != true else { return }
        searchEntriesCache = nil
        guard search.isActive, search.hasQuery else { return }
        if let selected = search.currentMatch,
           timelineStore.timelineIndex(forMessageIdHex: selected.messageIdHex) == nil || isDeleted(selected.messageIdHex) {
            // A page, hide or deletion owns this change of viewport.
            search.refreshAfterTimelineChange()
        } else {
            search.refreshAfterSearchableContentChange(allowScrollTo: allowScrollTo)
        }
    }

    func applyTimestampRenderGeneration(_ generation: Int, formatGeneration: Int? = nil) {
        if timelineStore.applyTimestampRenderGeneration(generation, formatGeneration: formatGeneration) {
            searchEntriesCache = nil
        }
    }

    func setTimestampRowVisible(_ rowId: String, isVisible: Bool) {
        timelineStore.setTimestampRowVisible(rowId, isVisible: isVisible)
    }

    func setRelativeTimestampRefreshActive(_ active: Bool) {
        timelineStore.setRelativeTimestampRefreshActive(active)
    }

    init(
        appState: AppState,
        group: AppGroupRecordFfi,
        initialTitle: String? = nil,
        initialOtherMember: String? = nil,
        initialMemberCount: Int? = nil,
        leaveRequestPending: Bool = false,
        onChatListRowUpdated: ((ChatListRowFfi) -> Void)? = nil,
        deleteMessageOperation: @escaping DeleteMessageOperation = { client, accountRef, groupIdHex, messageIdHex in
            try await client.deleteMessage(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                targetMessageId: messageIdHex
            )
        },
        durableRetryOperations: DurableRetryOperations = .live,
        projectionBuilders: ConversationProjectionBuilders = .live,
        timelineTimings: TimelineStoreTimings? = nil,
        composerMarmotCalls: ComposerMarmotCalls = .live,
        inviteDeclineCalls: InviteDeclineCalls = .live,
        groupCalls: ConversationGroupCalls = .live,
        agentRequestCalls: AgentRequestCalls = .live,
        readMarkerSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        readMarkerMarkRead: @escaping ConversationReadMarker.MarkReadHandler = ConversationReadMarker.defaultMarkRead
    ) {
        self.appState = appState
        self.moderationAccountRef = appState.activeAccountRef
        self.sendsAccountRef = appState.activeAccountRef
        self.group = group
        self.leaveRequestPending = leaveRequestPending || group.leaveRequestPending
        self.initialTitle = initialTitle
        self.initialOtherMember = initialOtherMember
        self.initialMemberCount = initialMemberCount
        self.onChatListRowUpdated = onChatListRowUpdated
        self.deleteMessageOperation = deleteMessageOperation
        self.durableRetryOperations = durableRetryOperations
        self.inviteDeclineCalls = inviteDeclineCalls
        self.groupCalls = groupCalls
        self.agentRequestCalls = agentRequestCalls
        self.readMarkerSleep = readMarkerSleep
        self.readMarkerMarkRead = readMarkerMarkRead
        let hiddenMessageIds = appState.activeAccountRef.map {
            MessageHideStore.hiddenMessageIds(accountRef: $0, groupIdHex: group.groupIdHex)
        } ?? []
        self.timelineStore = TimelineStore(
            appState: appState,
            groupIdHex: group.groupIdHex,
            hiddenMessageIds: hiddenMessageIds,
            projectionBuilders: projectionBuilders,
            timings: timelineTimings
        )
        self.composer = ComposerModel(appState: appState, groupIdHex: group.groupIdHex, timelineStore: timelineStore,
                                      marmotCalls: composerMarmotCalls)
        self.search = ConversationSearchModel()
        self.search.analytics = appState.productAnalytics
        search.entriesProvider = { [weak self] in self?.searchableTimelineEntries() ?? [] }
        search.containsContact = { [weak self] messageID, attachmentID in
            guard let self, let index = timelineStore.timelineIndex(forMessageIdHex: messageID),
                  timeline.indices.contains(index), !isDeleted(messageID) else { return false }
            return mediaItems(for: timeline[index]).contains { $0.id == attachmentID }
        }
        search.hasMoreBefore = { [weak self] in self?.hasMoreBefore ?? false }
        search.loadOlderPage = { [weak self] in await self?.loadOlderTimelinePage() }
        timelineStore.identityNameResolver = { [weak self] id in self?.windowDisplayName(for: id) ?? L10n.string("Unknown user") }
        timelineStore.mentionResolver = { [weak self, weak appState] entity in
            if self?.conversationWindow != nil, let id = NostrProfileReference.pubkeyHex(fromBech32: entity.bech32) {
                return self?.windowDisplayName(for: id)
            }
            return appState?.mentionDisplayName(for: entity)
        }
        composer.canSendMessages = { [weak self] in self?.canSendMessages ?? false }
        composer.canSendMediaAttachments = { [weak self] in self?.canSendMediaAttachments ?? false }
        composer.currentGroupEpoch = { [weak self] in self?.conversationWindow?.header.epoch }
        composer.isOnline = durableRetryOperations.isOnline
        composer.enqueueSubmission = { [weak self] submission in
            self?.enqueueStagedSubmission(submission) ?? Task {}
        }
        timelineStore.onAgentProjectionUpdated = { [weak self] in
            self?.reconcileAgentInteractions()
        }
        mediaDownloader.onVerifiedKind = { [weak self] hash, kind in
            self?.verifiedMediaKindsByHash[hash] = kind
        }
    }

    isolated deinit {
        timelineTask?.cancel()
        windowCommandTask?.cancel()
        if let windowSubscription { Task { await windowSubscription.cancel() } }
        groupStateTask?.cancel()
        groupDetailsTask?.cancel()
        tailRefreshTask.cancel()
        agentRequestSenderLoadTask?.cancel()
        agentStateHydrationTask?.cancel()
        agentProjectionCancellable?.cancel()
        composer.cancelDraftMediaUploads()
    }

    func start() async {
        let request = UUID()
        startRequest = request
        guard !isLocallyReset, let appState,
              let accountRef = appState.activeAccountRef
        else { return }
        let canLoadLocalSnapshot = appState.canUseRuntimeForLocalForegroundWork
        let canStartLiveWork = appState.canUseRuntimeForForegroundWork
        let startDecision = ConversationRuntimeStartDecision.evaluate(
            canLoadLocalSnapshot: canLoadLocalSnapshot,
            canStartLiveWork: canStartLiveWork
        )
        await stopLiveSubscriptions(preservePendingReadMarks: true)
        guard startRequest == request, !Task.isCancelled else { return }
        guard startDecision != .skipForegroundWork else {
            return
        }
        if sendsAccountRef == accountRef {
            timelineStore.resetOptimisticState(keepingSends: true)
        } else {
            sendsAccountRef = accountRef
            resetOptimisticState()
        }
        if error != nil { error = nil }
        if timeline.isEmpty {
            timelineStore.setLoading(true)
        }
        if !usesConversationWindow { usesConversationWindow = true }
        startLiveTimeline(accountRef: accountRef)
        startOffWindowAgentStateHydration(accountRef: accountRef)
        startOffWindowAgentProjectionObservation(accountRef: accountRef)
        guard canStartLiveWork else { return }
        readMarker.flushIfNeeded()
        startLiveGroupState(accountRef: accountRef)
        startDeferredGroupDetails(accountRef: accountRef)
    }

    private(set) var isLocallyReset = false

    func prepareForLocalGroupReset() async {
        isLocallyReset = true
        resetOptimisticState()
        await stopLiveSubscriptions()
        await mediaDownloader.stopAndDrain()
        await mediaPrefetcher.cancelAndDrain()
    }

    func resumeAfterFailedLocalGroupReset() async {
        isLocallyReset = false
        mediaDownloader.resume()
        await start()
    }

    func prepareForLocalGroupRemoval() async {
        resetOptimisticState()
        await stopLiveSubscriptions()
    }

    /// Applies an authoritative management state read after a refused local delete
    /// so Group Info immediately drops stale solo-group affordances even before a
    /// full details snapshot finishes reloading.
    func applyAuthoritativeManagementState(_ state: GroupManagementStateFfi) {
        managementState = state
        leaveRequestPending = state.leaveRequestPending
        var updatedGroup = group
        updatedGroup.leaveRequestPending = state.leaveRequestPending
        updatedGroup.leaveRequestedAtMs = state.leaveRequestedAtMs
        updatedGroup.disbanding = state.disbanding
        updatedGroup.disbanded = state.lifecycleState == .disbanded
        updatedGroup.disbandRequest = state.disbandRequest
        updatedGroup.unrecoverable = updatedGroup.unrecoverable || state.lifecycleState == .unrecoverable
        group = updatedGroup
        let liveMemberIds = Set(state.memberActions.map { $0.memberIdHex.lowercased() })
        let cachedDetailIds = Set(groupMemberDetails.map { $0.memberIdHex.lowercased() })
        if liveMemberIds.isEmpty || cachedDetailIds != liveMemberIds {
            groupMemberDetails = []
            members = []
        }
    }

    func markLeaveRequested() {
        leaveRequestPending = true
        var updatedGroup = group
        updatedGroup.leaveRequestPending = true
        updatedGroup.leaveRequestedAtMs = updatedGroup.leaveRequestedAtMs
            ?? UInt64(Date().timeIntervalSince1970 * 1_000)
        group = updatedGroup
        if var state = managementState {
            state.canLeave = false
            state.leaveRequestPending = true
            state.leaveRequestedAtMs = updatedGroup.leaveRequestedAtMs
            managementState = state
        }
    }

    func markSelfLeft() {
        markLeaveRequested()
        let previousIdentity = groupMlsRefreshIdentity
        var updatedGroup = group
        updatedGroup.selfMembership = .left
        group = updatedGroup
        if let state = managementState {
            managementState = GroupManagementStateFfi(
                myAccountIdHex: state.myAccountIdHex,
                isSelfAdmin: false,
                isLastAdmin: false,
                canInvite: false,
                canLeave: false,
                requiresSelfDemoteBeforeLeave: false,
                leaveRequestPending: true,
                leaveRequestedAtMs: group.leaveRequestedAtMs,
                leaveBlocked: false,
                memberActions: state.memberActions.filter { !$0.isSelf }
            )
        }
        bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: previousIdentity)
    }

    func markDisbandRequested(_ request: DisbandRequestFfi) {
        var updatedGroup = group
        updatedGroup.disbanding = true
        updatedGroup.disbandRequest = request
        group = updatedGroup
        if var state = managementState {
            state.disbanding = true
            state.canInvite = false
            state.canLeave = false
            state.requiresSelfDemoteBeforeLeave = false
            state.canEnableDisbanding = false
            state.canDisband = false
            state.disbandRequest = request
            managementState = state
        }
        scheduleTimelineTailRefresh()
    }

    func clearDisbandFailure() {
        var updatedGroup = group
        updatedGroup.disbanding = false
        updatedGroup.disbandRequest = nil
        group = updatedGroup
        if var state = managementState {
            state.disbanding = false
            state.disbandRequest = nil
            managementState = state
        }
    }

    /// Marmot's read marker is a watermark, so only the newest visible row is
    /// worth a round-trip — marking it clears every earlier unread message.
    func markVisibleMessagesRead(_ records: [AppMessageRecordFfi]) {
        guard let newest = ConversationReadMarker.newestWatermarkCandidate(
            in: records,
            isDeleted: { [weak self] messageIdHex in self?.isDeleted(messageIdHex) ?? true },
            orderKey: { [weak timelineStore] messageIdHex in
                timelineStore?.historyOrderKey(forMessageIdHex: messageIdHex)
            }
        ) else { return }
        readMarker.advanceWatermark(to: newest, isDeleted: false)
    }

    /// Advances the watermark to the newest eligible row in the loaded window,
    /// including hidden subagent replies withheld from the main timeline.
    /// When the window reaches the conversation tail that marks the whole
    /// conversation read, with no dependency on a row visibility edge.
    func markConversationReadThroughTail() {
        guard let record = timelineStore.newestTailWatermarkCandidate() else { return }
        readMarker.advanceWatermark(to: record, isDeleted: false)
    }

    /// Unread messages in the loaded timeline that mention the active user,
    /// ordered oldest-first past the current read anchor.
    func unreadMentionMessageIDs(excluding visitedMessageIDs: Set<String>) -> [String] {
        _ = timelineProjectionGeneration
        _ = readAnchorGeneration
        let readBoundary = readMarker.readBoundary
        let readState = conversationWindow?.readState
        let firstUnreadMessageIdHex = readState?.firstUnreadMessageIdHex ?? initialWindowUnreadMessageId
        let candidates = timelineStore.timeline.compactMap { item -> UnreadMentionProjection.Candidate? in
            guard case .message(let record, _) = item.kind else { return nil }
            let mentionedIds = (!timelineStore.markdownProjections.isTruncated(for: item)
                ? timelineStore.markdownProjections.mentionedAccountIds(for: item)
                : nil) ?? UnreadMentionProjection.mentionedAccountIds(in: record.contentTokens)
            return UnreadMentionProjection.Candidate(
                messageIdHex: record.messageIdHex,
                isFromMe: MessageOwnership.isMine(direction: record.direction, sender: record.sender, myAccountId: myAccountId),
                isDeleted: isDeleted(record.messageIdHex),
                isReadableMessage: ConversationReadMarker.canAdvanceWatermark(kind: record.kind, tags: record.tags),
                mentionedAccountIds: mentionedIds,
                mentionsViewer: windowMentionsViewer.contains(record.messageIdHex),
                orderKey: timelineStore.historyOrderKey(forMessageIdHex: record.messageIdHex)
            )
        }
        return UnreadMentionProjection.unreadMentionMessageIDs(
            in: candidates,
            myAccountIdHex: myAccountId,
            readBoundary: readBoundary,
            readAnchorMessageIdHex: readState?.lastReadMessageIdHex,
            firstUnreadMessageIdHex: firstUnreadMessageIdHex,
            unplacedFirstUnreadOrderKey: readBoundary.unplacedSavedMarker?.firstUnreadMessageIdHex
                .flatMap { timelineStore.historyOrderKey(forMessageIdHex: $0) },
            firstUnreadOrderKey: firstUnreadMessageIdHex
                .flatMap { timelineStore.historyOrderKey(forMessageIdHex: $0) },
            hasMoreAfter: conversationWindow?.hasMoreAfter ?? false,
            hasKnownUnreadMessages: (readState?.unreadCount ?? 0) > 0 || (readState?.unreadMentionCount ?? 0) > 0,
            visitedMessageIDs: visitedMessageIDs
        )
    }

    func flushPendingReadMarksIfNeeded() {
        readMarker.flushIfNeeded()
    }

    func hasReports(_ messageID: String) -> Bool {
        timelineStore.reportedMessageIDs.contains(messageID)
    }

    func poll(for messageIdHex: String) -> PollProjectionFfi? {
        timelineStore.poll(for: messageIdHex)
    }

    func pollReprojectionRevision(for messageIdHex: String) -> UInt64 {
        timelineStore.pollReprojectionRevision(for: messageIdHex)
    }

    /// The query a View votes sheet runs for this poll in the active account,
    /// or nil when there is no account or no durable poll id.
    func pollVotesSubject(for messageIdHex: String) -> PollVotesSubject? {
        guard let accountRef = appState?.activeAccountRef, !messageIdHex.isEmpty else { return nil }
        return PollVotesSubject(accountRef: accountRef, groupIdHex: group.groupIdHex, pollEventId: messageIdHex)
    }

    /// MDK 0.13 accepts polls in direct conversations as well as groups.
    var canCreatePolls: Bool {
        canSendMessages
    }

    var canVoteInPolls: Bool {
        canSendMessages
    }

    func createPoll(_ submission: PollDraft.Submission) async throws {
        guard canCreatePolls, let appState, let accountRef = appState.activeAccountRef else {
            throw PollActionError.unavailable
        }
        let client = try appState.currentMarmotClient()
        let replyTarget = replyTargetMessageIdHex
        _ = try await client.createPoll(
            accountRef: accountRef,
            groupIdHex: group.groupIdHex,
            question: submission.question,
            options: submission.options,
            pollType: submission.pollType,
            endsAt: submission.endsAt,
            messageTags: ComposerModel.replyTags(to: replyTarget)
        )
        guard appState.activeAccountRef == accountRef, appState.client === client else { return }
        clearReply(ifTargeting: replyTarget)
    }

    /// A poll or sticker sent as a reply consumes the reply, as a text send
    /// does, unless the user has since picked another target.
    private func clearReply(ifTargeting target: String?) {
        guard let target, replyTargetMessageIdHex == target else { return }
        replyingTo = nil
    }

    func votePoll(option optionId: String, on message: AppMessageRecordFfi) async {
        let messageId = message.messageIdHex
        guard canVoteInPolls, let appState, let accountRef = appState.activeAccountRef,
              !messageId.isEmpty,
              let poll = timelineStore.poll(for: messageId),
              PollPresentation.isOpen(poll, now: .now),
              let selection = PollPresentation.toggledSelection(
                current: poll.localSelection,
                option: optionId,
                pollType: poll.pollType,
                optionOrder: poll.options.map(\.id)
              )
        else { return }
        let previous = timelineStore.pendingPollSelection(forMessageId: messageId)
        timelineStore.setPendingPollSelection(selection, forMessageId: messageId)
        Haptics.tap()
        do {
            let client = try appState.currentMarmotClient()
            _ = try await client.castPollVote(
                accountRef: accountRef,
                groupIdHex: group.groupIdHex,
                pollEventId: messageId,
                optionIds: selection
            )
        } catch {
            // A newer tap owns the overlay; only roll back our own.
            if timelineStore.pendingPollSelection(forMessageId: messageId) == selection {
                timelineStore.setPendingPollSelection(previous, forMessageId: messageId)
            }
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Vote failed"), error: error))
        }
    }

    var canReadReports: Bool {
        moderationAccountRef != nil && appState?.activeAccountRef == moderationAccountRef
            && !groupDisplay.isDirectMessage
    }

    /// Shows Report in the message menu: a group report, a report to the
    /// White Noise team, or both.
    func canReport(_ message: AppMessageRecordFfi) -> Bool {
        canReportToGroup(message) || canReportToDeveloper(message)
    }

    /// Group members see a group report, so a direct chat has none: it would
    /// go only to the person being reported.
    func canReportToGroup(_ message: AppMessageRecordFfi) -> Bool {
        moderationAccountRef != nil && appState?.activeAccountRef == moderationAccountRef
            && canSendMessages && !groupDisplay.isDirectMessage
            && canonicalDeleteRecord(for: message) != nil
            && !isDeleted(message.messageIdHex)
    }

    func canReportToDeveloper(_ message: AppMessageRecordFfi) -> Bool {
        ModerationReportSender.isAvailable(appState)
            && moderationAccountRef != nil && appState?.activeAccountRef == moderationAccountRef
            && MessageModerationPolicy.isOtherAuthor(
                direction: message.direction,
                sender: message.sender,
                myAccountId: myAccountId,
                isDeleted: isDeleted(message.messageIdHex)
            )
    }

    /// Blocking needs no report destination; only "Block and Report" does.
    func canBlockAuthor(of message: AppMessageRecordFfi) -> Bool {
        moderationAccountRef != nil && appState?.activeAccountRef == moderationAccountRef
            && MessageModerationPolicy.isOtherAuthor(
                direction: message.direction,
                sender: message.sender,
                myAccountId: myAccountId,
                isDeleted: isDeleted(message.messageIdHex)
            )
    }

    var canBlockAndReport: Bool { ModerationReportSender.isAvailable(appState) }

    var canModerateReports: Bool {
        moderationAccountRef != nil && appState?.activeAccountRef == moderationAccountRef
            && canSendMessages && isSelfAdmin && !groupDisplay.isDirectMessage
    }

    func deleteCapability(for message: AppMessageRecordFfi) -> MessageDeleteCapability {
        guard let canonical = canonicalDeleteRecord(for: message) else {
            return .unavailable
        }
        let hasActiveAccount = appState?.activeAccountRef?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty == false
        return MessageDeletePolicy.capability(
            isDirectMessage: groupDisplay.isDirectMessage,
            isMine: isMessageMine(canonical),
            isSelfAdmin: isSelfAdmin,
            localDeleteSupported: hasActiveAccount,
            remoteDeleteSupported: hasActiveAccount && canSendMessages,
            isDeleted: isDeleted(canonical.messageIdHex),
            isHidden: timelineStore.isHidden(canonical.messageIdHex)
        )
    }

    private func canonicalDeleteRecord(for message: AppMessageRecordFfi) -> AppMessageRecordFfi? {
        // Message ids are 32-byte nostr event ids and stay strictly
        // validated; group ids are opaque engine hex (16 bytes today) and
        // must not be forced through the 32-byte gate.
        guard let messageId = Hex.normalized32Bytes(message.messageIdHex),
              let canonical = timelineStore.record(for: messageId),
              let canonicalGroupId = Hex.normalizedGroupIdHex(canonical.groupIdHex),
              let currentGroupId = Hex.normalizedGroupIdHex(group.groupIdHex),
              canonicalGroupId == currentGroupId
        else { return nil }
        return canonical
    }

    /// Committed-but-undelivered rows retry via group convergence (any
    /// content). A failed transient row (nothing committed) retries its text,
    /// or its media while the row still holds the staged bytes.
    func canRetryFailedSend(rowId: String) -> Bool {
        if timelineStore.undeliveredDurableMessageId(rowId: rowId) != nil { return true }
        guard let record = timelineStore.failedTransientRecord(rowId: rowId) else { return false }
        return FailedSendRetry.payload(
            record: record,
            staged: timelineStore.mediaProjections.pending(forRowId: rowId)
        ) != nil
    }

    /// Failed transient rows are dropped outright; a committed undelivered
    /// row is part of group history, so its Delete hides it locally instead.
    func canDiscardFailedSend(rowId: String) -> Bool {
        timelineStore.failedTransientRecord(rowId: rowId) != nil
            || timelineStore.undeliveredDurableMessageId(rowId: rowId) != nil
    }

    func retryFailedSend(rowId: String) async {
        if let messageIdHex = timelineStore.undeliveredDurableMessageId(rowId: rowId) {
            guard durableRetryOperations.isOnline() else {
                appState?.present(.warning(L10n.string("You're offline. Try again once you're connected.")))
                return
            }
            guard let appState, let accountRef = appState.activeAccountRef else { return }
            guard let client = try? appState.currentMarmotClient() else {
                appState.present(.error(L10n.string("Send failed")))
                return
            }
            guard let retryState = timelineStore.durableRowStatusBeforeRetry(
                messageIdHex: messageIdHex
            ) else { return }
            // Immediate feedback: the retry can legitimately take several
            // seconds while relays finish reconnecting after the network
            // change that stranded the message in the first place.
            timelineStore.setDurableRowStatus(.sending, messageIdHex: messageIdHex)
            defer {
                timelineStore.restoreDurableRowStatusAfterRetry(
                    retryState,
                    messageIdHex: messageIdHex
                )
            }
            // Relay recovery is otherwise tied to app-foreground activation,
            // and a retry after a network change is exactly when the pool is
            // still down — pump the account workers first, like foregrounding
            // does.
            try? await durableRetryOperations.catchUp(client)
            guard !Task.isCancelled else { return }
            // Re-drives the already-committed message to the relays —
            // re-sending the text would mint a duplicate bubble. A publish
            // into a still-reconnecting relay pool THROWS, so each attempt
            // catches and the window keeps retrying past those errors.
            var delivered = false
            var lastFailure: Toast?
            retryLoop: for attempt in 0..<6 {
                if attempt > 0 {
                    do {
                        try await durableRetryOperations.sleep(2_500_000_000)
                    } catch {
                        return
                    }
                }
                do {
                    let summary = try await durableRetryOperations.converge(
                        client,
                        accountRef,
                        group.groupIdHex
                    )
                    if summary.published > 0 {
                        delivered = true
                        break
                    }
                    lastFailure = nil
                } catch is CancellationError {
                    return
                } catch {
                    lastFailure = UserFacingError.toast(title: L10n.string("Send failed"), error: error)
                    switch DurableConvergenceRetryPolicy.action(for: error) {
                    case .retry:
                        continue
                    case .refreshBeforeRetry:
                        // The worker may have completed, so this isn't a failure
                        // to report. Pull authoritative state before another
                        // idempotent convergence attempt.
                        lastFailure = nil
                        await durableRetryOperations.refresh(self)
                        guard !Task.isCancelled else { return }
                        if timelineStore.undeliveredDurableMessageId(rowId: rowId) == nil {
                            delivered = true
                            break retryLoop
                        }
                    case .stop:
                        // Repair-required groups need another member to
                        // re-admit this device; retries cannot make progress.
                        break retryLoop
                    }
                }
            }
            // The subscription may not push the healed row; pull it so the
            // bubble flips without leaving the chat.
            await durableRetryOperations.refresh(self)
            guard !Task.isCancelled, appState.activeAccountRef == accountRef else { return }
            if timelineStore.undeliveredDurableMessageId(rowId: rowId) != nil {
                if delivered {
                    // The engine acked the publish but the healed row sits
                    // outside the refreshed tail page — trust the ack.
                    timelineStore.markDurableRowDelivered(messageIdHex: messageIdHex)
                } else {
                    let status = timelineStore.restoreDurableRowStatusAfterRetry(retryState, messageIdHex: messageIdHex)
                    if lastFailure == nil, status == .sending {
                        appState.present(.warning(L10n.string("This message is still sending. Try again in a moment.")))
                    } else {
                        appState.present(lastFailure ?? .error(L10n.string("Send failed")))
                    }
                }
            }
            return
        }
        await composer.retryFailedTransientSend(rowId: rowId)
    }

    func discardFailedSend(rowId: String) {
        if let messageIdHex = timelineStore.undeliveredDurableMessageId(rowId: rowId) {
            Task { await discardDurableFailedSend(messageIdHex: messageIdHex) }
            return
        }
        composer.clearFailedRetryState(rowId: rowId)
        timelineStore.discardTransientRow(rowId: rowId)
    }

    /// MDK removes a failed own send from this device without publishing a
    /// delete nobody needs; the timeline subscription then drops the row.
    private func discardDurableFailedSend(messageIdHex: String) async {
        guard let appState, let accountRef = appState.activeAccountRef else { return }
        let record = timelineStore.durableRecord(messageIdHex: messageIdHex)
        // Read now: once the row leaves, its references can't be rebuilt reliably.
        let references = record.map { mediaItems(for: $0).compactMap(\.reference) } ?? []
        do {
            let client = try appState.currentMarmotClient()
            let result = try await client.discardFailedSend(
                accountRef: accountRef, groupIdHex: group.groupIdHex, messageIdHex: messageIdHex)
            switch result.outcome {
            case .discarded:
                // Gone from this device: purge its decrypted media; the row leaves on its own.
                let hashes = Set(result.mediaCiphertextSha256.map { $0.lowercased() })
                await MessageMediaCache.removeCachedData(forCiphertextHashes: hashes, in: references)
                Haptics.warning()
            case .stillSending:
                // The group may still publish it, so nothing changed.
                guard appState.activeAccountRef == accountRef else { return }
                appState.present(.warning(L10n.string("This message is still sending. Try again in a moment.")))
            case .notFailedSend:
                // No longer a failed send (it may have been delivered since):
                // keep the user's Delete as the local-only delete it was before.
                // That delete writes under the active account, so skip it after a switch.
                if let record, appState.activeAccountRef == accountRef { await deleteMessageForMe(record) }
            }
        } catch is CancellationError {
            return
        } catch {
            guard appState.activeAccountRef == accountRef else { return }
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't delete message"), error: error))
        }
    }

    func isMessageMine(_ message: AppMessageRecordFfi) -> Bool {
        MessageOwnership.isMine(direction: message.direction, sender: message.sender, myAccountId: myAccountId)
    }

    static func nextLiveSubscriptionRetryDelay(after delay: UInt64) -> UInt64 {
        guard delay < liveSubscriptionMaximumRetryDelayNanoseconds else {
            return liveSubscriptionMaximumRetryDelayNanoseconds
        }
        let doubled = delay.multipliedReportingOverflow(by: 2)
        guard !doubled.overflow else { return liveSubscriptionMaximumRetryDelayNanoseconds }
        return min(doubled.partialValue, liveSubscriptionMaximumRetryDelayNanoseconds)
    }

    private func stopLiveSubscriptions(preservePendingReadMarks: Bool = false) async {
        if windowRuntime != nil { windowRuntime = nil }
        windowLifetime = UUID()
        mediaPrefetcher.cancel()
        let retiringLifetime = windowLifetime
        let previous = timelineTask
        let commands = windowCommandTask
        let window = windowSubscription
        if windowSubscription != nil { windowSubscription = nil }
        windowCursor = nil
        if pageAdmission.unresolvedRevision != nil { pageAdmission = ConversationPageAdmission() }
        windowCommandTask = nil
        previous?.cancel()
        commands?.cancel()
        await window?.cancel()
        await previous?.value
        await commands?.value
        guard windowLifetime == retiringLifetime else { return }
        timelineStore.visibilityPerformance.reset()
        recovery.invalidate()
        activationReadSequence &+= 1
        if accountDevicesReadiness != nil { accountDevicesReadiness = nil }
        timelineTask?.cancel()
        timelineTask = nil
        groupStateTask?.cancel()
        groupStateTask = nil
        agentStateHydrationTask?.cancel()
        agentStateHydrationTask = nil
        agentProjectionCancellable?.cancel()
        agentProjectionCancellable = nil
        groupDetailsTask?.cancel()
        groupDetailsTask = nil
        if preservePendingReadMarks {
            readMarker.suspendPendingReadMarks()
        } else {
            readMarker.cancelPendingReadMarks()
        }
        cancelTimelineTailRefresh()
    }

    private func startLiveTimeline(accountRef: String) {
        guard let appState, appState.canUseRuntimeForLocalForegroundWork else { return }
        let groupIdHex = group.groupIdHex
        let lifetime = windowLifetime
        timelineTask = Task { [weak self, weak appState] in
            // host_timeline_open per attempt: subscription open to initial snapshot.
            var openTiming: ProductAnalyticsRecorder.Timing??
            func finishOpen(_ outcome: HostPerformanceOutcomeFfi) {
                guard let timing = openTiming else { return }
                openTiming = nil
                appState?.productAnalytics.recordStage(.timelineOpen, since: timing, outcome: outcome)
            }
            defer { finishOpen(.cancelled) }
            var retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
            while !Task.isCancelled {
                let generation = appState?.runtimeEventsGeneration
                var openedClient: ObjectIdentifier?
                do {
                    guard let appState, appState.canUseRuntimeForLocalForegroundWork,
                          appState.activeAccountRef == accountRef else { return }
                    let client = try appState.currentMarmotClient()
                    openedClient = ObjectIdentifier(client)
                    openTiming = .some(appState.productAnalytics.beginTiming())
                    let window: ConversationWindowSubscription
                    var targetUnavailable = false
                    do {
                        let target: String?
                        if self?.conversationWindow != nil {
                            if case .history(let anchor) = self?.viewportIntent { target = anchor }
                            else { target = nil }
                        } else { target = self?.openingMessageId }
                        let mode: ConversationOpenModeFfi = target != nil ? .message : (self?.conversationWindow == nil ? .automatic : .latest)
                        window = try await client.openConversationWindow(accountRef: accountRef, groupIdHex: groupIdHex,
                            mode: mode, messageIdHex: target)
                    } catch MarmotKitError.ConversationWindowMessageNotRetained {
                        targetUnavailable = true
                        window = try await client.openConversationWindow(accountRef: accountRef, groupIdHex: groupIdHex, mode: .latest)
                    }
                    guard !Task.isCancelled, self?.windowLifetime == lifetime,
                          appState.activeAccountRef == accountRef else {
                        await window.cancel()
                        return
                    }
                    self?.windowSubscription = window
                    self?.pageAdmission = ConversationPageAdmission()
                    if targetUnavailable {
                        self?.openingTargetUnavailable = true
                        self?.viewportIntent = .followingLatest
                    }
                    do {
                        let initialSnapshot = await Task.detached(priority: .utility, operation: { window.snapshot() }).value
                        finishOpen(Task.isCancelled ? .cancelled : initialSnapshot == nil ? .unavailable : .success)
                        if let initial = initialSnapshot {
                            guard !Task.isCancelled, self?.windowLifetime == lifetime,
                                  appState.activeAccountRef == accountRef else {
                                await window.cancel()
                                return
                            }
                            self?.windowCursor = ProjectionSequenceCursor(generation: initial.revision.generation, sequence: initial.revision.sequence)
                            self?.installConversationWindow(initial)
                            if appState.client === client { self?.windowRuntime = .ready(appState.runtimeGeneration) }
                        }
                        while !Task.isCancelled {
                            let next: ConversationWindowSnapshotFfi?
                            do { next = try await window.nextCancellable() }
                            catch is CancellationError { throw CancellationError() }
                            catch MarmotKitError.ConversationWindowClosed { break }
                            catch MarmotKitError.ConversationWindowWrongGeneration { break }
                            catch {
                                guard !Task.isCancelled, self?.windowLifetime == lifetime else { break }
                                self?.error = UserFacingError.message(for: error)
                                // A recoverable capture error leaves the receiver alive. A terminal
                                // worker error closes it, so the next receive returns nil and reopens.
                                continue
                            }
                            guard let snapshot = next else { break }
                            guard !Task.isCancelled, self?.windowLifetime == lifetime,
                                  appState.activeAccountRef == accountRef,
                                  appState.canUseRuntimeForLocalForegroundWork else { break }
                            self?.acceptConversationWindow(snapshot, from: window)
                            retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
                        }
                        await window.cancel()
                    } catch {
                        await window.cancel()
                        throw error
                    }
                    if self?.windowSubscription === window {
                        self?.windowSubscription = nil
                        self?.windowCursor = nil
                    }
                } catch is CancellationError {
                    return
                } catch {
                    finishOpen(.failure)
                    guard !Task.isCancelled, self?.windowLifetime == lifetime else { return }
                    self?.windowSubscription = nil
                    self?.windowCursor = nil
                    self?.timelineStore.setLoading(false)
                    self?.error = UserFacingError.message(for: error)
                    if let generation, let openedClient, let appState, appState.runtimeEventsGeneration == generation,
                       appState.activeAccountRef == accountRef, appState.client.map(ObjectIdentifier.init) == openedClient {
                        self?.windowRuntime = .failed(generation)
                    }
                }
                do { try await Task.sleep(nanoseconds: retryDelay) } catch { return }
                retryDelay = Self.nextLiveSubscriptionRetryDelay(after: retryDelay)
            }
        }
    }

    private func acceptConversationWindow(
        _ snapshot: ConversationWindowSnapshotFfi,
        from window: ConversationWindowSubscription,
        origin: AgentAutoExpandTracker.UpdateOrigin = .liveOrNewer
    ) {
        guard windowSubscription === window,
              windowCursor?.accept(generation: snapshot.revision.generation, sequence: snapshot.revision.sequence) == true else { return }
        if let previous = conversationWindow, previous.revision.generation == snapshot.revision.generation {
            let appended = ConversationLiveAppend.ids(
                previous: previous.messages.map { $0.timeline.messageIdHex },
                next: snapshot.messages.map { $0.timeline.messageIdHex },
                wasAtTail: !previous.hasMoreAfter, isAtTail: !snapshot.hasMoreAfter)
            for message in snapshot.messages where appended.contains(message.timeline.messageIdHex) {
                let record = Self.appMessageRecord(from: message.timeline)
                if record.direction == "received", MessageSemantics.isChatActivity(record) {
                    timelineStore.beginMessageVisibility(rowID: "msg:\(record.messageIdHex)", operation: .inboundMessageVisible)
                }
            }
        }
        installConversationWindow(snapshot, origin: origin)
    }

    func installConversationWindow(
        _ snapshot: ConversationWindowSnapshotFfi,
        origin: AgentAutoExpandTracker.UpdateOrigin = .liveOrNewer
    ) {
        let applyTiming = appState?.productAnalytics.beginTiming()
        defer { appState?.productAnalytics.recordStage(.timelineApply, since: applyTiming) }
        let nextIdentities = Dictionary(snapshot.identities.map { ($0.accountIdHex, $0) }, uniquingKeysWith: { _, latest in latest })
        let changedNames = Set(windowIdentities.keys).union(nextIdentities.keys).filter {
            windowIdentities[$0]?.displayName != nextIdentities[$0]?.displayName
        }
        let previousWindow = conversationWindow
        let messagesChanged = previousWindow?.messages != snapshot.messages
        if messagesChanged || !changedNames.isEmpty {
            windowWillChange?(snapshot)
        }
        if previousWindow == nil {
            initialWindowUnreadMessageId = snapshot.readState.firstUnreadMessageIdHex
            if snapshot.anchor.kind == .firstUnread || snapshot.anchor.kind == .message {
                let id = snapshot.anchor.index.flatMap { snapshot.messages.indices.contains(Int($0)) ? snapshot.messages[Int($0)].timeline.messageIdHex : nil }
                viewportIntent = .history(id)
            }
        }
        conversationWindow = snapshot
        if windowHeader != snapshot.header { windowHeader = snapshot.header }
        if windowInvitePending != snapshot.pendingConfirmation { windowInvitePending = snapshot.pendingConfirmation }
        if messagesChanged || previousWindow == nil {
            loadedOrderKeys = TimelineDownArrowPolicy.orderKeyRange(
                snapshot.messages.lazy.map { TimelineHistoryOrderKey($0.timeline) }
            )
        }
        // Only assign on change: this is observed and would invalidate the view.
        if snapshot.header.epoch != nil, lastLiveCanSend != snapshot.header.capabilities.canSend {
            lastLiveCanSend = snapshot.header.capabilities.canSend
        }
        // Mutating an observed property invalidates the whole conversation view,
        // so only touch the admission when a page is actually pending.
        if pageAdmission.unresolvedRevision != nil {
            pageAdmission.observe(snapshot.revision)
        }
        if let accountRef = appState?.activeAccountRef {
            appState?.conversationDraftStore.receiveSelection(snapshot.draft, accountRef: accountRef, groupIdHex: group.groupIdHex)
        }
        if windowIdentities != nextIdentities {
            windowIdentities = nextIdentities
        }
        let previousReactions = windowReactions
        let nextMentions = Set(snapshot.messages.compactMap { $0.references.mentionsViewer ? $0.timeline.messageIdHex : nil })
        if windowMentionsViewer != nextMentions {
            windowMentionsViewer = nextMentions
        }
        let nextReactions = Dictionary(snapshot.messages.map { ($0.timeline.messageIdHex, $0.references.reactions) }, uniquingKeysWith: { _, latest in latest })
        if windowReactions != nextReactions {
            windowReactions = nextReactions
            timelineStore.reactionProjections.prunePrepared(keeping: Set(nextReactions.keys))
            for message in snapshot.messages where previousReactions[message.timeline.messageIdHex] != message.references.reactions {
                timelineStore.reactionProjections.installPrepared(message.references.reactions,
                    target: message.timeline.messageIdHex, me: myAccountId ?? "")
            }
        }
        let nextAnchor = snapshot.anchor.index.flatMap {
            snapshot.messages.indices.contains(Int($0)) ? snapshot.messages[Int($0)].timeline.messageIdHex : nil
        }
        if windowAnchorMessageId != nextAnchor {
            windowAnchorMessageId = nextAnchor
        }
        timelineStore.applyConversationWindowPage(TimelinePageFfi(messages: snapshot.messages.map(\.timeline),
            hasMoreBefore: snapshot.hasMoreBefore, hasMoreAfter: snapshot.hasMoreAfter))
        if messagesChanged || !agentAutoExpandTracker.hasProcessedInitialWindow {
            let autoExpandRows = snapshot.messages.map { msg -> AgentAutoExpandTracker.WindowRow in
                let timeline = msg.timeline
                return AgentAutoExpandTracker.WindowRow(
                    messageIdHex: timeline.messageIdHex,
                    sender: timeline.sender,
                    direction: timeline.direction,
                    kind: timeline.kind,
                    timelineAt: timeline.timelineAt,
                    hasAgentItem: timeline.agentItem != nil,
                    tags: timeline.tags
                )
            }
            let autoExpandedIds = agentAutoExpandTracker.observe(
                rows: autoExpandRows,
                readState: AgentAutoExpandTracker.ReadState(snapshot.readState),
                origin: origin,
                myAccountId: myAccountId,
                knownOffWindowAgentIds: timelineStore.offWindowAgentAccountIds
            )
            if !autoExpandedIds.isEmpty {
                var nextExpanded = expandedBodies
                for messageId in autoExpandedIds {
                    nextExpanded.insert(rowID: timelineStore.displayID(for: messageId), messageID: messageId)
                }
                if nextExpanded != expandedBodies {
                    expandedBodies = nextExpanded
                }
            }
        }
        readMarker.seedFlushedWatermark(
            messageIdHex: snapshot.readState.lastReadMessageIdHex,
            unreadCount: snapshot.readState.unreadCount,
            firstUnreadMessageIdHex: snapshot.readState.firstUnreadMessageIdHex,
            hasMoreAfter: snapshot.hasMoreAfter
        )
        if !changedNames.isEmpty {
            let affected = Set(snapshot.messages.compactMap { message -> String? in
                let references = message.references
                let identities = Set(references.mentions + references.replyMentions + [references.sender, references.replyAuthor].compactMap { $0 })
                return references.system != nil || !identities.isDisjoint(with: changedNames) ? message.timeline.messageIdHex : nil
            })
            refreshProfileDependentTimelineProjections(affectedMessageIDs: affected) { messageID in
                // New page rows update the count without interrupting the scroll that loaded them.
                affected.contains(messageID) && previousWindow?.messages.contains { $0.timeline.messageIdHex == messageID } == true
            }
        }
        if error != navigationFailure {
            error = navigationFailure
        }
        windowDidChange?()
    }

    func displayID(for messageID: String) -> String { timelineStore.displayID(for: messageID) }
    func protocolID(forDisplayID id: String) -> String? { timelineStore.protocolID(forDisplayID: id) }

    func reportConversationViewport(atTail: Bool, visibleRowID: String?) {
        if atTail && !hasMoreAfter {
            if viewportIntent != .followingLatest { followConversationLatest() }
        } else if let id = visibleRowID.flatMap({ protocolID(forDisplayID: $0) }) {
            setVisibleConversationAnchor(id)
        }
    }

    func setVisibleConversationAnchor(_ messageId: String) {
        guard conversationWindow?.messages.contains(where: { $0.timeline.messageIdHex == messageId }) == true else { return }
        let wasFollowing = viewportIntent == .followingLatest
        if !wasFollowing, latestAnchorIntent == messageId { return }
        navigationFailure = nil
        viewportIntent = .history(messageId)
        latestAnchorIntent = messageId
        guard wasFollowing || messageId != windowAnchorMessageId else { return }
        enqueueConversationCommand(.anchor(messageId))
    }

    /// True when the window is already pinned to the live tail, so asking MDK to
    /// return to latest would change nothing.
    var isFollowingConversationLatest: Bool {
        !ConversationLatestIntent.needsLatestCommand(
            hasWindow: conversationWindow != nil,
            intent: viewportIntent,
            hasMoreAfter: hasMoreAfter,
            pendingAnchorIntent: latestAnchorIntent,
            navigationFailed: navigationFailure != nil
        )
    }

    func expandBody(rowID: String, messageID: String) {
        expandedBodies.insert(rowID: rowID, messageID: messageID)
    }

    func followConversationLatest() {
        // A redundant `returnToLatest` contends with the same window handle the
        // subscription delivers through, which delays the projection carrying a
        // row we may have just staged. See `ConversationLatestIntent`.
        guard !isFollowingConversationLatest else { return }
        navigationFailure = nil
        viewportIntent = .followingLatest
        navigationIntentRevision &+= 1
        latestAnchorIntent = nil
        enqueueConversationCommand(.latest)
    }

    func returnConversationToLatest() async {
        followConversationLatest()
        await windowCommandTask?.value
    }

    /// A queued window command outlives the cancelled task that awaited it, so a
    /// newly chosen target has to retire it even when that target needs no command.
    func supersedePendingConversationNavigation() {
        navigationIntentRevision &+= 1
    }

    func jumpToConversationMessage(_ messageId: String) async {
        navigationFailure = nil
        viewportIntent = .history(messageId)
        navigationIntentRevision &+= 1
        latestAnchorIntent = nil
        enqueueConversationCommand(.jump(messageId))
        await windowCommandTask?.value
    }

    private func enqueueConversationCommand(_ command: ConversationWindowCommand) {
        guard let window = windowSubscription else { return }
        let account = appState?.activeAccountRef
        let intentRevision = navigationIntentRevision
        let previous = windowCommandTask
        windowCommandTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            // host_timeline_page: one page request through MDK's result; installing it is timeline_apply.
            var pageTiming: ProductAnalyticsRecorder.Timing??
            if case .page = command { pageTiming = .some(self.appState?.productAnalytics.beginTiming()) }
            var pageOutcome = HostPerformanceOutcomeFfi.cancelled
            defer {
                if let timing = pageTiming {
                    self.appState?.productAnalytics.recordStage(.timelinePage, since: timing, outcome: pageOutcome)
                }
            }
            var attemptedRevision: ConversationWindowRevisionFfi?
            let result = await ConversationCommandRunner.run(isCurrent: {
                guard self.windowSubscription === window, self.appState?.activeAccountRef == account,
                      self.navigationIntentRevision == intentRevision else { return false }
                if case .page = command, self.isAwaitingPageCompletion { return false }
                if case .anchor(let id) = command {
                    return self.latestAnchorIntent == id
                        && self.conversationWindow?.messages.contains(where: { $0.timeline.messageIdHex == id }) == true
                }
                return true
            }, revision: { self.conversationWindow?.revision }, waitForUpdate: { revision in
                // snapshot() is take-once; only the receiver consumes replacements.
                for _ in 0..<20 {
                    guard !Task.isCancelled, self.windowSubscription === window,
                          self.conversationWindow?.revision == revision else { return }
                    do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                }
            }, execute: { revision in
                attemptedRevision = revision
                return try await command.execute(on: window, revision: revision)
            })
            switch result {
            case .applied: pageOutcome = .success
            case .superseded: pageOutcome = .cancelled
            case .awaitingProjection: pageOutcome = .unavailable
            case .rejected: pageOutcome = .failure
            }
            guard !Task.isCancelled, self.windowSubscription === window else { return }
            switch result {
            case .applied(let snapshot):
                let origin: AgentAutoExpandTracker.UpdateOrigin
                switch command {
                case .latest:
                    self.navigationFailure = nil
                    origin = .liveOrNewer
                case .jump:
                    self.navigationFailure = nil
                    origin = .olderOrJump
                case .page(.older):
                    origin = .olderOrJump
                case .page(.newer), .anchor:
                    origin = .liveOrNewer
                }
                self.acceptConversationWindow(snapshot, from: window, origin: origin)
            case .superseded: break
            case .awaitingProjection(let error):
                if case .page = command, let attemptedRevision {
                    self.pageAdmission.awaitCompletion(of: attemptedRevision, installed: self.conversationWindow?.revision)
                }
                self.error = UserFacingError.message(for: error)
            case .rejected(let error):
                if case .anchor(let id) = command, self.latestAnchorIntent == id { self.latestAnchorIntent = nil }
                self.error = UserFacingError.message(for: error)
                switch error {
                case MarmotKitError.ConversationWindowStale, MarmotKitError.ConversationWindowAnchorOutside:
                    self.paginationRetryToken &+= 1
                case MarmotKitError.ConversationWindowMessageNotRetained:
                    self.error = L10n.string("Message unavailable")
                default: break
                }
                switch command {
                case .latest, .jump: self.navigationFailure = self.error
                case .anchor, .page: break
                }
            }
        }
    }

    private func startLiveGroupState(accountRef: String) {
        guard let appState, appState.canUseRuntimeForForegroundWork else { return }
        let groupIdHex = group.groupIdHex
        groupStateTask = Task { [weak self, weak appState] in
            var retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
            while !Task.isCancelled {
                do {
                    guard let appState, appState.canUseRuntimeForForegroundWork else { return }
                    let client = try appState.currentMarmotClient()
                    let groupSub = try await client.subscribeGroupState(
                        accountRef: accountRef,
                        groupIdHex: groupIdHex
                    )
                    guard !Task.isCancelled,
                          appState.canUseRuntimeForForegroundWork
                    else { return }
                    if let initial = await client.groupStateSubscriptionSnapshot(groupSub) {
                        guard !Task.isCancelled,
                              appState.canUseRuntimeForForegroundWork
                        else { return }
                        self?.applyGroupRecord(initial)
                    }
                    await self?.recovery.refresh(using: appState, groupID: groupIdHex)
                    await self?.refreshAccountDevicesActivation()
                    for await record in SubscriptionDriver.groupState(groupSub) {
                        guard !Task.isCancelled,
                              appState.canUseRuntimeForForegroundWork
                        else { return }
                        retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
                        await self?.applyGroupUpdate(record)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.error = UserFacingError.message(for: error)
                }
                guard !Task.isCancelled,
                      appState?.canUseRuntimeForForegroundWork == true
                else { return }
                do {
                    try await Task.sleep(nanoseconds: retryDelay)
                } catch {
                    return
                }
                retryDelay = Self.nextLiveSubscriptionRetryDelay(after: retryDelay)
            }
        }
    }

    private func startDeferredGroupDetails(accountRef: String) {
        guard let appState, appState.canUseRuntimeForForegroundWork else { return }
        let groupIdHex = group.groupIdHex
        groupDetailsTask = Task { [weak self, weak appState] in
            guard let self,
                  let appState,
                  appState.canUseRuntimeForForegroundWork
            else { return }
            if await self.refreshGroupManagement() {
                return
            }
            guard !Task.isCancelled,
                  appState.canUseRuntimeForForegroundWork
            else { return }
            do {
                let client = try appState.currentMarmotClient()
                let roster = try await client.groupRoster(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex
                )
                self.applyGroupRoster(roster)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = UserFacingError.message(for: error)
            }
        }
    }

    func refreshTimelineTail() async {
        guard !usesConversationWindow, let request = timelineTailRefreshRequest() else { return }
        do {
            let page = try await Self.timelineTailPage(for: request)
            guard !Task.isCancelled else { return }
            applyTimelineTailRefreshPageIfCurrent(page, request: request)
        } catch { }
    }

    func refreshTimelineWindowAfterLocalPrune() async {
        if usesConversationWindow {
            // Reopen around the retained viewport after explicit local deletion.
            openingMessageId = windowAnchorMessageId
            await start()
            return
        }
        guard let request = timelineTailRefreshRequest() else { return }
        do {
            let page = try await Self.timelineTailPage(for: request)
            guard !Task.isCancelled, appState?.activeAccountRef == request.accountRef else { return }
            applyTimelinePage(page, placement: .window)
        } catch { }
    }

    private func scheduleTimelineTailRefresh() {
        guard !usesConversationWindow else { return }
        guard let request = timelineTailRefreshRequest() else {
            cancelTimelineTailRefresh()
            return
        }
        scheduleTimelineTailRefresh { [weak self] in
            do {
                let page = try await Self.timelineTailPage(for: request)
                guard !Task.isCancelled else { return }
                self?.applyTimelineTailRefreshPageIfCurrent(page, request: request)
            } catch {
                // Timeline subscription remains the primary live path.
            }
        }
    }

    private func scheduleTimelineTailRefresh(operation: @escaping TimelineTailRefreshOperation) {
        let id = UUID()
        tailRefreshTask.install(id, Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            self?.tailRefreshTask.finish(id)
        })
    }

    private func cancelTimelineTailRefresh() {
        tailRefreshTask.cancel()
    }

    private func timelineTailRefreshRequest() -> TimelineTailRefreshRequest? {
        guard let appState, let accountRef = appState.activeAccountRef else { return nil }
        do {
            return TimelineTailRefreshRequest(
                client: try appState.currentMarmotClient(),
                accountRef: accountRef,
                groupIdHex: group.groupIdHex
            )
        } catch {
            return nil
        }
    }

    private static func timelineTailPage(for request: TimelineTailRefreshRequest) async throws -> TimelinePageFfi {
        try await request.client.timelineMessages(
            accountRef: request.accountRef,
            query: TimelineMessageQueryFfi(
                groupIdHex: request.groupIdHex,
                search: nil,
                sender: nil,
                since: nil,
                until: nil,
                cursorGroupId: nil,
                before: nil,
                beforeMessageId: nil,
                after: nil,
                afterMessageId: nil,
                limit: Self.timelinePageLimit
            )
        )
    }

    private func applyTimelineTailRefreshPageIfCurrent(
        _ page: TimelinePageFfi,
        request: TimelineTailRefreshRequest
    ) {
        guard appState?.activeAccountRef == request.accountRef,
              group.groupIdHex == request.groupIdHex else { return }
        applyTimelinePage(page, placement: .tailRefresh)
    }

    func loadOlderTimelinePage() async {
        guard !isLocallyReset, !isAwaitingPageCompletion, hasMoreBefore, !isLoadingOlder, windowSubscription != nil else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        enqueueConversationCommand(.page(.older))
        await windowCommandTask?.value
    }

    /// Goes to the newest message that can be shown when every loaded one is
    /// hidden, for example because someone you blocked wrote them. Rows ask for
    /// older pages themselves, but here there are none. The pages are read
    /// beside the window, so new messages keep appearing in the meantime.
    func lookForOlderVisibleMessage(pages: Int = TimelineInitialTargetPolicy.maximumHistoryPages) async {
        await returnConversationToLatest()
        for _ in 0..<pages {
            guard timeline.isEmpty, error == nil, !Task.isCancelled else { return }
            let loaded = conversationWindow?.messages.first?.timeline
            guard let before = olderSearchPosition ?? loaded.map({ ($0.timelineAt, $0.messageIdHex) }),
                  let page = try? await timelinePage(before: before) else { break }
            guard timeline.isEmpty, error == nil, !Task.isCancelled else { return }
            let found = timelineStore.newestVisibleRecord(in: page)
            guard let reached = found ?? (page.hasMoreBefore ? page.messages.first : nil) else {
                olderSearch = .finished
                return
            }
            olderSearchPosition = (reached.timelineAt, reached.messageIdHex)
            guard let found else { continue }
            await jumpToConversationMessage(found.messageIdHex)
            guard timeline.isEmpty else {
                olderSearchPosition = nil
                return
            }
            // Its neighbors there hide it after all.
            await returnConversationToLatest()
        }
        olderSearch = .paused
    }

    func resumeLookingForOlder() {
        olderSearch = .looking
    }

    private func timelinePage(before: (timelineAt: UInt64, messageIdHex: String)) async throws -> TimelinePageFfi {
        guard let appState, let accountRef = appState.activeAccountRef else { throw CancellationError() }
        return try await appState.currentMarmotClient().timelineMessages(
            accountRef: accountRef,
            query: TimelineMessageQueryFfi(
                groupIdHex: group.groupIdHex, search: nil, sender: nil, since: nil, until: nil, cursorGroupId: nil,
                before: before.timelineAt, beforeMessageId: before.messageIdHex, after: nil, afterMessageId: nil,
                limit: 100))
    }

    func loadNewerTimelinePage() async {
        guard !isLocallyReset, !isAwaitingPageCompletion, hasMoreAfter, !isLoadingNewer, windowSubscription != nil else { return }
        isLoadingNewer = true
        defer { isLoadingNewer = false }
        enqueueConversationCommand(.page(.newer))
        await windowCommandTask?.value
    }

    static func appMessageRecord(from record: TimelineMessageRecordFfi) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: record.messageIdHex,
            direction: record.direction,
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
            recordedAt: record.timelineAt,
            receivedAt: record.receivedAt,
            invalidated: record.invalidationStatus != nil
        )
    }

    /// Builds the canonical timeline ordering from an arbitrary set of rows:
    /// sort by `timelineItemComesBefore` (timestamp, then id), then pull replies
    /// directly under their parent via `normalizedReplyOrdering`. Both the full
    /// `rebuildTimeline()` and the incremental single-row upsert path go through
    /// here so they can never diverge — incrementally inserting into the already
    /// reply-normalized (non-monotonic) array and binary-searching it produced an
    /// order that disagreed with a full rebuild (#202).
    static func normalizedTimeline(
        from items: [TimelineItem],
        replyTargetId: (AppMessageRecordFfi) -> String?
    ) -> [TimelineItem] {
        var sorted = items
        sorted.sort(by: timelineItemComesBefore)
        return normalizedReplyOrdering(sorted, replyTargetId: replyTargetId)
    }

    private static func timelineItemComesBefore(_ lhs: TimelineItem, _ rhs: TimelineItem) -> Bool {
        if lhs.timestamp == rhs.timestamp {
            return lhs.id < rhs.id
        }
        return lhs.timestamp < rhs.timestamp
    }

    static func normalizedReplyOrdering(
        _ items: [TimelineItem],
        replyTargetId: (AppMessageRecordFfi) -> String?
    ) -> [TimelineItem] {
        var messageIds: Set<String> = []
        for item in items {
            guard let messageId = messageId(in: item) else { continue }
            messageIds.insert(messageId)
        }
        guard !messageIds.isEmpty else { return items }

        var ordered: [TimelineItem] = []
        ordered.reserveCapacity(items.count)
        var emittedMessageIds: Set<String> = []
        var deferredRepliesByParentId: [String: [TimelineItem]] = [:]

        func appendDrainingDeferredReplies(from root: TimelineItem) {
            var stack = [root]
            while let item = stack.popLast() {
                ordered.append(item)
                guard let messageId = Self.messageId(in: item) else { continue }
                emittedMessageIds.insert(messageId)

                let deferredReplies = deferredRepliesByParentId.removeValue(forKey: messageId) ?? []
                for deferred in deferredReplies.reversed() {
                    guard let deferredId = Self.messageId(in: deferred),
                          !emittedMessageIds.contains(deferredId)
                    else { continue }
                    stack.append(deferred)
                }
            }
        }

        for item in items {
            guard case .message(let record, _) = item.kind,
                  let childId = Self.messageId(in: item),
                  let parentId = replyTargetId(record),
                  parentId != childId,
                  messageIds.contains(parentId),
                  !emittedMessageIds.contains(parentId)
            else {
                appendDrainingDeferredReplies(from: item)
                continue
            }

            deferredRepliesByParentId[parentId, default: []].append(item)
        }

        if !deferredRepliesByParentId.isEmpty {
            for item in items {
                guard let messageId = Self.messageId(in: item),
                      !emittedMessageIds.contains(messageId)
                else { continue }
                appendDrainingDeferredReplies(from: item)
            }
        }

        return ordered
    }

    static func messageId(in item: TimelineItem) -> String? {
        guard case .message(let record, _) = item.kind,
              !record.messageIdHex.isEmpty
        else { return nil }
        return record.messageIdHex
    }

    private var oldestLoadedTimelineMessageId: String? {
        timeline.lazy.compactMap(Self.messageId(in:)).first
    }

    private var newestLoadedTimelineMessageId: String? {
        timeline.lazy.compactMap(Self.messageId(in:)).last
    }

    struct SearchRowContext: Equatable {
        let showsIdentity: Bool
        let accountID: String?
        let unreadDividerID: String?
        let showsDebugStyle: Bool
        let showsLinkPreviews: Bool
        let appLanguage: String
    }

    var searchRowContext: SearchRowContext {
        SearchRowContext(
            showsIdentity: !groupDisplay.isDirectMessage,
            accountID: myAccountId,
            unreadDividerID: visibleUnreadDividerID,
            showsDebugStyle: appState?.streamingDebugEnabled == true,
            showsLinkPreviews: LinkPreviewSettingsStore.shared.showsPreviews,
            appLanguage: AppLanguage.current.rawValue
        )
    }

    func clusterAtUnreadBoundary(for item: TimelineItem) -> MessageClusterPresentation {
        let index = visibleUnreadDividerID.flatMap { timelineStore.timelineIndex(forMessageIdHex: $0) }
        return messageClusterPresentation(for: item).atUnreadBoundary(rowID: item.id, timeline: timeline, firstUnreadIndex: index)
    }

    @ObservationIgnored private var searchEntriesCache: (
        generation: Int,
        context: SearchRowContext,
        entries: [ConversationSearchEntry],
        hasSearchableAttachmentsOrPreviews: Bool
    )?

    /// Haystack rows for in-conversation search, memoized by
    /// `timelineProjectionGeneration`. Search recomputes matches on every
    /// keystroke, and the flattened haystack only changes when the projection
    /// does, so caching it avoids re-flattening every previewable row (a
    /// budgeted markdown AST walk) on the typing hot path.
    private func searchableTimelineEntries() -> [ConversationSearchEntry] {
        let generation = timelineProjectionGeneration
        let context = searchRowContext
        if searchEntriesCache?.generation != generation || searchEntriesCache?.context != context {
            let entries = computeSearchableTimelineEntries(in: context)
            let hasSearchableAttachmentsOrPreviews = entries.contains {
                !$0.contactAttachmentIDs.isEmpty || $0.previewURL != nil
            }
            searchEntriesCache = (generation, context, entries, hasSearchableAttachmentsOrPreviews)
        }
        guard let cache = searchEntriesCache else { return [] }
        guard cache.hasSearchableAttachmentsOrPreviews else { return cache.entries }
        return cache.entries.map { entry in
            guard !entry.contactAttachmentIDs.isEmpty || entry.previewURL != nil else { return entry }
            var enriched = entry
            enriched.labels += entry.contactAttachmentIDs.flatMap { search.displayedContactLabels(for: $0) }
            if let url = entry.previewURL, let accountID = context.accountID,
               let metadata = LinkPreviewLoader.cachedMetadata(for: .init(accountID: accountID, url: url)) {
                enriched.labels += [metadata.title, metadata.summary, LinkPreviewCardContent.host(for: url)].compactMap { $0 }
            }
            return enriched
        }
    }

    func timelineDayHeadings(
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> TimelineDayHeadingsProjection {
        daySectionProjections.headingsProjection(
            for: timeline,
            generation: timelineProjectionGeneration,
            calendar: calendar,
            locale: locale
        )
    }

    func agentEventDisplay(for item: TimelineItem) -> AgentEventPresentation.Display? {
        timelineStore.agentEventDisplay(for: item)
    }

    func agentItemProjection(forMessageId messageIdHex: String) -> AgentItemProjection? {
        timelineStore.agentItemProjection(forMessageId: messageIdHex)
    }

    func subagentThreadSummary(forTaskMessageId taskMessageIdHex: String) -> AgentSubagentThreadSummary? {
        timelineStore.subagentThreadSummary(forTaskMessageId: taskMessageIdHex)
    }

    func subagentThreadItems(forTaskMessageId taskMessageIdHex: String) -> [TimelineItem] {
        timelineStore.subagentThreadItems(forTaskMessageId: taskMessageIdHex)
    }

    var agentChatParticipants: [AgentChatParticipant] {
        let pendingRevision = agentInteractions.pendingRevision
        guard timelineStore.hasAgentContent || !agentInteractions.pendingByKey.isEmpty else { return [] }
        let generation = timelineProjectionGeneration
        let twoPerson = isTwoPersonChat
        if let cached = agentParticipantsCache,
           cached.timelineGeneration == generation,
           cached.pendingRevision == pendingRevision,
           cached.isTwoPersonChat == twoPerson {
            return cached.participants
        }
        let built = timelineStore.agentChatParticipants(
            pendingRequests: Array(agentInteractions.pendingByKey.values),
            isTwoPersonChat: twoPerson
        )
        agentParticipantsCache = (generation, pendingRevision, twoPerson, built)
        return built
    }

    /// Primary participant driving the bottom activity bar (prefers one with a
    /// running turn, then one with waiting interactions, then latest session).
    var primaryAgentParticipant: AgentChatParticipant? {
        let participants = agentChatParticipants
        if let running = participants.last(where: { $0.runningTurn != nil }) {
            return running
        }
        if let waiting = participants.last(where: { !$0.waitingInteractions.isEmpty }) {
            return waiting
        }
        if let withSession = participants.last(where: { $0.session != nil }) {
            return withSession
        }
        return participants.last
    }

    var allWaitingAgentInteractions: [AgentWaitingInteraction] {
        agentChatParticipants.flatMap(\.waitingInteractions)
    }

    var activeRunningAgentTurns: [AgentItemProjection] {
        agentChatParticipants.compactMap(\.runningTurn)
    }

    var activeRunningAgentSubagents: [AgentActiveSubagent] {
        agentChatParticipants.flatMap(\.activeSubagents)
    }

    func waitingForText(for projection: AgentItemProjection, isApproval: Bool) -> String? {
        guard let rights = sessionRights(forAgent: projection.sender) else { return nil }
        let holders = isApproval ? rights.approve : rights.prompt
        return AgentRightsPresentation.waitingForText(
            holders: holders,
            myAccountId: myAccountId,
            displayName: { self.windowDisplayName(for: $0) },
            isApproval: isApproval
        )
    }

    func agentSlashCommandSessionToken(
        for draft: String,
        selectionUTF16: NSRange?
    ) -> String? {
        let sources = eligibleAgentSlashCommandSources()
        guard let session = activeAgentSlashCommandSession(
            for: draft,
            selectionUTF16: selectionUTF16,
            sources: sources
        ) else {
            return nil
        }
        let account = appState?.activeAccountRef ?? ""
        let addressed = session.addressedAgentAccountIdHex ?? ""
        return "\(account)|\(group.groupIdHex)|\(addressed)|/\(session.query)"
    }

    func agentSlashCommandCandidates(
        for draft: String,
        selectionUTF16: NSRange?
    ) -> [AgentSlashCommandCandidate] {
        let sources = eligibleAgentSlashCommandSources()
        guard !sources.isEmpty,
              let session = activeAgentSlashCommandSession(
                  for: draft,
                  selectionUTF16: selectionUTF16,
                  sources: sources
              ) else {
            return []
        }
        let multiAgent = isMultiAgentChat(sources: sources)
        return AgentSlashCommandQuery.candidates(
            from: sources,
            matching: session.query,
            addressedAgentAccountIdHex: session.addressedAgentAccountIdHex,
            showsAgentName: multiAgent
        )
    }

    func applyAgentSlashCommand(
        _ candidate: AgentSlashCommandCandidate,
        to draft: inout String,
        selectionUTF16: NSRange?
    ) -> Int? {
        let sources = eligibleAgentSlashCommandSources()
        guard let session = activeAgentSlashCommandSession(
            for: draft,
            selectionUTF16: selectionUTF16,
            sources: sources
        ) else {
            return nil
        }
        let candidateKey = candidate.agentAccountIdHex.lowercased()
        // Reject stale candidate taps if the leading mention addresses a different agent
        // or the agent is no longer eligible in this conversation.
        if let addressed = session.addressedAgentAccountIdHex, addressed != candidateKey {
            return nil
        }
        guard let matchedSource = sources.first(where: { $0.agentAccountIdHex.lowercased() == candidateKey }) else {
            return nil
        }

        let explicitDisplayName: String? = if session.addressedAgentAccountIdHex == nil,
                                              isMultiAgentChat(sources: sources) {
            matchedSource.agentDisplayName
        } else {
            nil
        }

        let oldDraft = draft
        let result = AgentSlashCommandQuery.replacing(
            session: session,
            in: oldDraft,
            with: candidate.name,
            explicitAgentDisplayName: explicitDisplayName,
            explicitAgentAccountIdHex: candidate.agentAccountIdHex
        )
        draft = result.text

        let candidateNpub = IdentityPresentation.canonicalNpub(accountIdHex: candidate.agentAccountIdHex) ?? ""
        var leadingMention: (displayName: String, npub: String)?
        if let insertedName = result.insertedLeadingMentionDisplayName, !candidateNpub.isEmpty {
            leadingMention = (insertedName, candidateNpub)
        } else if session.addressedAgentAccountIdHex == candidateKey,
                  !candidateNpub.isEmpty,
                  !mentionController.selectedMentions.contains(where: { $0.utf16Location == 0 }),
                  NostrMentionScanner.canonicalNpub(in: result.text, at: result.text.startIndex) == nil {
            // If the user free-typed `@DisplayName /cmd` (any casing) without picking from
            // the `@` menu, bind that exact leading token to the selected agent's npub so
            // ComposerMentionCanonicalizer serializes it reliably on send.
            let nsResult = result.text as NSString
            let safeStart = min(max(0, session.tokenStartUTF16), nsResult.length)
            let leadingSlice = nsResult.substring(to: safeStart)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if leadingSlice.hasPrefix("@") {
                let typedName = String(leadingSlice.dropFirst())
                if !typedName.isEmpty {
                    leadingMention = (typedName, candidateNpub)
                }
            }
        }
        mentionController.applyProgrammaticReplacement(
            replacedRangeUTF16: result.replacedRangeUTF16,
            replacementUTF16Length: result.replacementUTF16Length,
            leadingMention: leadingMention,
            from: oldDraft,
            to: result.text
        )
        return result.caretUTF16Location
    }

    private func activeAgentSlashCommandSession(
        for draft: String,
        selectionUTF16: NSRange?,
        sources: [AgentSlashCommandQuery.SourceSession]
    ) -> AgentSlashCommandQuery.Session? {
        guard AgentSlashCommandQuery.mightContainActiveToken(in: draft) else { return nil }
        let selectedMentions = mentionController.captureDraftState(for: draft).selectedMentions
        var leadingCandidates: [AgentSlashCommandQuery.LeadingMentionCandidate] = []
        var seenAccounts: Set<String> = []
        for source in sources {
            let key = source.agentAccountIdHex.lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(accountIdHex: key, displayName: source.agentDisplayName))
            }
        }
        // Include non-agent members as well so free-typing `@Human /cmd` resolves
        // to that member and returns no agent commands instead of falling back.
        for member in groupMemberDetails where !member.isSelf {
            let key = GroupMemberDetailsPresentation.profileAccountIdHex(for: member).lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(
                    accountIdHex: key,
                    displayName: windowDisplayName(for: key)
                ))
            }
        }
        for member in members where !member.local {
            let key = (member.account ?? member.memberIdHex).lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(
                    accountIdHex: key,
                    displayName: windowDisplayName(for: key)
                ))
            }
        }
        return AgentSlashCommandQuery.active(
            in: draft,
            selectionUTF16: selectionUTF16,
            selectedMentions: selectedMentions,
            leadingMentionCandidates: leadingCandidates
        )
    }

    private func eligibleAgentSlashCommandSources() -> [AgentSlashCommandQuery.SourceSession] {
        let rosterIds = currentNonLocalMemberAccountIds()
        let enforceRoster = mentionRosterResolution == .resolved || !rosterIds.isEmpty
        return latestAgentSessions.compactMap { proj in
            guard let body = proj.sessionBody, !body.commands.isEmpty else { return nil }
            let senderKey = proj.sender.lowercased()
            if enforceRoster, !rosterIds.contains(senderKey) { return nil }
            return AgentSlashCommandQuery.SourceSession(
                agentAccountIdHex: proj.sender,
                agentDisplayName: windowDisplayName(for: proj.sender),
                commands: body.commands
            )
        }
    }

    private func currentNonLocalMemberAccountIds() -> Set<String> {
        if !groupMemberDetails.isEmpty {
            return Set(
                groupMemberDetails
                    .filter { !$0.isSelf }
                    .map { GroupMemberDetailsPresentation.profileAccountIdHex(for: $0).lowercased() }
            )
        }
        return Set(
            members
                .filter { !$0.local }
                .map { ($0.account ?? $0.memberIdHex).lowercased() }
        )
    }

    private func isMultiAgentChat(sources: [AgentSlashCommandQuery.SourceSession]) -> Bool {
        var agentIds = Set(sources.map { $0.agentAccountIdHex.lowercased() })
        let rosterIds = currentNonLocalMemberAccountIds()
        let enforceRoster = mentionRosterResolution == .resolved || !rosterIds.isEmpty
        for participant in agentChatParticipants {
            let key = participant.agentAccountIdHex.lowercased()
            if !enforceRoster || rosterIds.contains(key) {
                agentIds.insert(key)
            }
        }
        return agentIds.count >= 2
    }

    var latestAgentSessions: [AgentItemProjection] {
        timelineStore.latestAgentSessions()
    }

    /// Liveness status notice for `agentPubkeyHex` (D-199). Only shown in the
    /// owner's two-person chat with the agent.
    func latestAgentLiveness(forAgent agentPubkeyHex: String) -> AgentItemProjection? {
        guard isTwoPersonChat else { return nil }
        return agentChatParticipants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.livenessNotice
    }

    /// Whether Stop should be offered for `agentPubkeyHex` based on `session.capabilities.interrupt` (D-196).
    func canInterruptAgent(_ agentPubkeyHex: String) -> Bool {
        agentChatParticipants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.canInterrupt ?? true
    }

    /// Current session item's first-event `messageIdHex` for `agentPubkeyHex`,
    /// used as the optional `e` tag on `set`/`own`/`new_session` requests.
    func sessionMessageId(forAgent agentPubkeyHex: String) -> String? {
        agentChatParticipants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.session?.messageIdHex
    }

    /// Current session's `rights` for `agentPubkeyHex` (informational only, D-176/D-182).
    func sessionRights(forAgent agentPubkeyHex: String) -> AgentItemBody.SessionRights? {
        agentChatParticipants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.session?.sessionBody?.rights
    }

    /// D-041: a secret question may only be answered from the chat when there are
    /// exactly two members (the person and the agent).
    var isTwoPersonChat: Bool {
        AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: displayMemberCount)
    }

    func answeredByDisplayName(for projection: AgentItemProjection) -> String? {
        guard let senderHex = agentInteractions.settledByAccountId(for: projection) else { return nil }
        if let me = myAccountId, senderHex.caseInsensitiveCompare(me) == .orderedSame {
            return L10n.string("You")
        }
        return windowDisplayName(for: senderHex)
    }

    func reconcileAgentInteractions() {
        agentInteractions.reconcile(settledEvents: timelineStore.settledAgentEvents)
        let settledWaitingIds = timelineStore.consumeSettledWaitingNotificationIds()
        if !settledWaitingIds.isEmpty,
           let appState,
           let accountRef = appState.activeAccountRef {
            let groupIdHex = group.groupIdHex
            Task { @MainActor in
                await appState.notifications.removeDeliveredNotificationsForSettledAgentItems(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    settledItemMessageIdHexes: settledWaitingIds
                )
            }
        }
        let missing = agentInteractions.unknownSettledEventIds(in: timelineStore.allAgentItemProjections())
        guard !missing.isEmpty else { return }
        loadKind1202RequestSenders(for: missing)
    }

    /// Subscribes synchronously with unlimited demand to MDK's live projection
    /// stream for this conversation so bursts of edits/deletions targeting
    /// off-window `session` and liveness `notice(kind: "status")` items
    /// (heartbeats, model/context updates, settlements) are never dropped.
    func startOffWindowAgentProjectionObservation(accountRef: String) {
        guard let appState else { return }
        let groupIdHex = group.groupIdHex
        agentProjectionCancellable?.cancel()
        agentProjectionCancellable = appState.attachmentProjectionUpdates.sink { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard event.update.groupIdHex.caseInsensitiveCompare(groupIdHex) == .orderedSame,
                      event.accountIdHex.caseInsensitiveCompare(accountRef) == .orderedSame
                else { return }
                if self.timelineStore.observeOffWindowAgentProjectionUpdate(event.update) {
                    self.reconcileAgentInteractions()
                }
            }
        }
    }

    /// Hydrates MDK's already-folded `session` and liveness `notice(kind: "status")`
    /// records from durable storage so header/sheet controls remain populated even
    /// when their first events sit thousands of messages outside the active window.
    func startOffWindowAgentStateHydration(accountRef: String) {
        guard let appState else { return }
        let groupIdHex = group.groupIdHex
        let calls = agentRequestCalls
        agentStateHydrationTask?.cancel()
        agentStateHydrationTask = Task { @MainActor [weak self] in
            guard let records = try? await AgentOffWindowHydration.hydrate(
                groupIdHex: groupIdHex,
                fetchFirstEvents: {
                    try await calls.loadAgentItemFirstEvents(appState, accountRef, groupIdHex)
                },
                fetchTimelinePage: { query in
                    try await calls.loadTimelinePage(appState, accountRef, query)
                }
            ), !Task.isCancelled else { return }
            guard let self else { return }
            if self.timelineStore.applyHydratedAgentRecords(records) {
                self.reconcileAgentInteractions()
            }
        }
    }

    private func loadKind1202RequestSenders(for queriedIds: Set<String>) {
        guard let appState, let accountRef = appState.activeAccountRef else { return }
        let groupIdHex = group.groupIdHex
        let calls = agentRequestCalls
        agentRequestSenderLoadTask?.cancel()
        agentRequestSenderLoadTask = Task { @MainActor [weak self] in
            var remaining = queriedIds
            for limit: UInt32 in [200, 2_000, 10_000] {
                guard let records = try? await calls.loadKind1202Messages(
                    appState,
                    accountRef,
                    groupIdHex,
                    limit
                ), !Task.isCancelled else { return }
                guard let self else { return }
                self.agentInteractions.recordRequestSenders(records)
                let resolved = remaining.filter { self.agentInteractions.requestSenderByEventId[$0] != nil }
                if !resolved.isEmpty {
                    self.agentInteractions.markSettledIdsQueried(resolved)
                    remaining.subtract(resolved)
                }
                if remaining.isEmpty {
                    return
                }
                // Fewer rows than requested means durable history is exhausted;
                // mark the remaining IDs queried so we do not re-scan on every update.
                if records.count < Int(limit) {
                    self.agentInteractions.markSettledIdsQueried(remaining)
                    return
                }
            }
            if !remaining.isEmpty {
                self?.agentInteractions.markSettledIdsQueried(remaining)
            }
        }
    }

    func sendAgentApprovalChoice(
        _ choice: AgentItemBody.ApprovalChoice,
        for projection: AgentItemProjection
    ) async {
        let payload = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: projection.sender,
            targetEventIdHex: projection.messageIdHex,
            choiceId: choice.id,
            choiceLabel: choice.label
        )
        await sendAgentRequest(
            key: AgentInteractionStore.itemKey(targetEventIdHex: projection.messageIdHex),
            summary: choice.label,
            payload: payload
        )
    }

    func sendAgentQuestionAnswers(
        _ answers: [AgentQuestionReplyPayload],
        for projection: AgentItemProjection,
        containsSecret: Bool,
        summary: String
    ) async {
        if containsSecret && !isTwoPersonChat {
            appState?.present(.error(
                L10n.string("Secret answer"),
                message: L10n.string("Answer it at the terminal.")
            ))
            return
        }
        let payload = AgentRequestBuilder.questionAnswers(
            agentPubkeyHex: projection.sender,
            targetEventIdHex: projection.messageIdHex,
            answers: answers,
            containsSecret: containsSecret,
            nonSecretSummary: containsSecret ? nil : summary
        )
        await sendAgentRequest(
            key: AgentInteractionStore.itemKey(targetEventIdHex: projection.messageIdHex),
            summary: containsSecret ? L10n.string("Answer sent") : summary,
            payload: payload
        )
    }

    func sendAgentInterrupt(agentPubkeyHex: String, targetEventIdHex: String?) async {
        let payload = AgentRequestBuilder.interrupt(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex
        )
        await sendAgentRequest(
            key: AgentInteractionStore.stopKey(agentPubkeyHex: agentPubkeyHex, targetEventIdHex: targetEventIdHex),
            summary: L10n.string("Stop"),
            payload: payload
        )
    }

    func sendAgentNewSession(agentPubkeyHex: String) async {
        let payload = AgentRequestBuilder.newSession(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await sendAgentRequest(
            key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agentPubkeyHex),
            summary: L10n.string("New session"),
            payload: payload
        )
    }

    func sendAgentSetSetting(
        agentPubkeyHex: String,
        setting: AgentItemBody.SessionSetting,
        value: String
    ) async {
        let displayValue = setting.optionPresentation(for: value).primaryLabel
        let payload = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agentPubkeyHex,
            settingId: setting.id,
            value: value,
            label: setting.label,
            valueDisplayLabel: displayValue,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await sendAgentRequest(
            key: AgentInteractionStore.setSettingKey(agentPubkeyHex: agentPubkeyHex, settingId: setting.id),
            summary: "\(setting.label): \(displayValue)",
            payload: payload
        )
    }

    func sendAgentOwnAction(
        agentPubkeyHex: String,
        action: AgentItemBody.SessionAction
    ) async {
        let payload = AgentRequestBuilder.ownAction(
            agentPubkeyHex: agentPubkeyHex,
            actionId: action.id,
            label: action.label,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await sendAgentRequest(
            key: AgentInteractionStore.ownActionKey(agentPubkeyHex: agentPubkeyHex, actionId: action.id),
            summary: action.label,
            payload: payload
        )
    }

    func recheckAgentRequestStatus(forKey key: String) async {
        guard let pending = agentInteractions.pendingRequest(forKey: key),
              pending.statusUnknown,
              !pending.sendFailed else { return }
        await sendAgentRequest(
            key: pending.key,
            summary: pending.summary,
            payload: pending.payload
        )
    }

    private func sendAgentRequest(
        key: String,
        summary: String,
        payload: AgentRequestPayload
    ) async {
        guard let appState,
              let accountRef = appState.activeAccountRef,
              let senderId = myAccountId else { return }
        let groupIdHex = group.groupIdHex
        let calls = agentRequestCalls
        do {
            _ = try await agentInteractions.submit(
                key: key,
                summary: summary,
                senderAccountIdHex: senderId,
                payload: payload,
                checkStatus: { token in
                    try await calls.localSendStatus(appState, accountRef, groupIdHex, token)
                }
            ) { request, token in
                try await calls.sendCustomEvent(appState, accountRef, groupIdHex, request, token)
            }
        } catch {
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't send action"), error: error))
        }
    }

    /// Index only the visible timeline's bounded text, sender, and attachment labels.
    /// A search must never fetch a profile, link preview, or attachment.
    private func computeSearchableTimelineEntries(in context: SearchRowContext) -> [ConversationSearchEntry] {
        timeline.compactMap { item in
            guard case .message(let record, _) = item.kind,
                  !record.messageIdHex.isEmpty,
                  !isDeleted(record.messageIdHex)
            else { return nil }
            let activity = record.kind == MessageSemantics.kindAgentActivity ? agentEventDisplay(for: item) : nil
            guard activity != nil || MessagePreview.isPreviewable(record) else { return nil }
            var labels: [String] = []
            if context.showsIdentity, clusterAtUnreadBoundary(for: item).showsSenderName {
                // Search only identities already available to the row, without requesting a profile.
                labels.append(IdentityPresentation.text(accountIdHex: record.sender, knownName: conversationWindow == nil
                    ? appState?.cachedKnownDisplayName(forAccountIdHex: record.sender) : windowIdentities[record.sender]?.displayName))
            }
            if record.kind == MessageSemantics.kindPoll {
                let poll = poll(for: record.messageIdHex)
                labels += poll?.options.map { ContentSanitizer.messageBody($0.label) } ?? []
                let question = poll.map { ContentSanitizer.messageBody($0.question) } ?? L10n.string("This poll can’t be displayed.")
                return ConversationSearchEntry(itemId: item.id, messageIdHex: record.messageIdHex, text: question, labels: labels, poll: poll)
            }
            if case .unsupportedEvent = MessageSemantics.classify(record) {
                let event = UnsupportedEventPresentation(record: record)
                labels += [UnsupportedEventPresentation.kindLabel(event.kind), event.title, event.summary].compactMap { $0 }
                return ConversationSearchEntry(itemId: item.id, messageIdHex: record.messageIdHex, text: L10n.string("Unsupported event"), labels: labels)
            }
            let media = mediaItems(for: item)
            let text: String
            var previewURL: URL?
            var contactIDs: [String] = []
            if !media.isEmpty, !context.showsDebugStyle || MessageSemantics.debugStyle(for: record).isUserVisibleBubble {
                for attachment in media where attachment.rejectionKind == nil && (attachment.kind == .document || attachment.kind == .unsupported) {
                    labels.append(attachment.fileName)
                    if DocumentPreviewFormat(for: attachment) == .contact { contactIDs.append(attachment.id) }
                }
            }
            if let activity {
                if let status = activity.visibleActivityStatus { labels.append(status) }
                return ConversationSearchEntry(itemId: item.id, messageIdHex: record.messageIdHex, text: activity.primaryText, labels: labels,
                                               contactAttachmentIDs: contactIDs)
            }
            let standaloneSticker = record.sticker != nil && StickerBubbleLayout.standsAlone(plaintext: record.plaintext,
                hasReply: replyPreview(for: record) != nil, hasMedia: !media.isEmpty)
            if standaloneSticker {
                text = ""
            } else if !context.showsDebugStyle, record.sticker == nil, media.isEmpty, let gif = RemoteGiphyMedia.parse(wireText: record.plaintext) {
                text = gif.displayedCredit
            } else if media.isEmpty, SharedLocationText.location(from: record.plaintext) != nil {
                text = L10n.string("Location")
            } else {
                let blocks = markdownDisplayBlocks(for: item)
                text = blocks.map { $0.flatMap(\.textFields).joined(separator: "\n") }
                    ?? (media.isEmpty || !record.plaintext.isEmpty ? ContentSanitizer.messageBody(displayBody(of: record)) : "")
                if media.isEmpty, !context.showsDebugStyle, context.showsLinkPreviews {
                    previewURL = LinkPreviewMetadata.previewURL(in: blocks)
                }
            }
            return ConversationSearchEntry(itemId: item.id, messageIdHex: record.messageIdHex,
                                           text: text, labels: labels, previewURL: previewURL, contactAttachmentIDs: contactIDs)
        }
    }

    /// An invite the user hasn't accepted never loads media on its own: the
    /// sender picked the host, so a fetch would reveal the user's address and
    /// hand the sender's bytes to the decoders before they agreed to the chat.
    var allowsAutomaticMediaLoads: Bool { !hasPendingInvite }

    func data(for media: MessageMediaAttachment) async throws -> Data {
        guard media.demand.isUserInitiated || allowsAutomaticMediaLoads else { throw AttachmentReadError.unavailable }
        var media = media
        // An image read without a tap stops at the size the composer decodes, so
        // a sender can't push an oversized file into memory and the decoder.
        if media.demand == .automatic, media.isImage, media.previewByteLimit == nil {
            media.previewByteLimit = MediaDraftProcessor.maxImageSourceBytes
        }
        return try await mediaDownloader.data(for: media, groupIdHex: group.groupIdHex, appState: appState)
    }

    func admitAutomaticAttachment(for media: MessageMediaAttachment) async -> Int? {
        guard allowsAutomaticMediaLoads else { return nil }
        return await mediaDownloader.admitAutomaticAttachment(for: media, groupIdHex: group.groupIdHex, appState: appState)
    }

    func verifiedKind(for media: MessageMediaAttachment) -> AttachmentKindFfi? {
        mediaDownloader.verifiedKind(for: media)
    }

    /// Requests the images in rows just beyond the viewport under the same
    /// automatic policy a visible row uses, so they are held by the time the
    /// reader reaches them.
    func prefetchMedia(nearVisibleRowKeys visibleRowKeys: Set<String>) {
        guard allowsAutomaticMediaLoads, MediaAutoDownloadStore.shared.canAutoDownloadAny(.image) else {
            mediaPrefetcher.update(candidates: [])
            return
        }
        let rows = timeline
        guard let visible = timelineStore.visibleIndexRange(forRowFrameKeys: visibleRowKeys) else { return }
        let candidates = TimelineMediaLookahead.rowIndices(rowCount: rows.count, visible: visible)
            .flatMap { index -> [MessageMediaAttachment] in
                let row = rows[index]
                if case .message(let record, _) = row.kind {
                    guard MediaAutoDownloadStore.shared.shouldAutoDownload(
                        .image,
                        senderAccountIdHex: record.sender,
                        isFromMe: MessageOwnership.isMine(
                            direction: record.direction,
                            sender: record.sender,
                            myAccountId: myAccountId
                        )
                    ) else { return [] }
                }
                return prefetchableImages(in: row)
            }
        mediaPrefetcher.update(candidates: candidates)
    }

    /// Runs on every row that scrolls into view, so each row is projected once
    /// per timeline projection rather than on each call.
    private func prefetchableImages(in row: TimelineItem) -> [MessageMediaAttachment] {
        let generation = timelineProjectionGeneration
        if prefetchableImages.generation != generation {
            prefetchableImages = (generation, [:])
        }
        if let known = prefetchableImages.byRow[row.id] { return known }
        var images: [MessageMediaAttachment] = []
        if case .message(let record, _) = row.kind, !isDeleted(record.messageIdHex) {
            images = mediaItems(for: row).filter {
                $0.isImage && $0.allowsAutomaticImageDecoding && $0.localData == nil && $0.reference != nil
            }
        }
        prefetchableImages.byRow[row.id] = images
        return images
    }

    func openHandoff(for media: MessageMediaAttachment,
                     control: MediaFileTransferControlFfi) async throws -> AttachmentHandoffLease? {
        try await mediaDownloader.openHandoff(for: media, groupIdHex: group.groupIdHex, appState: appState,
                                              control: control)
    }

    func playbackFileURL(for media: MessageMediaAttachment) async throws -> URL {
        guard media.demand.isUserInitiated || allowsAutomaticMediaLoads else { throw AttachmentReadError.unavailable }
        return try await mediaDownloader.playbackFileURL(for: media, groupIdHex: group.groupIdHex, appState: appState)
    }

    /// The account, runtime and chat custom emoji images belong to; nil once
    /// the active account is no longer the one this conversation opened under.
    var customEmojiScope: CustomEmojiScope? {
        guard let appState, let account = appState.activeAccountRef,
              moderationAccountRef == nil || moderationAccountRef == account else { return nil }
        return CustomEmojiScope(accountRef: account, runtimeGeneration: appState.runtimeGeneration,
                                groupIdHex: group.groupIdHex)
    }

    var stickerScope: StickerScope? {
        guard let scope = customEmojiScope else { return nil }
        return StickerScope(accountRef: scope.accountRef, runtimeGeneration: scope.runtimeGeneration)
    }

    var canSendStickers: Bool { canSendMessages && !isLocallyReset }

    /// Sends a sticker from an installed or previewed pack. MDK refuses one
    /// that its local storage cannot authorize.
    func sendSticker(_ sticker: StickerFfi) async {
        guard canSendStickers, let appState, let scope = customEmojiSendScope else { return }
        do {
            let client = try appState.currentMarmotClient()
            let replyTarget = replyTargetMessageIdHex
            _ = try await client.sendSticker(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
                                             stickerRef: StickerKey(sticker).ref,
                                             messageTags: ComposerModel.replyTags(to: replyTarget))
            clearReply(ifTargeting: replyTarget)
        } catch is CancellationError {
            return
        } catch {
            appState.present(UserFacingError.toast(title: L10n.string("Couldn’t send sticker"), error: error))
        }
    }

    func customEmoji(for item: TimelineItem) -> CustomEmojiRowResolution {
        timelineStore.customEmoji(for: item)
    }

    /// Custom emoji this conversation already holds, inline in its loaded
    /// kind-9 messages or as resolved reaction artwork, with the reference a
    /// sender can reuse.
    var customEmojiCatalog: [CustomEmojiCatalogEntry] {
        _ = timelineStore.timelineProjectionGeneration
        let reactions = reactionArtworkScope == customEmojiScope
            ? CustomEmojiReactionResolution.catalogEntries(reactionArtwork) : []
        return CustomEmojiCatalog.merge(messages: timelineStore.customEmojiCatalogEntries, reactions: reactions)
    }

    /// Repeating a chip must send the same image, even when two sets use the same shortcode.
    func canRepeatReaction(_ shortcode: CustomEmojiShortcode, reactionID: String?) -> Bool {
        guard canSendMediaAttachments, let scope = customEmojiSendScope else { return false }
        if let reactionID, !reactionID.isEmpty {
            guard reactionArtworkScope == scope else { return false }
            if !reactionArtworkMisses.contains(reactionID) {
                guard let artwork = reactionArtwork[reactionID], artwork.shortcode == shortcode,
                      let hash = artwork.reference?.plaintextSha256.lowercased() else { return false }
                return customEmojiSendables.contains { $0.shortcode == shortcode && $0.plaintextSha256 == hash }
            }
        }
        // An untagged reaction displays the bundled image when one exists.
        return CustomEmojiBuiltins.shortcodes.contains(shortcode)
    }

    /// The artwork of one `:shortcode:` reaction event, read once per scope
    /// through MDK's bounded local `reactionAttachment` lookup. Concurrent
    /// requests share one read; a result for an old scope is dropped.
    /// Nil means MDK reported no image for that reaction. A failed or
    /// abandoned read throws and is not remembered as a miss.
    func reactionEmojiArtwork(emoji: String, reactionMessageIdHex: String) async throws -> CustomEmojiReactionArtwork? {
        guard let scope = syncedReactionArtworkScope() else { throw CancellationError() }
        guard CustomEmojiShortcode(reactionContent: emoji) != nil, !reactionMessageIdHex.isEmpty else { return nil }
        if let known = reactionArtwork[reactionMessageIdHex] { return known }
        guard !reactionArtworkMisses.contains(reactionMessageIdHex) else { return nil }
        if let pending = reactionArtworkLookups[reactionMessageIdHex] { return try await pending.value }
        let task = Task { @MainActor [weak self] () throws -> CustomEmojiReactionArtwork? in
            guard let self, let appState = self.appState else { throw CancellationError() }
            let client = try appState.currentMarmotClient()
            let entry = try await client.reactionAttachment(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
                                                            reactionMessageIdHex: reactionMessageIdHex)
            guard self.reactionArtworkScope == scope, self.customEmojiScope == scope else { throw CancellationError() }
            let artwork = CustomEmojiReactionResolution.artwork(emoji: emoji,
                reactionMessageIdHex: reactionMessageIdHex, entry: entry)
            if let artwork {
                self.reactionArtwork[reactionMessageIdHex] = artwork
            } else {
                self.reactionArtworkMisses.insert(reactionMessageIdHex)
            }
            return artwork
        }
        reactionArtworkLookups[reactionMessageIdHex] = task
        defer { if reactionArtworkScope == scope { reactionArtworkLookups[reactionMessageIdHex] = nil } }
        return try await task.value
    }

    /// Resolves the artwork of `:shortcode:` reactions on loaded messages so
    /// the pickers can offer them. Call before presenting a picker.
    func prepareReactionEmojiCatalog() async {
        guard syncedReactionArtworkScope() != nil else { return }
        var tallies: [(emoji: String, reactionMessageIdHex: String?)] = []
        for item in timeline {
            guard case .message(let record, _) = item.kind else { continue }
            tallies += reactions(for: record.messageIdHex).map { ($0.emoji, $0.reactionMessageIdHex) }
        }
        let pending = CustomEmojiReactionResolution.pendingLookups(
            tallies: tallies, resolved: Set(reactionArtwork.keys), misses: reactionArtworkMisses)
        for lookup in pending {
            _ = try? await reactionEmojiArtwork(emoji: lookup.emoji, reactionMessageIdHex: lookup.reactionMessageIdHex)
            guard !Task.isCancelled else { return }
        }
    }

    /// Drops resolved reaction artwork when the account, runtime or chat changes.
    private func syncedReactionArtworkScope() -> CustomEmojiScope? {
        let current = customEmojiScope
        if current != reactionArtworkScope {
            reactionArtwork = [:]
            reactionArtworkMisses = []
            reactionArtworkLookups.values.forEach { $0.cancel() }
            reactionArtworkLookups = [:]
            reactionArtworkScope = current
        }
        return current
    }

    static func pendingOutgoingMessage(
        _ item: TimelineItem,
        matches record: AppMessageRecordFfi,
        replyTargetId: String?,
        pendingHasStagedMedia: Bool
    ) -> Bool {
        guard case .message(let pending, let status) = item.kind,
              status == .sending || status == .sent || status == .failed,
              pending.messageIdHex.isEmpty,
              pending.direction == "sent" else {
            return false
        }

        // A media optimistic record has no `imeta` tags yet (only the `e` + `q`
        // pair when it is a reply, as for text) and `plaintext: caption`, so it
        // is otherwise indistinguishable from a text send carrying the same text. Without a media
        // discriminator, the incoming confirmation for one can reconcile away
        // the other's pending bubble (#262). Treat the pending row as media
        // when it has staged local attachments or its own record already
        // classifies as media, and require it to agree with the incoming
        // record's media classification.
        let pendingIsMedia = pendingHasStagedMedia || isMediaRecord(pending)
        guard pendingIsMedia == isMediaRecord(record) else {
            return false
        }

        return pending.groupIdHex == record.groupIdHex
            && pending.sender == record.sender
            && pending.plaintext == record.plaintext
            && pending.kind == record.kind
            && replyTargetMessageId(in: pending) == replyTargetId
    }

    static func isMediaRecord(_ record: AppMessageRecordFfi) -> Bool {
        if case .media = MessageSemantics.classify(record) {
            return true
        }
        return false
    }

    static func pendingOutgoingMessage(
        _ lhs: TimelineItem,
        isCloserTo record: AppMessageRecordFfi,
        than rhs: TimelineItem
    ) -> Bool {
        let lhsDistance = pendingOutgoingRecordedAtDistance(lhs, to: record.recordedAt)
        let rhsDistance = pendingOutgoingRecordedAtDistance(rhs, to: record.recordedAt)
        if lhsDistance == rhsDistance {
            return lhs.id < rhs.id
        }
        return lhsDistance < rhsDistance
    }

    static func pendingOutgoingRecordedAtDistance(_ item: TimelineItem, to recordedAt: UInt64) -> UInt64 {
        guard case .message(let pending, _) = item.kind else {
            return .max
        }
        return pending.recordedAt > recordedAt
            ? pending.recordedAt - recordedAt
            : recordedAt - pending.recordedAt
    }

    static func replyTargetMessageId(in record: AppMessageRecordFfi) -> String? {
        guard case .reply(let messageId) = MessageSemantics.classify(record) else {
            return nil
        }
        return messageId
    }

    /// Prefer the event's own `recordedAt` so the timeline sorts by send time;
    /// fall back to `now` only when the FFI omitted it (zero sentinel).
    static func receivedToRecord(_ r: RuntimeMessageReceivedFfi, now: UInt64) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: r.message.messageIdHex,
            direction: "received",
            groupIdHex: r.message.groupIdHex,
            sender: r.message.sender,
            plaintext: r.message.plaintext,
            contentTokens: r.message.contentTokens,
            kind: r.message.kind,
            tags: r.message.tags,
            sticker: r.message.sticker,
            sourceEpoch: r.message.sourceEpoch,
            retentionSeconds: r.message.retentionSeconds,
            retentionExpiresAt: r.message.retentionExpiresAt,
            recordedAt: r.message.recordedAt > 0 ? r.message.recordedAt : now,
            receivedAt: r.message.receivedAt > 0 ? r.message.receivedAt : now,
            invalidated: false
        )
    }

    /// Pure per-target reaction tally: folds the server summary, optimistic
    /// un-react removals, and local optimistic reaction records (dropping
    /// tombstoned un-reacts) into the sorted tally for one message (#380). Lives
    /// here so `ConversationReactionProjectionCache` (full + incremental) and the
    /// tests share one implementation.
    nonisolated static func reactionTallies(
        for target: String,
        summary: TimelineReactionSummaryFfi?,
        optimisticRemovals: Set<ReactionRemoval>,
        optimisticRecords: [String: AppMessageRecordFfi],
        deletedMessageIds: Set<String>,
        me: String
    ) -> [ReactionTally] {
        reactionDetails(
            for: target,
            summary: summary,
            optimisticRemovals: optimisticRemovals,
            optimisticRecords: optimisticRecords,
            deletedMessageIds: deletedMessageIds,
            me: me
        ).tallies
    }

    /// Marmot's un-react command removes every active reaction from this
    /// account on the target message, regardless of which emoji was tapped.
    nonisolated static func reactionRemovalsForUnreact(
        target: String,
        tallies: [ReactionTally],
        sender: String
    ) -> Set<ReactionRemoval> {
        guard !target.isEmpty, !sender.isEmpty else { return [] }
        return Set(tallies.compactMap { tally in
            guard tally.mine else { return nil }
            return ReactionRemoval(
                targetMessageIdHex: target,
                emoji: tally.emoji,
                sender: sender
            )
        })
    }

    /// The earliest active kind-7 with `emoji`, matching what the conversation
    /// window reports as `reactionMessageIdHex`.
    nonisolated static func earliestReactionMessageId(emoji: String, in summary: TimelineReactionSummaryFfi) -> String? {
        summary.userReactions
            .filter { $0.emoji == emoji && !$0.reactionMessageIdHex.isEmpty }
            .min { ($0.reactedAt, $0.reactionMessageIdHex) < ($1.reactedAt, $1.reactionMessageIdHex) }?
            .reactionMessageIdHex
    }

    /// Sender-level counterpart to `reactionTallies`. This is the canonical
    /// fold of Marmot's authenticated summary and the local optimistic overlay.
    nonisolated static func reactionDetails(
        for target: String,
        summary: TimelineReactionSummaryFfi?,
        optimisticRemovals: Set<ReactionRemoval>,
        optimisticRecords: [String: AppMessageRecordFfi],
        deletedMessageIds: Set<String>,
        me: String
    ) -> ReactionDetails {
        var emojis: [String: Set<String>] = [:]

        if let summary {
            for reaction in summary.byEmoji where !reaction.emoji.isEmpty {
                emojis[reaction.emoji] = Set(reaction.senders)
            }
        }

        for removal in optimisticRemovals where removal.targetMessageIdHex == target {
            guard var senders = emojis[removal.emoji] else { continue }
            senders.remove(removal.sender)
            emojis[removal.emoji] = senders
        }

        // Local optimistic reaction records are kind-7 messages: emoji content,
        // target in the `e` tag. A reaction is dropped when its own event id has
        // been tombstoned by a delete (the un-react path).
        for record in optimisticRecords.values {
            guard case .reaction(let recordTarget) = MessageSemantics.classify(record),
                  recordTarget == target
            else { continue }
            if !record.messageIdHex.isEmpty, deletedMessageIds.contains(record.messageIdHex) {
                continue
            }
            let emoji = record.plaintext
            guard !emoji.isEmpty else { continue }
            var senders: Set<String> = emojis[emoji] ?? []
            senders.insert(record.sender)
            emojis[emoji] = senders
        }

        var groups: [ReactionDetails.EmojiGroup] = []
        for (emoji, senders) in emojis where !senders.isEmpty {
            groups.append(ReactionDetails.EmojiGroup(
                emoji: emoji,
                senders: senders.sorted(),
                mine: senders.contains(me),
                reactionMessageIdHex: summary.flatMap { earliestReactionMessageId(emoji: emoji, in: $0) }
            ))
        }
        groups.sort { lhs, rhs in
            lhs.count == rhs.count ? lhs.emoji < rhs.emoji : lhs.count > rhs.count
        }
        return ReactionDetails(groups: groups)
    }

    private func applyGroupUpdate(_ record: AppGroupRecordFfi) async {
        let previousName = group.name
        let wasArchived = group.archived
        let previousAdmins = Set(group.admins)
        let wasDisbanding = group.disbanding
        let wasDisbanded = group.disbanded
        let previousGroupID = group.groupIdHex
        let needsTimelineRefresh = Self.groupSnapshotNeedsTimelineTailRefresh(
            previousName: previousName,
            previousArchived: wasArchived,
            previousAdmins: previousAdmins,
            previousDisbanding: wasDisbanding,
            previousDisbanded: wasDisbanded,
            next: record
        )
        reconcileLeaveRequest(with: record.leaveRequestPending)
        applyGroupMlsTrackedChanges {
            group = record
        }
        followSuccessorIfNeeded(from: previousGroupID, to: record)

        if needsTimelineRefresh {
            scheduleTimelineTailRefresh()
        }

        if !previousName.isEmpty && previousName != record.name {
            appState?.present(.success(L10n.string("Group renamed"), message: ContentSanitizer.groupName(record.name)))
        }
        if record.archived && !wasArchived {
            appState?.present(.warning(L10n.string("Group archived")))
        } else if !record.archived && wasArchived {
            appState?.present(.success(L10n.string("Group unarchived")))
        }
        await refreshMembers()
        await refreshAccountDevicesActivation()
    }

    /// Handles raw group-state events that may not change the projected
    /// `AppGroupRecordFfi` (such as a member leaf advertising new capabilities
    /// or another admin turning on linked devices).
    func handleGroupStateUpdated(using appState: AppState) async {
        await recovery.refresh(using: appState, groupID: group.groupIdHex)
        await refreshAccountDevicesActivation()
    }

    /// Reads what turning on linked devices waits on for this chat.
    /// Advisory: `enableAccountDevices` checks again under the engine lock.
    @discardableResult
    func refreshAccountDevicesActivation() async -> AccountDevicesActivationFfi? {
        activationReadSequence &+= 1
        let sequence = activationReadSequence
        guard let appState, let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            if accountDevicesReadiness != nil { accountDevicesReadiness = nil }
            return nil
        }
        let groupIdHex = group.groupIdHex
        let generation = appState.runtimeGeneration
        let readiness = try? await groupCalls.accountDevicesActivation(client, accountRef, groupIdHex)
        // A read from a replaced runtime or another profile is stale.
        guard group.groupIdHex == groupIdHex, appState.runtimeGeneration == generation,
              appState.activeAccountRef == accountRef else { return nil }
        if sequence == activationReadSequence, accountDevicesReadiness != readiness {
            accountDevicesReadiness = readiness
        }
        return readiness?.activation
    }

    /// Optional admin shortcut to turn on linked devices immediately (one
    /// irreversible admin commit; MDK also turns it on automatically once eligible),
    /// routing advisory refusals through `prompter` on whichever view is on top.
    /// Returns a user-facing error message when the call fails.
    @discardableResult
    func enableAccountDevices(
        prompter: GroupChangeAdvisoryPrompter,
        onGroupChanged: (AppGroupRecordFfi) -> Void = { _ in }
    ) async -> String? {
        guard let appState, let accountRef = appState.activeAccountRef,
              !isEnablingAccountDevices else { return nil }
        isEnablingAccountDevices = true
        defer { isEnablingAccountDevices = false }
        let groupIdHex = group.groupIdHex
        let generation = appState.runtimeGeneration
        do {
            appState.present(.warning(
                L10n.string("Turning on linked devices…"),
                message: L10n.string("Publishing group update.")
            ))
            let result = try await GroupChangeAdvisoryRetry.perform(
                prompter: prompter,
                client: { try appState.currentMarmotClient() },
                accountRef: accountRef,
                groupIdHex: groupIdHex
            ) { client in
                try await self.groupCalls.enableAccountDevices(client, accountRef, groupIdHex)
            }
            guard appState.activeAccountRef == accountRef,
                  group.groupIdHex == groupIdHex,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return nil }
            applyGroupMutation(result)
            onGroupChanged(group)
            let refreshedActivation = await refreshAccountDevicesActivation()
            guard appState.activeAccountRef == accountRef,
                  group.groupIdHex == groupIdHex,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return nil }
            let outcome = AccountDevicesActivationPresentation.enableOutcome(
                disposition: result.summary.acceptDisposition,
                refreshedActivation: refreshedActivation
            )
            if outcome == .confirmed {
                Haptics.success()
            } else {
                Haptics.warning()
            }
            appState.present(outcome.toast)
            return nil
        } catch {
            guard appState.activeAccountRef == accountRef,
                  group.groupIdHex == groupIdHex,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return nil }
            _ = await refreshGroupManagement()
            await refreshAccountDevicesActivation()
            guard appState.activeAccountRef == accountRef,
                  group.groupIdHex == groupIdHex,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return nil }
            let message = AccountDevicesActivationPresentation.errorMessage(for: error)
            // Choosing Wait is not a failure.
            if !(error is GroupChangeAdvisoryDeclined) {
                Haptics.error()
                appState.present(.error(
                    L10n.string("Couldn’t turn on linked devices"),
                    message: message
                ))
            }
            return message
        }
    }

    /// Group-state subscriptions expose snapshots, not the source timeline
    /// record that caused the snapshot to change. If a visible group-system
    /// change arrives through this path, refresh Marmot's durable kind-1210
    /// timeline rows instead of synthesizing a local wall-clock row.
    nonisolated static func groupSnapshotNeedsTimelineTailRefresh(
        previousName: String,
        previousArchived: Bool,
        previousAdmins: Set<String>,
        previousDisbanding: Bool = false,
        previousDisbanded: Bool = false,
        next: AppGroupRecordFfi
    ) -> Bool {
        let nameChanged = !previousName.isEmpty && previousName != next.name
        let archiveStateChanged = next.archived != previousArchived
        let adminsChanged = Set(next.admins) != previousAdmins
        let disbandingChanged = next.disbanding != previousDisbanding
        let disbandedChanged = next.disbanded != previousDisbanded
        return nameChanged || archiveStateChanged || adminsChanged
            || disbandingChanged || disbandedChanged
    }

    func applyGroupRecord(_ record: AppGroupRecordFfi) {
        let previousGroupID = group.groupIdHex
        reconcileLeaveRequest(with: record.leaveRequestPending)
        applyGroupMlsTrackedChanges {
            group = record
        }
        followSuccessorIfNeeded(from: previousGroupID, to: record)
    }

    private func followSuccessorIfNeeded(from previousGroupID: String, to record: AppGroupRecordFfi) {
        if record.groupIdHex != previousGroupID {
            if let myAccountId {
                ChatMuteStore.migrateGroup(
                    accountIdHex: myAccountId,
                    from: previousGroupID,
                    to: record.groupIdHex
                )
            }
            if let appState, appState.visibleChat?.groupIdHex == previousGroupID {
                appState.followReinitializedChat(from: previousGroupID, to: record.groupIdHex)
            }
        } else if record.reinitialized, let successorID = record.successorGroupIdHex, let myAccountId {
            ChatMuteStore.copyGroup(
                accountIdHex: myAccountId,
                from: record.groupIdHex,
                to: successorID
            )
        }
    }

    func applyGroupMutation(_ result: GroupMutationResultFfi) {
        applyGroupChange(details: result.details, managementState: result.managementState)
    }

    /// An invite that reached nobody still returns the current group state.
    func applyGroupMutation(_ result: GroupInviteResultFfi) {
        applyGroupChange(details: result.details, managementState: result.managementState)
    }

    private func applyGroupChange(details: GroupDetailsFfi, managementState: GroupManagementStateFfi) {
        applyGroupDetails(details, managementState: managementState)
        // Group system rows for our own commits are persisted in Marmot but
        // not yet broadcast on the timeline subscription (see whitenoise
        // remember_published_reports). Reload the tail after every mutation,
        // and don't rely on admin/member diffs — optimistic UI updates them
        // before the mutation returns.
        scheduleTimelineTailRefresh()
    }

    func applyOptimisticAdminStatus(memberIdHex: String, isAdmin: Bool) {
        let previousIdentity = groupMlsRefreshIdentity
        var updatedGroup = group
        if isAdmin {
            if !updatedGroup.admins.contains(memberIdHex) {
                updatedGroup.admins.append(memberIdHex)
            }
        } else {
            updatedGroup.admins.removeAll { $0 == memberIdHex }
        }
        group = updatedGroup

        groupMemberDetails = groupMemberDetails.map { member in
            guard member.memberIdHex == memberIdHex else { return member }
            var updated = member
            updated.isAdmin = isAdmin
            return updated
        }
        bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: previousIdentity)

        guard var state = managementState else { return }
        if memberIdHex == state.myAccountIdHex {
            state.isSelfAdmin = isAdmin
        }
        state.memberActions = state.memberActions.map { action in
            guard action.memberIdHex == memberIdHex else { return action }
            var updated = action
            updated.isAdmin = isAdmin
            updated.canPromote = state.isSelfAdmin && !updated.isSelf && !isAdmin
            updated.canDemote = state.isSelfAdmin && !updated.isSelf && isAdmin
            return updated
        }
        state.isLastAdmin = state.isSelfAdmin && group.admins.count <= 1
        state.requiresSelfDemoteBeforeLeave = state.isSelfAdmin
        state.canLeave = !state.requiresSelfDemoteBeforeLeave && !state.leaveRequestPending
        managementState = state
    }

    @discardableResult
    func refreshGroupManagement(announceRosterChanges: Bool = false) async -> Bool {
        guard let appState, let accountRef = appState.activeAccountRef else { return false }
        do {
            let detailsStart = ContinuousClock.now
            let snapshot = try await groupCalls.conversationSnapshot(appState, accountRef, group.groupIdHex)
            logLoadDuration("group.conversation_snapshot", since: detailsStart)
            applyGroupDetails(
                snapshot.details,
                managementState: snapshot.managementState,
                announceRosterChanges: announceRosterChanges
            )
            return true
        } catch {
            return false
        }
    }

    private func applyGroupDetails(
        _ details: GroupDetailsFfi,
        managementState state: GroupManagementStateFfi,
        announceRosterChanges: Bool = false
    ) {
        let previousAdmins = Set(group.admins)
        let previousMemberIds = members.map(\.memberIdHex)
        let previousIdentity = groupMlsRefreshIdentity
        let nextMembers = details.members.map {
            AppGroupMemberRecordFfi(
                memberIdHex: $0.memberIdHex,
                account: $0.account,
                local: $0.local
            )
        }
        let nextMemberIds = nextMembers.map(\.memberIdHex)
        let membersChanged = Self.groupMembersNeedTimelineTailRefresh(
            previousMemberIds: previousMemberIds,
            nextMemberIds: nextMemberIds
        )
        let adminsChanged = Set(details.group.admins) != previousAdmins
        if announceRosterChanges && membersChanged {
            appState?.present(.success(L10n.string("Group membership updated")))
        }
        let previousGroupID = group.groupIdHex
        reconcileLeaveRequest(with: details.group.leaveRequestPending)
        group = details.group
        followSuccessorIfNeeded(from: previousGroupID, to: details.group)
        groupMemberDetails = details.members
        managementState = state
        members = nextMembers
        mentionRosterResolution = .resolved
        bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: previousIdentity)
        if adminsChanged || membersChanged {
            scheduleTimelineTailRefresh()
        }
    }

    func applyGroupRoster(
        _ roster: GroupRosterFfi,
        announceRosterChanges: Bool = false
    ) {
        guard roster.groupIdHex == group.groupIdHex else { return }
        let projection = ConversationGroupRosterProjection(roster: roster)
        let previousAdmins = Set(group.admins)
        let previousMemberIds = members.map(\.memberIdHex)
        let previousIdentity = groupMlsRefreshIdentity
        let nextMembers = projection.memberRecords
        let nextMemberIds = nextMembers.map(\.memberIdHex)
        let nextAdmins = projection.adminIdsHex
        let membersChanged = Self.groupMembersNeedTimelineTailRefresh(
            previousMemberIds: previousMemberIds,
            nextMemberIds: nextMemberIds
        )
        let adminsChanged = Set(nextAdmins) != previousAdmins

        var nextGroup = group
        nextGroup.admins = nextAdmins
        nextGroup.selfMembership = projection.selfMembership
        nextGroup.unrecoverable = projection.isUnrecoverable
        nextGroup.disbanded = projection.isDisbanded
        group = nextGroup
        groupMemberDetails = projection.memberDetails
        members = nextMembers
        groupRosterRevision = projection.revision
        mentionRosterResolution = .resolved
        bumpGroupMlsRefreshGenerationIfNeeded(previousIdentity: previousIdentity)

        if announceRosterChanges && membersChanged {
            appState?.present(.success(L10n.string("Group membership updated")))
        }
        if adminsChanged || membersChanged {
            scheduleTimelineTailRefresh()
        }
    }

    private func reconcileLeaveRequest(with pending: Bool) {
        leaveRequestPending = pending
    }

    static func retainedSystemTimelineItems(
        _ current: [TimelineItem],
        appending item: TimelineItem,
        limit: Int = maxSystemTimelineItems
    ) -> [TimelineItem] {
        let boundedLimit = max(0, limit)
        guard boundedLimit > 0 else { return [] }

        var next = current
        if next.last?.kind == item.kind {
            next[next.count - 1] = TimelineItem(
                id: next[next.count - 1].id,
                kind: item.kind,
                timestamp: item.timestamp
            )
        } else {
            next.append(item)
        }
        if next.count > boundedLimit {
            next.removeFirst(next.count - boundedLimit)
        }
        return next
    }

    private func refreshMembers() async {
        guard let appState,
              appState.canUseRuntimeForForegroundWork,
              let accountRef = appState.activeAccountRef
        else { return }
        if await refreshGroupManagement(announceRosterChanges: true) {
            return
        }
        do {
            let client = try appState.currentMarmotClient()
            let roster = try await client.groupRoster(
                accountRef: accountRef,
                groupIdHex: group.groupIdHex
            )
            applyGroupRoster(roster, announceRosterChanges: true)
        } catch {
            // Silent; the next subscription tick will retry.
        }
    }

    /// Member-detail snapshots also lack the causative group-system record, so
    /// membership diffs refresh the durable timeline instead of adding local
    /// roster rows with receipt-time ordering.
    nonisolated static func groupMembersNeedTimelineTailRefresh(
        previousMemberIds: [String],
        nextMemberIds: [String]
    ) -> Bool {
        nextMemberIds != previousMemberIds
    }

    // MARK: - Send

    func acceptInvite() async -> AppGroupRecordFfi? {
        guard hasPendingInvite,
              inviteActionInFlight == nil,
              let appState,
              let accountRef = appState.activeAccountRef
        else { return nil }
        inviteActionInFlight = .accepting
        defer { inviteActionInFlight = nil }
        for attempt in 0..<2 {
            do {
                let updated = try await performAcceptInvite(
                    accountRef: accountRef,
                    groupIdHex: group.groupIdHex
                )
                applyGroupRecord(updated)
                Haptics.success()
                return updated
            } catch let error as MarmotKitError where error.isAccountWorkerBusy {
                _ = await refreshInviteState()
                if !hasPendingInvite {
                    Haptics.success()
                    return group
                }
                if attempt == 0 {
                    do {
                        try await Task.sleep(nanoseconds: 300_000_000)
                    } catch {
                        return nil
                    }
                    continue
                }
                Haptics.error()
                appState.present(UserFacingError.toast(
                    title: L10n.string("Couldn't accept invitation"),
                    error: error
                ))
                return nil
            } catch let error as MarmotKitError where error.isAccountWorkerResponseTimedOut {
                _ = await refreshInviteState()
                if !hasPendingInvite {
                    Haptics.success()
                    return group
                }
                Haptics.error()
                appState.present(UserFacingError.toast(
                    title: L10n.string("Couldn't confirm invitation"),
                    error: error
                ))
                return nil
            } catch MarmotKitError.PeerPqKeyUnconfirmed {
                await appState.peerPqKeyAlerts.refresh(using: appState)
                Haptics.error()
                appState.present(UserFacingError.toast(
                    title: L10n.string("Security key needs confirmation"),
                    error: MarmotKitError.PeerPqKeyUnconfirmed
                ))
                return nil
            } catch MarmotKitError.GroupInviteNotPending {
                // The invitation was removed or became terminal before this
                // action reached the serialized account worker. Refresh the
                // authoritative row instead of presenting a retryable failure.
                _ = await refreshInviteState()
                if !hasPendingInvite {
                    return group
                }
                Haptics.error()
                appState.present(.warning(L10n.string("This invitation is no longer available.")))
                return nil
            } catch {
                Haptics.error()
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't accept invitation"), error: error))
                return nil
            }
        }
        return nil
    }

    private func performAcceptInvite(
        accountRef: String,
        groupIdHex: String
    ) async throws -> AppGroupRecordFfi {
        guard let appState else { throw CancellationError() }
        return try await groupCalls.acceptInvite(appState, accountRef, groupIdHex)
    }

    private func refreshInviteState() async -> Bool {
        await refreshGroupManagement()
    }

    /// Reads current admin state, since MDK refuses an admin invitee's decline
    /// until it steps down.
    func prepareInviteDecline() async -> InviteDeclinePlan? {
        guard hasPendingInvite, inviteActionInFlight == nil else { return nil }
        inviteActionInFlight = .declining
        defer { inviteActionInFlight = nil }
        _ = await refreshGroupManagement()
        // A failed read keeps the last management state, which includes our own
        // step-down; the window catches up later, so it only fills in for none.
        let capabilities = conversationWindow?.header.capabilities
        return ConversationInvitePresentation.declinePlan(
            requiresStepDown: managementState?.requiresSelfDemoteBeforeLeave
                ?? capabilities?.requiresSelfDemoteBeforeLeave ?? false,
            isLastAdmin: managementState?.isLastAdmin ?? capabilities?.isLastAdmin ?? false
        )
    }

    func declineInvite(steppingDown: Bool = false) async -> AppGroupRecordFfi? {
        guard hasPendingInvite,
              inviteActionInFlight == nil,
              let appState,
              let accountRef = appState.activeAccountRef
        else { return nil }
        inviteActionInFlight = .declining
        defer { inviteActionInFlight = nil }
        do {
            if steppingDown {
                applyGroupMutation(try await inviteDeclineCalls.selfDemote(
                    appState, advisoryPrompter, accountRef, group.groupIdHex
                ))
            }
            let result = try await inviteDeclineCalls.decline(appState, accountRef, group.groupIdHex)
            applyGroupRecord(result.group)
            Haptics.warning()
            return result.group
        } catch let declined as GroupChangeAdvisoryDeclined {
            // Leaving the invite bar cancels the change; only a chosen Wait warns.
            if !Task.isCancelled { appState.present(.warning(declined.advisory.declinedMessage)) }
            return nil
        } catch {
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't decline invitation"), error: error))
            return nil
        }
    }

    func sendPreparedComposerText(_ text: String, draftRevision: MessageDraftRevisionFfi? = nil,
        completion: (@MainActor (Bool) async -> Void)? = nil) async {
        await composer.send(text, draftRevision: draftRevision, completion: completion)
    }

    func sendPreparedMedia(_ attachments: [MediaDraftAttachment], caption: String,
        draftRevision: MessageDraftRevisionFfi? = nil, completion: (@MainActor (Bool) async -> Void)? = nil) async {
        await composer.sendMedia(attachments, caption: caption, draftRevision: draftRevision, completion: completion)
    }

    /// Parks a composed message in the timeline at the Send tap, before any
    /// await. Returns nil when the send can't be staged at all (composer gate,
    /// no active account, empty submission).
    func stagePreparedSend(
        text: String,
        attachments: [MediaDraftAttachment],
        replyTargetMessageIdHex: String?
    ) -> StagedOutgoingSend? {
        composer.stage(
            text: text,
            attachments: attachments,
            replyTargetId: replyTargetMessageIdHex,
            reportsSizeRejection: true
        )
    }

    /// Runs the draft-bound half of a staged send behind every submission
    /// already queued for this conversation. `ConversationDraftStore` admits one
    /// revision-checked submission at a time, so rapid sends serialize here
    /// while their bubbles are already on screen.
    @discardableResult
    func enqueueStagedSubmission(_ submission: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let predecessor = submissionTail
        let task = Task { @MainActor in
            await predecessor?.value
            await submission()
        }
        submissionTail = task
        return task
    }

    func submitStagedSend(
        _ staged: StagedOutgoingSend,
        draftRevision: MessageDraftRevisionFfi? = nil,
        completion: (@MainActor (Bool) async -> Void)? = nil
    ) async -> OutgoingSendSizeRejection? {
        await composer.submit(staged, draftRevision: draftRevision, completion: completion)
    }

    func settleSizeRejectedSend(_ staged: StagedOutgoingSend, rejection: OutgoingSendSizeRejection, restoredToComposer: Bool) {
        if restoredToComposer {
            timelineStore.discardTransientRow(rowId: "msg:\(staged.tempId)")
        }
        let notice = ConversationSendRecovery.notice(for: rejection, restored: restoredToComposer)
        appState?.present(.error(notice.title, message: notice.message))
    }

    func reconcileDraftMediaUploads(_ attachments: [MediaDraftAttachment]) {
        composer.reconcileDraftMediaUploads(attachments)
    }

    /// Settles a staged send that never reached MDK — the bubble stays as the
    /// only copy of the user's message, in the same failed state a publish
    /// failure produces.
    func failStagedSend(_ staged: StagedOutgoingSend) {
        staged.cancelPreparedUploads()
        timelineStore.markFailed(tempId: staged.tempId)
    }

    func forwardDestinations() async throws -> [MessageForwardDestination] {
        guard let appState, let accountRef = appState.activeAccountRef else { return [] }
        let client = try appState.currentMarmotClient()
        let rows = try await client.chatList(accountRef: accountRef, includeArchived: true)
        return MessageForwardDestinationPresentation.destinations(
            from: rows,
            excludingGroupIdHex: group.groupIdHex
        )
    }

    /// Sends exact plaintext to each selected group as a fresh, unattributed
    /// message. Fan-out is sequential so one failed destination does not race
    /// or cancel successful sends to the others.
    func forwardMessage(
        _ message: AppMessageRecordFfi,
        to groupIds: Set<String>
    ) async -> MessageForwardResult {
        await forwardMessages([message], to: groupIds)
    }

    /// Forwards selected text messages in timeline order. Messages and
    /// destinations are processed sequentially so their ordering stays stable
    /// and one destination's failure cannot cancel successful destinations.
    /// Rows with no forwardable plaintext, such as an uncaptioned image, are
    /// skipped rather than failing the batch — that is what lets the selection
    /// bar enable Forward for a mixed selection.
    func forwardMessages(
        _ messages: [AppMessageRecordFfi],
        to groupIds: Set<String>
    ) async -> MessageForwardResult {
        let destinations = groupIds.filter { !$0.isEmpty && $0 != group.groupIdHex }
        let texts = messages.prefix(MessageSelectionPolicy.maximumForwardCount).compactMap {
            MessageForwardingPolicy.forwardableText(for: $0)
        }
        guard !texts.isEmpty,
              !destinations.isEmpty,
              let appState,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient()
        else {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        var successful = Set<String>()
        var failed = Set<String>()
        for destination in destinations {
            do {
                for text in texts {
                    _ = try await client.sendText(
                        accountRef: accountRef,
                        groupIdHex: destination,
                        text: text
                    )
                }
                successful.insert(destination)
            } catch {
                failed.insert(destination)
            }
        }
        if failed.isEmpty {
            Haptics.tap()
        } else {
            Haptics.error()
        }
        return MessageForwardResult(successfulGroupIds: successful, failedGroupIds: failed)
    }

    /// Re-encrypts the selected plaintext media independently for every
    /// destination. Ciphertext references are group-bound and must never be
    /// copied directly between conversations.
    func forwardMedia(
        _ media: MessageMediaAttachment,
        data: Data,
        to groupIds: Set<String>
    ) async -> MessageForwardResult {
        let destinations = groupIds.filter { !$0.isEmpty && $0 != group.groupIdHex }
        guard !destinations.isEmpty,
              let appState,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient()
        else {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        let prepared: MediaDraftAttachment
        do {
            prepared = try await MediaDraftProcessor.preparedAttachment(
                from: data,
                fileName: media.fileName,
                typeIdentifier: nil
            )
        } catch {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        var successful = Set<String>()
        var failed = Set<String>()
        let route = MediaUploadRoute.route(for: [prepared])
        for destination in destinations {
            do {
                switch route {
                case .bytes:
                    _ = try await client.uploadMedia(
                        accountRef: accountRef,
                        groupIdHex: destination,
                        request: MediaUploadRequestFfi(
                            attachments: [prepared.uploadRequest],
                            caption: nil,
                            send: true,
                            blossomServer: nil
                        )
                    )
                case .files:
                    // One control per destination: each is its own MDK operation.
                    let control = MediaFileTransferControlFfi()
                    _ = try await MediaFileUploadRunner.run(
                        [prepared],
                        control: control,
                        limit: maxFileMediaCiphertextBytes()
                    ) { sources in
                        try await client.uploadMediaFiles(
                            accountRef: accountRef,
                            groupIdHex: destination,
                            request: MediaFileUploadRequestFfi(
                                attachments: sources,
                                caption: nil,
                                send: true,
                                blossomServer: nil
                            ),
                            control: control
                        )
                    }
                }
                successful.insert(destination)
            } catch {
                failed.insert(destination)
            }
        }
        if failed.isEmpty {
            Haptics.tap()
        } else {
            Haptics.error()
        }
        return MessageForwardResult(successfulGroupIds: successful, failedGroupIds: failed)
    }

    /// Unsettled token-aware text or replies use MDK's durable pending-edit queue.
    nonisolated static func pendingEditOriginalToken(
        for message: AppMessageRecordFfi,
        unsettledClientToken: String?
    ) -> String? {
        guard let unsettledClientToken, !unsettledClientToken.isEmpty else { return nil }
        switch MessageSemantics.classify(message) {
        case .chat, .reply: return unsettledClientToken
        default: return nil
        }
    }

    func editMessage(_ message: AppMessageRecordFfi, content: String) async -> Bool {
        guard MessageEditingPolicy.canEdit(
                message,
                isDeleted: isDeleted(message.messageIdHex),
                canSendMessages: canSendMessages,
                myAccountId: myAccountId
              ),
              let outgoing = preparedComposerText(content).flatMap(MessageEditingPolicy.normalizedContent),
              let appState,
              let accountRef = appState.activeAccountRef
        else { return false }

        guard outgoing != message.plaintext else { return true }

        let contentTokens = await appState.parseMarkdown(text: outgoing)
        timelineStore.applyOptimisticEdit(
            to: message,
            plaintext: outgoing,
            contentTokens: contentTokens
        )
        do {
            let client = try appState.currentMarmotClient()
            if let originalToken = Self.pendingEditOriginalToken(
                for: message,
                unsettledClientToken: timelineStore.unsettledClientToken(forMessageId: message.messageIdHex)
            ) {
                // A fresh token per revision; MDK publishes it after the original settles.
                _ = try await client.editLocalMessageWithClientToken(
                    accountRef: accountRef,
                    groupIdHex: group.groupIdHex,
                    originalClientToken: originalToken,
                    content: outgoing,
                    editClientToken: UUID().uuidString
                )
            } else {
                _ = try await client.editMessage(
                    accountRef: accountRef,
                    groupIdHex: group.groupIdHex,
                    targetMessageId: message.messageIdHex,
                    content: outgoing
                )
            }
            Haptics.tap()
            return true
        } catch {
            timelineStore.rollbackOptimisticEdit(messageIdHex: message.messageIdHex)
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Send failed"), error: error))
            return false
        }
    }

    // MARK: - Reactions

    /// Hides a message only in this account's local timeline. This path never
    /// invokes Marmot and therefore cannot publish a delete event.
    @discardableResult
    func deleteMessageForMe(_ message: AppMessageRecordFfi) async -> Bool {
        guard let canonical = canonicalDeleteRecord(for: message),
              deleteCapability(for: canonical).canDeleteForMe,
              let accountRef = appState?.activeAccountRef
        else { return false }

        let hidden = MessageHideStore.hideMessage(
            accountRef: accountRef,
            groupIdHex: group.groupIdHex,
            messageIdHex: canonical.messageIdHex
        )
        guard !hidden.isEmpty else { return false }
        timelineStore.setHiddenMessageIds(hidden)
        guard timelineStore.isHidden(canonical.messageIdHex) else { return false }
        await purgeCachedMedia(for: canonical)
        Haptics.warning()
        return true
    }

    /// Deleting a message also removes its decrypted plaintext from the
    /// media caches — hiding or tombstoning the record while its attachments
    /// stay readable on disk would contradict what "delete" promises.
    private func purgeCachedMedia(for record: AppMessageRecordFfi) async {
        let references = mediaItems(for: record).compactMap(\.reference)
        guard !references.isEmpty else { return }
        let hashes = Set(references.map { $0.ciphertextSha256.lowercased() })
        await MessageMediaCache.removeCachedData(forCiphertextHashes: hashes, in: references)
    }

    /// Tombstones a message for every participant. Authorization is rechecked
    /// here so stale UI state cannot request a broader delete scope.
    @discardableResult
    func deleteMessageForEveryone(_ message: AppMessageRecordFfi) async -> Bool {
        guard let canonical = canonicalDeleteRecord(for: message),
              deleteCapability(for: canonical).canDeleteForEveryone,
              let appState, let accountRef = appState.activeAccountRef
        else { return false }
        timelineStore.applyOptimisticDelete(canonical.messageIdHex)
        do {
            let client = try appState.currentMarmotClient()
            _ = try await deleteMessageOperation(
                client,
                accountRef,
                group.groupIdHex,
                canonical.messageIdHex
            )
            await purgeCachedMedia(for: canonical)
            Haptics.warning()
            return true
        } catch {
            timelineStore.rollbackOptimisticDelete(canonical.messageIdHex)
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't delete message"), error: error))
            return false
        }
    }

    // MARK: - Custom emoji sending

    /// The custom-emoji scope while this conversation can still send in it.
    var customEmojiSendScope: CustomEmojiScope? {
        isLocallyReset ? nil : customEmojiScope
    }

    /// Custom emoji the person can send here: the built-ins, then emoji from
    /// installed sets, then catalog entries with a NIP-30 shortcode whose
    /// image a loaded chat row holds.
    /// Read when a picker opens or a send starts, not from `body`.
    var customEmojiSendables: [CustomEmojiSendable] {
        guard customEmojiSendScope != nil else { return [] }
        let catalog = customEmojiCatalog
        var sources: [String: MessageMediaAttachment] = [:]
        for item in timeline {
            for attachment in customEmoji(for: item).inline.values.sorted(by: { $0.id < $1.id }) {
                guard let sha = attachment.reference?.plaintextSha256.lowercased(), sources[sha] == nil else { continue }
                sources[sha] = attachment
            }
        }
        if reactionArtworkScope == customEmojiScope {
            for artwork in reactionArtwork.values.sorted(by: { $0.reactionMessageIdHex < $1.reactionMessageIdHex }) {
                guard let sha = artwork.reference?.plaintextSha256.lowercased(), sources[sha] == nil else { continue }
                sources[sha] = artwork.attachment
            }
        }
        let installed = appState?.emojiSetLibrary.currentInstalledEmoji ?? []
        return CustomEmojiSendCatalog.sendables(catalog: catalog, builtins: CustomEmojiBuiltins.all, installed: installed) {
            sources[$0.plaintextSha256.lowercased()]
        }
    }

    /// Whether the composer offers custom emoji at all. Read from `body`, so
    /// the catalog scan is cached per timeline projection generation.
    var canSendCustomEmoji: Bool {
        guard canSendMessages, canSendMediaAttachments, let scope = customEmojiSendScope else { return false }
        let generation = timelineStore.timelineProjectionGeneration
        let artworkCount = reactionArtwork.count
        if let cached = customEmojiAvailability, cached.generation == generation,
           cached.reactionArtwork == artworkCount, cached.scope == scope {
            return cached.available
        }
        let available = !CustomEmojiBuiltins.all.isEmpty
            || customEmojiCatalog.contains { CustomEmojiSendPolicy.isSendable($0.shortcode) }
        customEmojiAvailability = (generation, artworkCount, scope, available)
        return available
    }

    /// The custom emoji `text` uses, in text order; empty means the ordinary
    /// send path applies.
    func customEmojiUsed(in text: String) -> [CustomEmojiSendable] {
        guard text.contains(":") else { return [] }
        return CustomEmojiSendCatalog.used(in: text, sendables: customEmojiSendables)
    }

    /// Whether this chat has a custom emoji send in flight, from any screen.
    /// The claim lives in the draft store, so a chat reopened mid-upload sees
    /// it too.
    var isSendingCustomEmojiMessage: Bool {
        guard let appState, let scope = customEmojiSendScope else { return false }
        return appState.conversationDraftStore.isUnrevisionedSendInFlight(accountRef: scope.accountRef,
                                                                          groupIdHex: scope.groupIdHex)
    }

    var customEmojiSendErrorMessage: String? { customEmojiComposer.errorMessage }

    /// Whether a new attachment may join the composer now. An accepted
    /// caption must not be left behind with a photo added mid-send.
    var composerAdmitsNewAttachments: Bool { !isSendingCustomEmojiMessage }

    /// The accepted custom emoji submission the composer on screen has not
    /// reconciled yet.
    var acceptedCustomEmojiSend: ConversationDraftStore.UnrevisionedSend? {
        guard let appState, let scope = customEmojiSendScope else { return nil }
        return appState.conversationDraftStore.acceptedUnrevisionedSend(accountRef: scope.accountRef,
                                                                        groupIdHex: scope.groupIdHex)
    }

    func consumeAcceptedCustomEmojiSend(_ id: UUID) {
        guard let appState, let scope = customEmojiSendScope else { return }
        appState.conversationDraftStore.consumeAcceptedUnrevisionedSend(id, accountRef: scope.accountRef,
                                                                        groupIdHex: scope.groupIdHex)
    }

    /// Sends composer text containing custom emoji with `sendTaggedMedia`.
    /// Returns true only once MDK accepted the message. `draft` is the saved
    /// draft form of what was submitted; the draft store clears it (even if
    /// the conversation closes meanwhile) and records it for the composer on
    /// screen to clear. Refused while the chat already has a send in flight,
    /// and a composer still showing an already-accepted submission is not
    /// sent again. On failure the draft stays and an inline error explains
    /// what to do.
    @discardableResult
    func sendCustomEmojiMessage(
        text: String,
        replyTargetId: String?,
        emoji: [CustomEmojiSendable],
        draft: ConversationDraftSnapshot
    ) async -> Bool {
        guard let appState, !isSendingCustomEmojiMessage else { return false }
        guard canSendMessages, canSendMediaAttachments, let scope = customEmojiSendScope else {
            customEmojiComposer.report(.sendFailed)
            return false
        }
        guard !appState.conversationDraftStore.isAcceptedUnrevisionedSend(
            draft, accountRef: scope.accountRef, groupIdHex: scope.groupIdHex) else { return false }
        let submission = CustomEmojiSubmittedDraft(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
                                                   text: text, replyTargetId: replyTargetId, draft: draft)
        return await customEmojiComposer.submit(submission, emoji: emoji)
    }

    func reportCustomEmojiSendError(_ error: CustomEmojiSendError) {
        customEmojiComposer.report(error)
    }

    func dismissCustomEmojiSendError() {
        customEmojiComposer.dismissError()
    }

    private func uploadCustomEmoji(_ request: MediaUploadAttachmentRequestFfi, scope: CustomEmojiScope) async throws -> MediaAttachmentReferenceFfi {
        guard let appState, customEmojiSendScope == scope else { throw CancellationError() }
        let client = try appState.currentMarmotClient()
        let result = try await client.uploadMedia(accountRef: scope.accountRef, groupIdHex: scope.groupIdHex,
            request: MediaUploadRequestFfi(attachments: [request], caption: nil, send: false, blossomServer: nil))
        guard let reference = result.attachments.first?.reference else { throw CustomEmojiSendError.uploadFailed }
        return reference
    }

    // The picker, menu, chips and details share the same optimistic reaction state.
    private enum PendingReaction: Hashable { case add(String), removeAll }
    @ObservationIgnored private var pendingReactions: [String: Set<PendingReaction>] = [:]

    func toggleReaction(_ emoji: String, on message: AppMessageRecordFfi) async {
        let mine = reactions(for: message.messageIdHex).contains { $0.emoji == emoji && $0.mine }
        await performReaction(mine ? .removeAll : .add(emoji), on: message)
    }

    /// The Reactions sheet lists every kind, including those outside the bubble's preview.
    func removeOwnReactions(from message: AppMessageRecordFfi) async {
        await performReaction(.removeAll, on: message)
    }

    private func reconcileReactions(on messageIdHex: String, accountRef: String, me: String) async {
        guard let client = try? appState?.currentMarmotClient(),
              let reactions = try? await client.messageReactions(
                  accountRef: accountRef, groupIdHex: group.groupIdHex, messageIdHex: messageIdHex
              ),
              appState?.activeAccountRef == accountRef
        else { return }
        timelineStore.reactionProjections.reconcileAfterAuthoritativeRead(reactions, target: messageIdHex, me: me)
        if timelineStore.recomputeReactions(for: [messageIdHex]) {
            timelineStore.noteProjectionChanged()
        }
    }

    private func performReaction(_ operation: PendingReaction, on message: AppMessageRecordFfi) async {
        guard canSendMessages,
              let appState, let accountRef = appState.activeAccountRef,
              !message.messageIdHex.isEmpty else { return }
        let me = appState.activeAccount?.accountIdHex ?? ""
        // Different additions can upload together. Unreact clears every owned reaction
        // on this message, so it must not overlap another addition or removal.
        let id = message.messageIdHex
        let pending = pendingReactions[id] ?? []
        guard !pending.contains(.removeAll), operation != .removeAll || pending.isEmpty,
              pendingReactions[id, default: []].insert(operation).inserted else {
            Haptics.warning()
            return
        }
        defer {
            pendingReactions[id]?.remove(operation)
            if pendingReactions[id]?.isEmpty == true { pendingReactions[id] = nil }
        }
        // A `:shortcode:` reaction is sent with its image; one this chat
        // holds no image for can only be removed.
        var customEmoji: CustomEmojiSendable?
        if case .add(let emoji) = operation, let shortcode = CustomEmojiShortcode(reactionContent: emoji) {
            guard canSendMediaAttachments, customEmojiSendScope != nil else { return }
            customEmoji = customEmojiSendables.first { $0.shortcode == shortcode }
            guard customEmoji != nil else { return }
        }

        // Optimistic state we can roll back on failure.
        var addedKey: String?
        var removedRecords: [String: AppMessageRecordFfi] = [:]
        var removals: Set<ReactionRemoval> = []
        var clearedRemoval: ReactionRemoval?

        switch operation {
        case .removeAll:
            removals = Self.reactionRemovalsForUnreact(
                target: message.messageIdHex,
                tallies: reactions(for: message.messageIdHex),
                sender: me
            )
            for removal in removals {
                timelineStore.reactionProjections.insertRemoval(removal)
            }
            // Un-react removes every active reaction from this account on the
            // target, including optimistic records for other emoji.
            removedRecords = timelineStore.reactionProjections.removeMatchingRecords(
                target: message.messageIdHex,
                sender: me
            )
        case .add(let emoji):
            // Re-react: clear any pending optimistic un-react for this
            // target+emoji so the new add isn't immediately subtracted by a
            // stale removal in `timelineStore.recomputeReactions()` (#349). The removal is
            // tracked so failure can re-insert it.
            let pending = ReactionRemoval(
                targetMessageIdHex: message.messageIdHex,
                emoji: emoji,
                sender: me
            )
            if timelineStore.reactionProjections.removeRemoval(pending) {
                clearedRemoval = pending
            }
            // Add: synthesize a kind-7 reaction (emoji in content, `e` tag target).
            let key = "optimistic-\(UUID().uuidString)"
            let synthetic = AppMessageRecordFfi(
                messageIdHex: key,
                direction: "sent",
                groupIdHex: group.groupIdHex,
                sender: me,
                plaintext: emoji,
                kind: MessageSemantics.kindReaction,
                tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, message.messageIdHex])],
                recordedAt: UInt64(Date().timeIntervalSince1970),
                receivedAt: UInt64(Date().timeIntervalSince1970)
            )
            timelineStore.reactionProjections.setRecord(synthetic, forKey: key)
            addedKey = key
        }
        if timelineStore.recomputeReactions(for: [message.messageIdHex]) {
            timelineStore.noteProjectionChanged()
        }
        Haptics.tap()

        do {
            let client = try appState.currentMarmotClient()
            switch operation {
            case .removeAll:
                _ = try await client.unreactFromMessage(
                    accountRef: accountRef,
                    groupIdHex: group.groupIdHex,
                    targetMessageId: message.messageIdHex
                )
            case .add(let emoji):
                if let customEmoji {
                    try await customEmojiSender.sendReaction(customEmoji, to: message.messageIdHex)
                } else {
                    _ = try await client.reactToMessage(
                        accountRef: accountRef, groupIdHex: group.groupIdHex,
                        targetMessageId: message.messageIdHex, emoji: emoji
                    )
                }
            }
        } catch {
            // Nothing to remove: the reaction is already gone, as the optimistic change shows.
            if operation == .removeAll, case .ReactionNotFound = error as? MarmotKitError {
                await reconcileReactions(on: message.messageIdHex, accountRef: accountRef, me: me)
                return
            }
            // Revert the optimistic change.
            if let addedKey { timelineStore.reactionProjections.removeRecord(forKey: addedKey) }
            for removal in removals {
                timelineStore.reactionProjections.removeRemoval(removal)
            }
            if let clearedRemoval { timelineStore.reactionProjections.insertRemoval(clearedRemoval) }
            timelineStore.reactionProjections.restoreRecords(removedRecords)
            if timelineStore.recomputeReactions(for: [message.messageIdHex]) {
                timelineStore.noteProjectionChanged()
            }
            if error is CancellationError { return }
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Reaction failed"), error: error,
                fallbackMessage: (error as? CustomEmojiSendError)?.message))
        }
    }
}
