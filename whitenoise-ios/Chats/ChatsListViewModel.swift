import Foundation
import Observation
import OSLog
import MarmotKit

/// Session cache for the small piece of roster state a DM row needs to resolve
/// through the already-cached profile directory. It is account-scoped because
/// the same MLS group id must never be interpreted through another profile's
/// roster, and bounded because chat-list view models can live for the app
/// session while users switch among several local profiles.
struct ChatListDirectPeerCache {
    private let maxAccounts: Int
    private let maxGroupsPerAccount: Int
    private var peersByAccount: [String: [String: String]] = [:]
    private var accountRecency: [String] = []

    init(maxAccounts: Int = 4, maxGroupsPerAccount: Int = 512) {
        self.maxAccounts = max(1, maxAccounts)
        self.maxGroupsPerAccount = max(1, maxGroupsPerAccount)
    }

    mutating func store(
        accountRef: String,
        peersByGroupId: [String: String],
        rowsByGroupId: [String: ChatListRowFfi]
    ) {
        // A rapid account switch can cancel the replacement snapshot before
        // any rows arrive. Keep the last useful mapping instead of replacing
        // it with an empty partial bind.
        guard !rowsByGroupId.isEmpty else { return }
        let retained = peersByGroupId
            .filter { groupId, peerId in
                !peerId.isEmpty
                    && rowsByGroupId[groupId]?.conversationKind == .direct
            }
            .sorted { lhs, rhs in
                let lhsActivity = rowsByGroupId[lhs.key]?.activitySortAt ?? 0
                let rhsActivity = rowsByGroupId[rhs.key]?.activitySortAt ?? 0
                if lhsActivity != rhsActivity {
                    return lhsActivity > rhsActivity
                }
                return lhs.key < rhs.key
            }
            .prefix(maxGroupsPerAccount)
        peersByAccount[accountRef] = Dictionary(
            uniqueKeysWithValues: retained.map { ($0.key, $0.value) }
        )
        touch(accountRef)
        while accountRecency.count > maxAccounts {
            let evicted = accountRecency.removeFirst()
            peersByAccount[evicted] = nil
        }
    }

    mutating func restore(accountRef: String) -> [String: String] {
        guard let peers = peersByAccount[accountRef] else { return [:] }
        touch(accountRef)
        return peers
    }

    private mutating func touch(_ accountRef: String) {
        accountRecency.removeAll { $0 == accountRef }
        accountRecency.append(accountRef)
    }
}

/// Owns the live list of chats for the currently active account. The list is
/// now driven by Marmot's durable chat-list projection instead of rebuilding
/// previews from account-wide message snapshots on every appearance.
@Observable
@MainActor
final class ChatsListViewModel {
    private static let performanceSignposter = OSSignposter(
        subsystem: "dev.ipf.whitenoise.ios",
        category: "Performance"
    )

    enum ManualUnreadOutcome: Equatable {
        /// Marmot accepted the write and the row it returned was applied.
        case applied
        /// Marmot accepted the write, but the answer was not applied: the account,
        /// the runtime or the task changed, or the chat's row changed during the call.
        case superseded
        /// The call could not be made, or Marmot reported an error.
        case failed
    }

    struct Item: Equatable, Identifiable {
        let row: ChatListRowFfi
        let avatarURL: URL?
        let selectedAvatar: SelectedAvatarFfi?
        let avatarAsset: AvatarAssetFfi?
        let avatarSeed: String
        let title: String
        let isTitlePending: Bool
        let isDirectMessage: Bool?
        let directPeerAccountIdHex: String?
        /// Who invited this account, for rows still awaiting a reply. Marmot's
        /// chat-list row carries no welcomer, so this is enriched separately.
        let inviterAccountIdHex: String?
        let isMuted: Bool
        let previewText: String?
        let previewSymbolName: String?
        let previewExpired: Bool
        let draftPreview: String?
        /// The submitted text of a send whose draft this row still shows; the
        /// row presents it as the pending outgoing message instead of a draft.
        let pendingSendPreview: String?
        let selectedPreview: SelectedChatPreviewFfi?
        let actions: ChatListRowActionsFfi?
        let chatSearchHaystack: String
        let messageSearchHaystack: String
        let searchHaystack: String
        let leaveRequestPending: Bool
        /// MDK holds the avatars of an ended membership, or a blocked person's
        /// picture, until asked; the row shows only what MDK already stored,
        /// and so does every row until the block list says who is blocked.
        let avatarsHeld: Bool
        let isBlockedDirectPeer: Bool

        init(
            row: ChatListRowFfi,
            avatarURL: URL?,
            selectedAvatar: SelectedAvatarFfi? = nil,
            avatarAsset: AvatarAssetFfi? = nil,
            avatarSeed: String? = nil,
            title: String,
            isTitlePending: Bool = false,
            isDirectMessage: Bool? = nil,
            directPeerAccountIdHex: String? = nil,
            inviterAccountIdHex: String? = nil,
            isMuted: Bool = false,
            leaveRequestPending: Bool = false,
            avatarsHeld: Bool = false,
            isBlockedDirectPeer: Bool = false,
            draftSummary: MessageDraftSummaryFfi? = nil,
            groupDescription: String? = nil,
            prepared: PresentedChatRowFfi? = nil,
            pendingSend: PendingDraftSendHandoff? = nil,
            mentionDisplayName: MarkdownMentionResolver? = nil,
            systemEventNaming: GroupSystemEventNaming = .unresolvedIdentities,
            now: Date = Date()
        ) {
            let previewExpired = ChatPreviewRetention.isExpired(row.lastMessage, at: now)
            let previewText = isBlockedDirectPeer
                ? L10n.string("You blocked this user")
                : previewExpired ? nil : Self.sanitizedPreview(
                    from: row.lastMessage,
                    mentionDisplayName: mentionDisplayName,
                    systemEventNaming: systemEventNaming
                )
            self.row = row
            self.avatarURL = avatarURL
            self.selectedAvatar = selectedAvatar
            self.avatarAsset = avatarAsset
            self.avatarSeed = avatarSeed ?? row.groupIdHex
            self.title = title
            self.isTitlePending = isTitlePending
            self.isDirectMessage = isDirectMessage
            self.directPeerAccountIdHex = directPeerAccountIdHex
            self.inviterAccountIdHex = inviterAccountIdHex
            self.isMuted = isMuted
            self.leaveRequestPending = leaveRequestPending
            self.avatarsHeld = avatarsHeld || row.selfMembership != .member || isBlockedDirectPeer
            self.isBlockedDirectPeer = isBlockedDirectPeer
            self.previewText = previewText
            self.previewSymbolName = isBlockedDirectPeer || previewExpired
                ? nil
                : row.lastMessage.flatMap(ChatListAttachmentPresentation.systemImageName(for:))
            self.previewExpired = previewExpired
            self.selectedPreview = prepared?.preview
            var actions = prepared?.actions
            if leaveRequestPending { actions?.canStartLeave = false }
            self.actions = actions
            var pendingSendPreview: String?
            if let prepared {
                if let pendingSend, ChatListDraftHandoff.coversDraftPreview(
                    prepared.preview, draftVersion: prepared.draftVersion, sentRevision: pendingSend.revision
                ) {
                    self.draftPreview = nil
                    pendingSendPreview = ConversationDraftPreview.text(
                        from: pendingSend.submitted, mentionDisplayName: mentionDisplayName
                    ) ?? ""
                } else if case .draft(let draft) = prepared.preview {
                    self.draftPreview = ConversationDraftPreview.preparedText(draft, mentionDisplayName: mentionDisplayName)
                } else {
                    self.draftPreview = nil
                }
            } else {
                self.draftPreview = ConversationDraftPreview.text(from: draftSummary, mentionDisplayName: mentionDisplayName)
            }
            self.pendingSendPreview = pendingSendPreview
            let effectiveDraftPreview = self.draftPreview ?? pendingSendPreview
            self.chatSearchHaystack = Self.makeSearchHaystack([
                title,
                groupDescription
            ])
            self.messageSearchHaystack = Self.makeSearchHaystack([
                isBlockedDirectPeer ? nil : previewText,
                effectiveDraftPreview
            ])
            self.searchHaystack = Self.makeSearchHaystack([
                self.chatSearchHaystack.isEmpty ? nil : self.chatSearchHaystack,
                self.messageSearchHaystack.isEmpty ? nil : self.messageSearchHaystack
            ])
        }

        var id: String { row.groupIdHex }
        var unreadCount: UInt64 { row.unreadCount }
        var hasUnread: Bool { row.hasUnread }
        var unreadMentionCount: UInt64 { row.unreadMentionCount }
        var hasUnreadMention: Bool { row.unreadMention || row.unreadMentionCount > 0 }
        var isPinned: Bool { row.pinned }
        var isArchived: Bool { row.archived }
        var isDisbanding: Bool { row.disbanding }
        var isDisbanded: Bool { row.lifecycleState == .disbanded }
        var selfMembership: SelfMembershipFfi { row.selfMembership }
        var isActiveMember: Bool {
            !leaveRequestPending
                && GroupManagementPresentation.isActiveChatListMember(row.selfMembership)
        }
        var departureStatus: ChatDepartureStatus? {
            ChatDepartureStatus.status(
                membership: selfMembership,
                leaveRequestPending: leaveRequestPending,
                pendingConfirmation: row.pendingConfirmation
            )
        }
        var departureAction: ChatDepartureAction? {
            if let actions {
                if actions.canStartLeave { return .leave }
                if actions.canDeleteLocal { return .deleteLocally }
                return nil
            }
            return ChatDepartureAction.action(
                membership: selfMembership,
                leaveRequestPending: leaveRequestPending
            )
        }
        var belongsToLeft: Bool { !isActiveMember || isDisbanding || isDisbanded }
        var firstUnreadMessageIdHex: String? { row.firstUnreadMessageIdHex }
        var lastMessage: ChatListMessagePreviewFfi? { previewExpired ? nil : row.lastMessage }
        var projectedGroup: AppGroupRecordFfi {
            AppGroupRecordFfi(
                groupIdHex: row.groupIdHex,
                endpoint: "",
                // The displayed contact title is passed separately to the conversation.
                // Using it as a group name briefly gives DMs group chrome and avatar seeds.
                name: ContentSanitizer.groupName(row.groupName) ?? "",
                description: "",
                admins: [],
                relays: [],
                nostrGroupIdHex: "",
                avatarUrl: row.avatarUrl,
                avatarDim: nil,
                avatarThumbhash: nil,
                imageHashHex: row.avatar?.imageHashHex,
                encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                    componentId: 0,
                    component: "",
                    required: false,
                    version: nil,
                    mediaFormat: "",
                    allowedLocatorKinds: [],
                    defaultBlobEndpoints: []
                ),
                archived: row.archived,
                pendingConfirmation: row.pendingConfirmation,
                selfMembership: selfMembership,
                leaveRequestPending: row.leaveRequestPending,
                leaveRequestedAtMs: row.leaveRequestedAtMs,
                leaveBlocked: row.leaveBlocked,
                disbanding: row.disbanding,
                disbandRequest: row.disbandRequest,
                disbanded: row.lifecycleState == .disbanded,
                welcomerAccountIdHex: inviterAccountIdHex,
                viaWelcomeMessageIdHex: nil
            )
        }

        static func sanitizedTitle(for row: ChatListRowFfi) -> String {
            if let name = ContentSanitizer.groupName(row.groupName) { return name }
            if let name = ContentSanitizer.groupName(row.title) { return name }
            return IdentityFormatter.short(row.groupIdHex)
        }

        private static func sanitizedPreview(
            from preview: ChatListMessagePreviewFfi?,
            mentionDisplayName: MarkdownMentionResolver?,
            systemEventNaming: GroupSystemEventNaming
        ) -> String? {
            preview.flatMap {
                ContentSanitizer.messagePreviewLine(
                    MessagePreview.body(
                        $0,
                        mentionDisplayName: mentionDisplayName,
                        systemEventNaming: systemEventNaming
                    ),
                    maxLength: 140
                )
            }
        }

        private static func makeSearchHaystack(_ parts: [String?]) -> String {
            parts
                .compactMap { $0 }
                .joined(separator: " ")
                .localizedLowercase
        }
    }

    enum ListMode: Hashable {
        case window(ChatListViewFfi)
        case complete
    }

    private(set) var listMode: ListMode = .complete
    private(set) var windowSnapshot: ChatListWindowSnapshotFfi?
    private(set) var isPaging = false
    private(set) var pageError: String?
    @ObservationIgnored private var windowSubscription: (any ChatListWindowFeed)?
    @ObservationIgnored private var windowCommandTask: Task<Void, Never>?
    @ObservationIgnored private var windowCursor: ProjectionSequenceCursor?
    @ObservationIgnored private var destinationItems: [String: Item] = [:]
    @ObservationIgnored private var bindID = UUID()
    @ObservationIgnored var windowWillChange: ((ChatListWindowSnapshotFfi) -> Void)?

    private(set) var items: [Item] = []
    private(set) var archivedItems: [Item] = []
    /// Advances only when the published row collections actually change.
    /// Views can key derived projections from this instead of rebuilding them
    /// repeatedly during a single SwiftUI body evaluation.
    private(set) var visibleRowsRevision = 0
    private(set) var isLoading: Bool = false
    private(set) var loadError: String?

    private weak var appState: AppState?
    @ObservationIgnored private let draftStore: ConversationDraftStore
    private var chatListTask: Task<Void, Never>?
    @ObservationIgnored private var previewExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var muteExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var titleFallbackGrace = ChatTitleFallbackGrace()
    @ObservationIgnored private var titleFallbackGraceTask: Task<Void, Never>?
    private var chatListTaskID: UUID?
    private var avatarEnrichmentTask = OwnedTask()
    private var pendingChatListUpdateTask: Task<Void, Never>?
    private(set) var currentAccount: String?
    private var rowByGroupId: [String: ChatListRowFfi] = [:]
    private var itemByGroupId: [String: Item] = [:]
    private var pendingChatListRowsByGroupId: [String: ChatListRowFfi] = [:]
    private var avatarAssetsByGroupId: [String: AvatarAssetFfi] = [:]
    private var preparedRowsByGroupId: [String: PresentedChatRowFfi] = [:]
    private var selectedPresentationByGroupId: [String: ConversationPresentationFfi] = [:]
    private var presentedCursor = PresentedChatListCursor()
    private var deferredPresentedSnapshot: PresentedChatListSnapshotFfi?
    private var avatarURLByGroupId: [String: String] = [:]
    private var groupDescriptionByGroupId: [String: String] = [:]
    private var locallyMutatedGroupDescriptionIds: Set<String> = []
    private var groupDescriptionsLoadedForAccount: String?
    @ObservationIgnored private var groupDescriptionLoadTask: Task<Void, Never>?
    @ObservationIgnored private var groupDescriptionLoadTaskID: UUID?
    private var directPeerAccountIdByGroupId: [String: String] = [:]
    private var inviterAccountIdByGroupId: [String: String] = [:]
    private var inviterLookupCompletedGroupIds: Set<String> = []
    private var inviterLookupFailureCountByGroupId: [String: Int] = [:]
    private var retainedDirectPeerCache = ChatListDirectPeerCache()
    private var directPeerLookupCompletedGroupIds: Set<String> = []
    private var pendingDirectPeerRefreshGroupIds: Set<String> = []
    @ObservationIgnored private var defersPinOrderSnapshots = false
    @ObservationIgnored private var pinOrderUITransitionID: UUID?

    private static let chatListUpdateCoalescingDelayNanoseconds: UInt64 = 16_000_000
    private static let liveSubscriptionInitialRetryDelayNanoseconds: UInt64 = 500_000_000
    private static let liveSubscriptionMaximumRetryDelayNanoseconds: UInt64 = 8_000_000_000
    private static let rowEnrichmentRetryDelayNanoseconds: UInt64 = 1_000_000_000
    private static let inviterEnrichmentBatchLimit = 8
    private nonisolated static let inviterLookupFailureLimit = 3

    typealias ProjectionClientResolver = @MainActor (AppState) throws -> any ChatListProjectionClient

    @ObservationIgnored private let projectionClient: ProjectionClientResolver

    init(
        appState: AppState,
        projectionClient: @escaping ProjectionClientResolver = ChatsListViewModel.runtimeProjectionClient
    ) {
        self.appState = appState
        self.draftStore = appState.conversationDraftStore
        self.projectionClient = projectionClient
    }

    private static func runtimeProjectionClient(_ appState: AppState) throws -> any ChatListProjectionClient {
        try appState.currentMarmotClient()
    }

    isolated deinit {
        previewExpiryTask?.cancel()
        muteExpiryTask?.cancel()
        titleFallbackGraceTask?.cancel()
        chatListTask?.cancel()
        windowCommandTask?.cancel()
        avatarEnrichmentTask.cancel()
        pendingChatListUpdateTask?.cancel()
        groupDescriptionLoadTask?.cancel()
    }

    /// Begin (or rebind, when `accountRef` changes) the projected chat-list
    /// subscription.
    func bind(accountRef: String?, force: Bool = false, mode: ListMode = .complete) async {
        if currentAccount == accountRef, listMode == mode, !force { return }
        let binding = UUID()
        bindID = binding
        let previous = chatListTask
        let commands = windowCommandTask
        previous?.cancel()
        commands?.cancel()
        chatListTaskID = nil
        windowSubscription = nil
        windowCommandTask = nil
        windowCursor = nil
        if currentAccount != accountRef {
            items = []
            archivedItems = []
            itemByGroupId = [:]
            destinationItems = [:]
            titleFallbackGrace.reset()
            titleFallbackGraceTask?.cancel()
            titleFallbackGraceTask = nil
            visibleRowsRevision &+= 1
        }
        await previous?.value
        await commands?.value
        guard bindID == binding, !Task.isCancelled else { return }
        let preservesWindowSnapshot = currentAccount == accountRef && listMode == mode
        listMode = mode
        if !preservesWindowSnapshot {
            windowSnapshot = nil
        }
        isPaging = false
        pageError = nil
        chatListTask = nil
        chatListTaskID = nil
        presentedCursor = PresentedChatListCursor()
        deferredPresentedSnapshot = nil
        muteExpiryTask?.cancel()
        muteExpiryTask = nil
        avatarEnrichmentTask.cancel()
        pendingChatListUpdateTask?.cancel()
        pendingChatListUpdateTask = nil
        defersPinOrderSnapshots = false
        pinOrderUITransitionID = nil
        if currentAccount != accountRef {
            destinationItems = [:]
            if let currentAccount {
                retainedDirectPeerCache.store(
                    accountRef: currentAccount,
                    peersByGroupId: directPeerAccountIdByGroupId,
                    rowsByGroupId: rowByGroupId
                )
            }
            let hadPublishedRows = !items.isEmpty || !archivedItems.isEmpty
            selectedPresentationByGroupId = [:]
            preparedRowsByGroupId = [:]
            avatarAssetsByGroupId = [:]
            rowByGroupId = [:]
            itemByGroupId = [:]
            items = []
            archivedItems = []
            if hadPublishedRows {
                visibleRowsRevision &+= 1
            }
            pendingChatListRowsByGroupId = [:]
            avatarURLByGroupId = [:]
            groupDescriptionByGroupId = [:]
            locallyMutatedGroupDescriptionIds = []
            groupDescriptionsLoadedForAccount = nil
            groupDescriptionLoadTask?.cancel()
            groupDescriptionLoadTask = nil
            groupDescriptionLoadTaskID = nil
            directPeerAccountIdByGroupId = accountRef.map {
                retainedDirectPeerCache.restore(accountRef: $0)
            } ?? [:]
            inviterAccountIdByGroupId = [:]
            inviterLookupCompletedGroupIds = []
            inviterLookupFailureCountByGroupId = [:]
            directPeerLookupCompletedGroupIds = []
            pendingDirectPeerRefreshGroupIds = []
        }
        loadError = nil

        guard let accountRef else {
            currentAccount = nil
            return
        }
        guard !Task.isCancelled else { return }
        guard let appState, appState.canUseLiveRuntimeWork else { return }
        currentAccount = accountRef
        isLoading = true
        startLiveUpdates(accountRef: accountRef)
    }

    private func startLiveUpdates(accountRef: String) {
        guard let appState else { return }
        let resolveProjectionClient = projectionClient
        let taskID = UUID()
        chatListTaskID = taskID
        chatListTask = Task { @MainActor [weak self, weak appState] in
            // One host load stage per open attempt: subscription open to first installed rows.
            var loadStage: (operation: HostPerformanceOperationFfi, timing: ProductAnalyticsRecorder.Timing?)?
            func finishLoad(_ outcome: HostPerformanceOutcomeFfi) {
                guard let stage = loadStage else { return }
                loadStage = nil
                appState?.productAnalytics.recordStage(stage.operation, since: stage.timing, outcome: outcome)
            }
            defer {
                finishLoad(.cancelled)
                self?.finishChatListTask(taskID: taskID)
            }
            var retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
            while !Task.isCancelled {
                do {
                    guard let appState, appState.canUseLiveRuntimeWork else { return }
                    if case .window(let view) = self?.listMode {
                        let projection = try resolveProjectionClient(appState)
                        loadStage = (
                            view == .archived ? .archivedChatListLoad : .chatListLoad,
                            appState.productAnalytics.beginTiming()
                        )
                        let subscription = try await projection.openChatListWindowFeed(accountRef: accountRef, view: view)
                        guard let initial = await Task.detached(priority: .utility, operation: {
                            subscription.snapshot()
                        }).value, !Task.isCancelled,
                              self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true else { return }
                        self?.windowSubscription = subscription
                        defer {
                            if self?.windowSubscription === subscription {
                                self?.windowSubscription = nil
                                self?.windowCursor = nil
                            }
                        }
                        self?.windowCursor = ProjectionSequenceCursor(
                            generation: initial.subscriptionGeneration, sequence: initial.sequence
                        )
                        self?.installWindowSnapshot(initial)
                        finishLoad(.success)
                        while let update = try await subscription.nextCancellable() {
                            guard !Task.isCancelled,
                                  self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true else { return }
                            guard self?.windowCursor?.generation == update.subscriptionGeneration else { break }
                            self?.acceptWindowSnapshot(update)
                            retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
                        }
                        self?.windowSubscription = nil
                        self?.windowCursor = nil
                        try Task.checkCancellation()
                        try await Task.sleep(nanoseconds: retryDelay)
                        continue
                    }
                    let client = try appState.currentMarmotClient()
                    loadStage = (.chatListLoad, appState.productAnalytics.beginTiming())
                    let chatListSub = try await client.openPresentedChatList(
                        accountRef: accountRef,
                        includeArchived: true
                    )
                    guard !Task.isCancelled,
                          self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true
                    else { return }
                    guard let snapshot = await client.presentedChatListSubscriptionSnapshot(chatListSub) else {
                        throw CancellationError()
                    }
                    guard !Task.isCancelled,
                          appState.canUseLiveRuntimeWork,
                          self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true
                    else { return }
                    self?.loadError = nil
                    self?.presentedCursor = PresentedChatListCursor(initial: snapshot)
                    self?.applyPresentedSnapshot(snapshot.snapshot)
                    self?.isLoading = false
                    finishLoad(.success)

                    while let update = try await chatListSub.nextCancellable() {
                        guard !Task.isCancelled,
                              appState.canUseLiveRuntimeWork,
                              self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true
                        else { return }
                        retryDelay = Self.liveSubscriptionInitialRetryDelayNanoseconds
                        guard let self else { return }
                        if self.presentedCursor.requiresReopen(update) { break }
                        guard self.presentedCursor.accept(update) else { continue }
                        self.applyPresentedSnapshot(update.snapshot)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    finishLoad(.failure)
                    guard !Task.isCancelled,
                          appState?.canUseLiveRuntimeWork == true,
                          self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true
                    else { return }
                    if self?.rowByGroupId.isEmpty == true {
                        self?.loadError = UserFacingError.message(for: error)
                    }
                    self?.isLoading = false
                }
                guard !Task.isCancelled,
                      appState?.canUseLiveRuntimeWork == true,
                      self?.ownsChatListTask(taskID: taskID, accountRef: accountRef) == true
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

    private func installWindowSnapshot(_ snapshot: ChatListWindowSnapshotFfi) {
        if !PresentedChatRowFfi.sameContent(windowSnapshot?.rows, snapshot.rows) { windowWillChange?(snapshot) }
        windowSnapshot = snapshot
        loadError = nil
        isLoading = false
        applyPresentedRows(snapshot.rows)
    }

    private func acceptWindowSnapshot(_ snapshot: ChatListWindowSnapshotFfi) {
        guard windowCursor?.accept(generation: snapshot.subscriptionGeneration, sequence: snapshot.sequence) == true else { return }
        installWindowSnapshot(snapshot)
    }

    func setVisibleWindowAnchor(_ groupId: String) {
        guard windowSnapshot?.rows.contains(where: { $0.row.groupIdHex == groupId }) == true else { return }
        if case .retained(let current, _) = windowSnapshot?.anchor, current == groupId { return }
        enqueueWindowCommand { subscription, sequence in
            try await subscription.setVisibleAnchor(sequence: sequence, groupIdHex: groupId)
        }
    }

    func pageWindow(_ direction: ChatListPageDirectionFfi) async {
        guard !isPaging, let snapshot = windowSnapshot,
              direction == .forward ? snapshot.hasMoreAfter : snapshot.hasMoreBefore else { return }
        isPaging = true
        let binding = bindID
        defer { if bindID == binding { isPaging = false } }
        enqueueWindowCommand { subscription, sequence in
            try await subscription.page(sequence: sequence, direction: direction, count: 50)
        }
        await windowCommandTask?.value
    }

    func returnWindowToTop() async {
        enqueueWindowCommand { subscription, sequence in
            try await subscription.returnToTop(sequence: sequence)
        }
        await windowCommandTask?.value
    }

    private func enqueueWindowCommand(
        _ operation: @escaping (any ChatListWindowFeed, UInt64) async throws -> ChatListWindowSnapshotFfi
    ) {
        guard let subscription = windowSubscription else { return }
        let previous = windowCommandTask
        windowCommandTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.windowSubscription === subscription else { return }
            guard let sequence = self.windowCursor?.sequence else { return }
            do {
                let snapshot = try await operation(subscription, sequence)
                guard !Task.isCancelled, self.windowSubscription === subscription else { return }
                self.pageError = nil
                self.acceptWindowSnapshot(snapshot)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.windowSubscription === subscription else { return }
                switch error {
                case MarmotKitError.ChatWindowStale:
                    // The receive loop owns reconciliation; a later action uses its latest sequence.
                    self.pageError = L10n.string("Chats changed while loading. Try again.")
                case MarmotKitError.ChatWindowAnchorOutside:
                    break
                default:
                    self.pageError = UserFacingError.message(for: error)
                }
            }
        }
    }

    func allUnreadItems() async throws -> [Item] {
        guard let currentAccount, let appState else { return [] }
        let snapshot = try await appState.currentMarmotClient().presentedChatList(
            accountRef: currentAccount, includeArchived: false
        )
        guard self.currentAccount == currentAccount else { throw CancellationError() }
        let muteLookup = currentMuteLookup()
        return snapshot.rows.filter {
            !$0.row.pendingConfirmation && $0.row.selfMembership == .member
                && !$0.row.leaveRequestPending && !$0.row.disbanding && $0.row.lifecycleState != .disbanded
                && ($0.row.hasUnread || $0.row.manuallyMarkedUnread)
        }.map { makeItem(for: $0.row, muteLookup: muteLookup, selected: $0.presentation, prepared: $0) }
    }

    /// Re-pull the durable rows from local storage. This keeps pull-to-refresh
    /// and list reappearance useful without doing an account-wide message scan.
    func refreshRows() async {
        guard let accountRef = currentAccount,
              let appState,
              appState.canUseLiveRuntimeWork
        else { return }
        if case .window = listMode {
            // Keep the current viewport when returning from a conversation.
            return
        }
        do {
            let cursor = presentedCursor
            let snapshot = try await appState.currentMarmotClient().presentedChatList(
                accountRef: accountRef,
                includeArchived: true
            )
            guard !Task.isCancelled, currentAccount == accountRef, presentedCursor == cursor else { return }
            applyPresentedSnapshot(snapshot)
        } catch is CancellationError {
            return
        } catch {
            // Non-fatal: subscription updates remain authoritative.
        }
    }

    /// Resolves one just-created or deep-linked destination directly from the
    /// durable keyed projection instead of waiting for a broad subscription
    /// update to happen to deliver it.
    func refreshRow(groupIdHex: String, retainAsDestination: Bool = true) async {
        guard let accountRef = currentAccount, let appState else { return }
        guard
              appState.canUseLiveRuntime
        else { return }
        if rowByGroupId[groupIdHex] == nil,
           let created = appState.createdChatListRow(accountRef: accountRef, groupIdHex: groupIdHex) {
            applyChatListRow(created)
            if retainAsDestination { destinationItems[groupIdHex] = itemByGroupId[groupIdHex] }
        }
        do {
            let previousItem = item(groupIdHex: groupIdHex)
            if retainAsDestination { destinationItems[groupIdHex] = previousItem }
            let taskID = chatListTaskID
            let generation = appState.runtimeGeneration
            guard let row = try await readPresentedRow(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            ), !Task.isCancelled, currentAccount == accountRef, chatListTaskID == taskID,
               item(groupIdHex: groupIdHex) == previousItem,
               appState.runtimeGeneration == generation, appState.canUseLiveRuntime
            else { return }
            preparedRowsByGroupId[groupIdHex] = row
            selectedPresentationByGroupId[groupIdHex] = row.presentation
            avatarAssetsByGroupId[groupIdHex] = row.avatarAsset
            applyChatListRow(row.row)
            if retainAsDestination { destinationItems[groupIdHex] = itemByGroupId[groupIdHex] }
        } catch is CancellationError {
            return
        } catch {
            // The subscription remains authoritative and may still deliver it.
        }
    }

    /// Opening a chat clears its manual unread reminder, as Mark Read does.
    /// The conversation's read marker only calls Marmot when the read position
    /// advances, so a reminder on an already-read chat would otherwise survive
    /// the visit. A chat with unread messages is left to the read marker, whose
    /// mark also clears the reminder. Best-effort: Mark Read still clears it.
    func clearManualUnreadReminderOnOpen(groupIdHex: String) async {
        guard let previousItem = item(groupIdHex: groupIdHex),
              previousItem.row.manuallyMarkedUnread, previousItem.row.unreadCount == 0
        else { return }
        // The result is ignored. A newer row or a failure leaves the reminder to the
        // subscription and to Mark Read.
        await setManuallyUnread(groupIdHex: groupIdHex, manuallyUnread: false)
    }

    /// Sets or clears a chat's manual unread reminder and applies the row Marmot
    /// returns. `.applied` means the row was applied. `.superseded` means Marmot
    /// accepted the write but its answer was not applied, because the account,
    /// the runtime or the task changed, or the chat's row changed during the call.
    /// `.failed` means the call could not be made or Marmot reported an error.
    @discardableResult
    func setManuallyUnread(groupIdHex: String, manuallyUnread: Bool) async -> ManualUnreadOutcome {
        guard let accountRef = currentAccount, let appState, appState.canUseLiveRuntimeWork else { return .failed }
        do {
            let generation = appState.runtimeGeneration
            let startedRow = item(groupIdHex: groupIdHex)?.row
            let row = try await projectionClient(appState).setChatManuallyUnread(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                manuallyUnread: manuallyUnread
            )
            guard !Task.isCancelled, currentAccount == accountRef,
                  appState.runtimeGeneration == generation,
                  // A newer row from the subscription wins; it carries the change too.
                  item(groupIdHex: groupIdHex)?.row == startedRow
            else { return .superseded }
            if let row {
                applyChatListRow(row)
                // Keep the retained destination copy current: the window may drop this chat, and a stale copy
                // would make every foreground resume send the same clear again.
                if destinationItems[groupIdHex] != nil {
                    destinationItems[groupIdHex] = itemByGroupId[groupIdHex]
                }
            }
            return .applied
        } catch {
            return .failed
        }
    }

    private func readPresentedRow(accountRef: String, groupIdHex: String) async throws -> PresentedChatRowFfi? {
        guard let appState else { return nil }
        return try await projectionClient(appState).presentedChatListRow(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// O(1) lookup for a chat-list item by its group id, backed by the
    /// id-keyed `itemByGroupId` map. Views that resolve a single row by id
    /// (e.g. deep-link destinations) should use this instead of scanning the
    /// published `items`/`archivedItems` arrays in `body`.
    func item(groupIdHex: String) -> Item? {
        itemByGroupId[groupIdHex] ?? destinationItems[groupIdHex]
    }

    func retainDestination(groupIdHex: String) {
        destinationItems = item(groupIdHex: groupIdHex).map { [groupIdHex: $0] } ?? [:]
    }

    /// Forwarding should use the same live, enriched projection as the chat
    /// list so newly-arrived rows and resolved direct-chat names are preserved.
    func forwardDestinations(excludingGroupIdHex currentGroupIdHex: String) async throws -> [MessageForwardDestination] {
        guard let currentAccount, let appState else { return [] }
        let generation = appState.runtimeGeneration
        let snapshot = try await appState.currentMarmotClient().presentedChatList(
            accountRef: currentAccount, includeArchived: true
        )
        guard self.currentAccount == currentAccount, generation == appState.runtimeGeneration else { throw CancellationError() }
        let muteLookup = currentMuteLookup()
        return MessageForwardDestinationPresentation.destinations(
            from: snapshot.rows.map { makeItem(for: $0.row, muteLookup: muteLookup, selected: $0.presentation, prepared: $0) },
            excludingGroupIdHex: currentGroupIdHex
        )
    }

    func incomingFileDestinations() async throws -> IncomingFileChatPicker.Destinations? {
        guard let currentAccount, let appState, appState.canUseLiveRuntimeWork else { return nil }
        let generation = appState.runtimeGeneration
        let snapshot = try await appState.currentMarmotClient().presentedChatList(
            accountRef: currentAccount, includeArchived: true
        )
        guard self.currentAccount == currentAccount, generation == appState.runtimeGeneration else { throw CancellationError() }
        let muteLookup = currentMuteLookup()
        return IncomingFileChatPicker.Destinations(
            accountRef: currentAccount,
            items: IncomingFileChatPicker.destinations(
                from: snapshot.rows.map { makeItem(for: $0.row, muteLookup: muteLookup, selected: $0.presentation, prepared: $0) }
            )
        )
    }

    func applyPresentedSnapshot(_ snapshot: PresentedChatListSnapshotFfi) {
        if defersPinOrderSnapshots {
            deferredPresentedSnapshot = snapshot
            return
        }
        let timing = appState?.productAnalytics.beginTiming()
        defer { appState?.productAnalytics.recordTiming(.inboxSnapshot, since: timing) }

        applyPresentedRows(snapshot.rows)
    }

    private func applyPresentedRows(_ rows: [PresentedChatRowFfi]) {
        preparedRowsByGroupId = Dictionary(rows.map { ($0.row.groupIdHex, $0) }, uniquingKeysWith: { _, latest in latest })
        avatarAssetsByGroupId = Dictionary(rows.compactMap { row in
            row.avatarAsset.map { (row.row.groupIdHex, $0) }
        }, uniquingKeysWith: { _, latest in latest })
        selectedPresentationByGroupId = Dictionary(
            rows.map { ($0.row.groupIdHex, $0.presentation) }, uniquingKeysWith: { _, latest in latest }
        )
        for row in rows {
            directPeerAccountIdByGroupId[row.row.groupIdHex] = row.presentation.peerId
        }
        applyChatListSnapshot(rows.map(\.row))
        for id in destinationItems.keys {
            if let updated = itemByGroupId[id] { destinationItems[id] = updated }
        }
    }

    func applyChatListSnapshot(_ snapshot: [ChatListRowFfi]) {
        loadError = nil
        pendingChatListUpdateTask?.cancel()
        pendingChatListUpdateTask = nil
        pendingChatListRowsByGroupId = [:]
        let previousRows = rowByGroupId
        let previousItems = itemByGroupId
        var nextRows: [String: ChatListRowFfi] = [:]
        var nextItems: [String: Item] = [:]
        var changed = false
        let muteLookup = currentMuteLookup()
        for row in snapshot {
            let item = makeItem(for: row, muteLookup: muteLookup)
            nextRows[row.groupIdHex] = row
            nextItems[row.groupIdHex] = item
            if previousRows[row.groupIdHex] != row || previousItems[row.groupIdHex] != item {
                changed = true
            }
        }
        if Set(previousRows.keys) != Set(nextRows.keys) {
            changed = true
        }
        rowByGroupId = nextRows
        itemByGroupId = nextItems
        pruneEnrichmentCaches(toSurviving: Set(rowByGroupId.keys))
        if changed {
            publishItems()
        }
        scheduleRowEnrichment(for: snapshot)
    }

    /// Applies Marmot's complete authoritative pin order without waiting for
    /// the matching subscription snapshot to make its round trip through the
    /// row coalescer.
    func applyPinnedOrder(_ orderedGroupIds: [String]) {
        let positions = Dictionary(
            uniqueKeysWithValues: orderedGroupIds.enumerated().map { ($0.element, UInt32($0.offset)) }
        )
        var changed = false
        let muteLookup = currentMuteLookup()

        for groupId in Array(rowByGroupId.keys) {
            guard var row = rowByGroupId[groupId] else { continue }
            let position = positions[groupId]
            let pinned = position != nil
            guard row.pinned != pinned || row.pinnedPosition != position else { continue }

            row.pinned = pinned
            row.pinnedPosition = position
            rowByGroupId[groupId] = row
            itemByGroupId[groupId] = makeItem(for: row, muteLookup: muteLookup)
            changed = true
        }

        if changed {
            publishItems()
        }
    }

    /// Intersect the parallel enrichment caches/sets down to the surviving
    /// group-id key set after a full snapshot rebuild. A snapshot never calls
    /// `removeChatListRow`, so groups that drop out of the list between
    /// snapshots would otherwise strand entries in these collections for the
    /// lifetime of the account binding. Mirrors `removeChatListRow`'s per-group
    /// cleanup for every group absent from the snapshot.
    private func pruneEnrichmentCaches(toSurviving surviving: Set<String>) {
        avatarURLByGroupId = Self.intersecting(avatarURLByGroupId, with: surviving)
        directPeerAccountIdByGroupId = Self.intersecting(directPeerAccountIdByGroupId, with: surviving)
        inviterAccountIdByGroupId = Self.intersecting(inviterAccountIdByGroupId, with: surviving)
        inviterLookupCompletedGroupIds = Self.intersecting(
            inviterLookupCompletedGroupIds,
            with: surviving
        )
        inviterLookupFailureCountByGroupId = Self.intersecting(
            inviterLookupFailureCountByGroupId,
            with: surviving
        )
        directPeerLookupCompletedGroupIds = Self.intersecting(
            directPeerLookupCompletedGroupIds,
            with: surviving
        )
        pendingDirectPeerRefreshGroupIds = Self.intersecting(
            pendingDirectPeerRefreshGroupIds,
            with: surviving
        )
    }

    /// Pure helper: keep only the dictionary entries whose key survives.
    static func intersecting<Value>(
        _ cache: [String: Value],
        with surviving: Set<String>
    ) -> [String: Value] {
        cache.filter { surviving.contains($0.key) }
    }

    /// Pure helper: keep only the set members that survive.
    static func intersecting(
        _ ids: Set<String>,
        with surviving: Set<String>
    ) -> Set<String> {
        ids.intersection(surviving)
    }

    func applyChatListRow(_ row: ChatListRowFfi) {
        pendingChatListRowsByGroupId[row.groupIdHex] = nil
        if storeRow(row) {
            publishItems()
        }
        scheduleRowEnrichment(for: [row])
    }

    func enqueueChatListRowUpdate(_ row: ChatListRowFfi) {
        enqueueChatListRow(row)
    }

    func beginPinOrderUITransition() -> UUID {
        let transitionID = UUID()
        defersPinOrderSnapshots = true
        pinOrderUITransitionID = transitionID
        return transitionID
    }

    /// Finishes the short host-side transition used while the system swipe
    /// drawer closes. A successful command supplies Marmot's authoritative
    /// order; an unsuccessful command falls back to any deferred snapshot.
    @discardableResult
    func finishPinOrderUITransition(
        transitionID: UUID,
        orderedGroupIds: [String]?
    ) -> Bool {
        guard pinOrderUITransitionID == transitionID else { return false }
        let presented = deferredPresentedSnapshot
        deferredPresentedSnapshot = nil
        defersPinOrderSnapshots = false
        pinOrderUITransitionID = nil

        if let presented { applyPresentedSnapshot(presented) }
        if let orderedGroupIds {
            applyPinnedOrder(orderedGroupIds)
            return true
        }
        return presented != nil
    }

    func removeChatListRow(groupIdHex: String) {
        destinationItems[groupIdHex] = nil
        pendingChatListRowsByGroupId[groupIdHex] = nil
        selectedPresentationByGroupId[groupIdHex] = nil
        preparedRowsByGroupId[groupIdHex] = nil
        avatarAssetsByGroupId[groupIdHex] = nil
        let hadPublishedRow = rowByGroupId[groupIdHex] != nil || itemByGroupId[groupIdHex] != nil
        rowByGroupId[groupIdHex] = nil
        itemByGroupId[groupIdHex] = nil
        avatarURLByGroupId[groupIdHex] = nil
        groupDescriptionByGroupId[groupIdHex] = nil
        locallyMutatedGroupDescriptionIds.insert(groupIdHex)
        directPeerAccountIdByGroupId[groupIdHex] = nil
        inviterAccountIdByGroupId[groupIdHex] = nil
        inviterLookupCompletedGroupIds.remove(groupIdHex)
        inviterLookupFailureCountByGroupId[groupIdHex] = nil
        directPeerLookupCompletedGroupIds.remove(groupIdHex)
        pendingDirectPeerRefreshGroupIds.remove(groupIdHex)
        if let currentAccount {
            draftStore.removeDraft(accountRef: currentAccount, groupIdHex: groupIdHex)
        }
        if hadPublishedRow {
            publishItems()
        }
    }

    func markGroupLeavePending(groupIdHex: String) {
        guard var row = rowByGroupId[groupIdHex], row.selfMembership == .member else { return }
        row.leaveRequestPending = true
        if storeRow(row) { publishItems() }
    }

    func markGroupLeft(groupIdHex: String) {
        guard var row = rowByGroupId[groupIdHex] else { return }
        if let currentAccount {
            draftStore.removeDraft(accountRef: currentAccount, groupIdHex: groupIdHex)
        }
        row.leaveRequestPending = true
        row.leaveRequestedAtMs = row.leaveRequestedAtMs
            ?? UInt64(Date().timeIntervalSince1970 * 1_000)
        // Marmot's own `leaveGroup` records the voluntary departure locally the
        // moment the SelfRemove publishes, so mirror it here. Recording only the
        // pending flag left the row claiming an active membership it no longer
        // has, and the pending flag alone never clears until some remaining
        // member commits the removal.
        row.selfMembership = .left
        if storeRow(row) {
            publishItems()
        }
    }

    /// Reflect a locally-produced group change (e.g. an archive toggle) right
    /// away. Some local projection writes return group records rather than
    /// chat-list rows, so fold the changed fields into the current row.
    func applyLocalGroupChange(_ record: AppGroupRecordFfi) {
        pendingChatListRowsByGroupId[record.groupIdHex] = nil
        var row = rowByGroupId[record.groupIdHex] ?? Self.row(from: record)
        row.archived = record.archived
        row.pendingConfirmation = record.pendingConfirmation
        row.selfMembership = record.selfMembership
        row.leaveRequestPending = record.leaveRequestPending
        row.leaveRequestedAtMs = record.leaveRequestedAtMs
        row.leaveBlocked = record.leaveBlocked
        row.groupName = record.name
        row.avatarUrl = record.avatarUrl
        if let name = ContentSanitizer.groupName(record.name) {
            row.title = name
        }
        avatarURLByGroupId[record.groupIdHex] = record.avatarUrl
        locallyMutatedGroupDescriptionIds.insert(record.groupIdHex)
        groupDescriptionByGroupId[record.groupIdHex] = ContentSanitizer.singleLine(
            record.description,
            maxLength: ContentSanitizer.maxGroupDescriptionLength
        )
        if storeRow(row) {
            publishItems()
        }
        // The command returns a group record, not the new prepared action hints.
        let account = currentAccount
        let generation = appState?.runtimeGeneration
        Task { [weak self] in
            guard let self, currentAccount == account, appState?.runtimeGeneration == generation else { return }
            await refreshRow(groupIdHex: record.groupIdHex, retainAsDestination: false)
        }
    }

    private func enqueueChatListRow(_ row: ChatListRowFfi) {
        pendingChatListRowsByGroupId[row.groupIdHex] = row
        guard pendingChatListUpdateTask == nil else { return }
        pendingChatListUpdateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.chatListUpdateCoalescingDelayNanoseconds)
            guard !Task.isCancelled else { return }
            self?.flushPendingChatListUpdates()
        }
    }

    private func flushPendingChatListUpdates() {
        pendingChatListUpdateTask = nil
        let pendingRows = Array(pendingChatListRowsByGroupId.values)
        pendingChatListRowsByGroupId = [:]
        guard !pendingRows.isEmpty else { return }
        let timing = appState?.productAnalytics.beginTiming()
        defer { appState?.productAnalytics.recordTiming(.inboxBatch, since: timing) }

        var changed = false
        let muteLookup = currentMuteLookup()
        for row in pendingRows {
            changed = storeRow(row, muteLookup: muteLookup) || changed
        }
        if changed {
            publishItems()
        }
        scheduleRowEnrichment(for: pendingRows)
    }

    @discardableResult
    private func storeRow(_ row: ChatListRowFfi, muteLookup: MuteLookup? = nil) -> Bool {
        if row.conversationKind == .group {
            directPeerAccountIdByGroupId[row.groupIdHex] = nil
            directPeerLookupCompletedGroupIds.insert(row.groupIdHex)
        }
        if !row.pendingConfirmation {
            inviterAccountIdByGroupId[row.groupIdHex] = nil
            inviterLookupCompletedGroupIds.remove(row.groupIdHex)
            inviterLookupFailureCountByGroupId[row.groupIdHex] = nil
        }
        let item = makeItem(for: row, muteLookup: muteLookup)
        let changed = itemByGroupId[row.groupIdHex] != item
        rowByGroupId[row.groupIdHex] = row
        itemByGroupId[row.groupIdHex] = item
        return changed
    }

    /// Direct peers this account blocks, from the live block-list
    /// subscription the inbox owns. Held only while the list is on screen.
    private(set) var blockedAccountIds: Set<String> = []
    /// The account `blockedAccountIds` was loaded for. Rows of any other
    /// account, including one just switched to, hold their avatars.
    private var blockListAccount: String?

    /// `accountIdHexes` is `account`'s loaded block list, `nil` before it loads.
    func applyBlockedAccounts(_ accountIdHexes: Set<String>?, account: String?) {
        let normalized = Set((accountIdHexes ?? []).map { $0.lowercased() })
        let loadedFor = accountIdHexes == nil ? nil : account
        guard blockedAccountIds != normalized || blockListAccount != loadedFor else { return }
        blockedAccountIds = normalized
        blockListAccount = loadedFor
        refreshDisplayProjections()
    }

    /// Merges a one-shot group-description snapshot without clobbering live
    /// local edits or resurrecting chats removed while the load was in flight.
    /// Keeps descriptions for chats outside the current inbox window so archived
    /// or paginated rows inherit them as soon as they appear.
    nonisolated static func mergeLoadedGroupDescriptions(
        existing: [String: String],
        loaded: [String: String],
        locallyMutatedIds: Set<String>
    ) -> [String: String] {
        var merged = existing
        for (groupId, description) in loaded where !locallyMutatedIds.contains(groupId) {
            merged[groupId] = description
        }
        return merged
    }

    /// Populates sanitized group descriptions off-MainActor once per account so
    /// chat-list search matches group descriptions synchronously as the user types.
    func loadGroupDescriptionsIfNeeded() {
        guard let accountRef = currentAccount,
              let appState,
              appState.canUseLiveRuntimeWork,
              groupDescriptionsLoadedForAccount != accountRef,
              groupDescriptionLoadTask == nil
        else { return }
        let generation = appState.runtimeGeneration
        let loadID = UUID()
        groupDescriptionLoadTaskID = loadID
        groupDescriptionLoadTask = Task { @MainActor [weak self, weak appState] in
            defer {
                if self?.groupDescriptionLoadTaskID == loadID {
                    self?.groupDescriptionLoadTask = nil
                    self?.groupDescriptionLoadTaskID = nil
                }
            }
            guard let appState, appState.canUseLiveRuntimeWork,
                  let client = try? appState.currentMarmotClient(),
                  let subscription = try? await client.subscribeChats(
                      accountRef: accountRef,
                      includeArchived: true
                  )
            else { return }
            let groups = await client.chatsSubscriptionSnapshot(subscription)
            guard let self, !Task.isCancelled,
                  self.groupDescriptionLoadTaskID == loadID,
                  self.currentAccount == accountRef,
                  appState.runtimeGeneration == generation
            else { return }
            var loaded: [String: String] = [:]
            for group in groups {
                if let sanitized = ContentSanitizer.singleLine(
                    group.description,
                    maxLength: ContentSanitizer.maxGroupDescriptionLength
                ) {
                    loaded[group.groupIdHex] = sanitized
                }
            }
            let merged = Self.mergeLoadedGroupDescriptions(
                existing: self.groupDescriptionByGroupId,
                loaded: loaded,
                locallyMutatedIds: self.locallyMutatedGroupDescriptionIds
            )
            self.groupDescriptionsLoadedForAccount = accountRef
            guard merged != self.groupDescriptionByGroupId else { return }
            self.groupDescriptionByGroupId = merged
            self.refreshDisplayProjections()
        }
    }

    func refreshDisplayProjections() {
        guard !rowByGroupId.isEmpty else {
            scheduleMuteExpiry()
            return
        }
        let timing = appState?.productAnalytics.beginTiming()
        defer { appState?.productAnalytics.recordTiming(.inboxRefresh, since: timing) }

        var changed = false
        let muteLookup = currentMuteLookup()
        for (groupId, row) in rowByGroupId {
            let item = makeItem(for: row, muteLookup: muteLookup)
            if itemByGroupId[groupId] != item {
                itemByGroupId[groupId] = item
                changed = true
            }
        }
        if changed {
            publishItems()
        } else {
            scheduleMuteExpiry()
        }
    }

    /// Batch loops hoist one `MuteLookup` so the mute-store defaults read and
    /// the account scan run once per pass, not once per row.
    private struct MuteLookup {
        let accountIdHex: String?
        let mutedChatKeys: Set<String>
    }

    private func currentMuteLookup() -> MuteLookup {
        MuteLookup(accountIdHex: currentAccountIdHex, mutedChatKeys: ChatMuteStore.mutedChatKeys())
    }

    private func makeItem(
        for row: ChatListRowFfi, muteLookup: MuteLookup? = nil, selected: ConversationPresentationFfi? = nil,
        prepared: PresentedChatRowFfi? = nil
    ) -> Item {
        let selected = selected ?? selectedPresentationByGroupId[row.groupIdHex]
        let display = display(for: row, selected: selected)
        let muteLookup = muteLookup ?? currentMuteLookup()
        return Item(
            row: row,
            avatarURL: display.avatarURL,
            selectedAvatar: selected?.avatar,
            avatarAsset: avatarAssetsByGroupId[row.groupIdHex],
            avatarSeed: display.avatarSeed,
            title: display.title,
            isTitlePending: titleFallbackGrace.isPending(
                groupIdHex: row.groupIdHex, isFallback: display.isTitleFallback
            ),
            isDirectMessage: display.isDirectMessage,
            directPeerAccountIdHex: display.directPeerAccountIdHex,
            inviterAccountIdHex: Self.inviterAccountIdHex(
                pendingConfirmation: row.pendingConfirmation,
                welcomerAccountIdHex: inviterAccountIdByGroupId[row.groupIdHex],
                directPeerAccountIdHex: display.directPeerAccountIdHex
                    ?? directPeerAccountIdByGroupId[row.groupIdHex]
            ),
            isMuted: muteLookup.accountIdHex.map {
                ChatMuteStore.isMuted(accountIdHex: $0, groupIdHex: row.groupIdHex, in: muteLookup.mutedChatKeys)
            } ?? false,
            leaveRequestPending: row.leaveRequestPending,
            avatarsHeld: blockListAccount == nil || blockListAccount != currentAccount
                || selected.flatMap(SelectedChatPresentation.avatarPeer).map {
                    blockedAccountIds.contains($0.lowercased())
                } == true,
            isBlockedDirectPeer: BlockedUsersPresentation.showsBlockedPeerPreview(
                isDirectMessage: display.isDirectMessage,
                directPeerAccountIdHex: display.directPeerAccountIdHex
                    ?? directPeerAccountIdByGroupId[row.groupIdHex],
                blockedAccountIds: blockedAccountIds
            ),
            groupDescription: groupDescriptionByGroupId[row.groupIdHex],
            prepared: prepared ?? preparedRowsByGroupId[row.groupIdHex],
            pendingSend: currentAccount.flatMap {
                draftStore.pendingSendHandoff(accountRef: $0, groupIdHex: row.groupIdHex)
            },
            mentionDisplayName: { [weak appState] entity in
                appState?.mentionDisplayName(for: entity)
            },
            systemEventNaming: GroupSystemEventNaming(
                currentAccountIdHex: muteLookup.accountIdHex,
                displayName: { [weak appState] accountIdHex in
                    IdentityPresentation.text(
                        accountIdHex: accountIdHex,
                        knownName: appState?.knownDisplayName(forAccountIdHex: accountIdHex)
                    )
                }
            )
        )
    }

    /// The mute store keys by account id, while this model binds to the
    /// account label; resolve through the account summaries.
    private var currentAccountIdHex: String? {
        guard let appState,
              let accountRef = currentAccount ?? appState.activeAccountRef
        else { return nil }
        return appState.accounts.first { $0.label == accountRef }?.accountIdHex
    }

    private func display(for row: ChatListRowFfi, selected: ConversationPresentationFfi? = nil) -> Display {
        if let selected = selected ?? selectedPresentationByGroupId[row.groupIdHex] {
            // Nicknames are local-only; keep the rest of MDK's selection intact.
            let nickname = row.conversationKind == .direct
                && (currentAccount == nil || currentAccount == appState?.activeAccountRef)
                ? selected.peerId.flatMap { appState?.contactNickname(forAccountIdHex: $0) }
                : nil
            return SelectedChatPresentation.display(selected, row: row, nickname: nickname)
        }
        let fallbackAvatarURL = ContentSanitizer.imageURL(row.avatarUrl ?? avatarURLByGroupId[row.groupIdHex])
        return Self.display(
            for: row,
            details: nil,
            appState: appState,
            fallbackAvatarURL: fallbackAvatarURL,
            cachedDirectPeerAccountId: directPeerAccountIdByGroupId[row.groupIdHex]
                ?? appState.flatMap { appState in
                    guard let accountRef = appState.activeAccountRef else { return nil }
                    return appState.directChatPeerAccountId(
                        accountRef: accountRef,
                        groupIdHex: row.groupIdHex
                    )
                }
        )
    }

    struct Display {
        let title: String
        var isTitleFallback = false
        let avatarURL: URL?
        let avatarSeed: String
        let isDirectMessage: Bool?
        let directPeerAccountIdHex: String?
    }

    static func display(
        for row: ChatListRowFfi,
        details: GroupDetailsFfi?,
        appState: AppState?,
        fallbackAvatarURL: URL? = nil,
        cachedDirectPeerAccountId: String? = nil
    ) -> Display {
        if details == nil,
           let appState,
           row.conversationKind != .group,
           ContentSanitizer.groupName(row.groupName) == nil {
            if let cachedDirectPeerAccountId {
                return Display(
                    title: IdentityPresentation.text(
                        accountIdHex: cachedDirectPeerAccountId,
                        knownName: appState.knownDisplayName(forAccountIdHex: cachedDirectPeerAccountId)
                    ),
                    avatarURL: appState.avatarURL(forAccountIdHex: cachedDirectPeerAccountId)
                        ?? fallbackAvatarURL,
                    avatarSeed: cachedDirectPeerAccountId,
                    isDirectMessage: true,
                    directPeerAccountIdHex: cachedDirectPeerAccountId
                )
            }
            // An unnamed MDK row's title is its MLS group id, not a user id.
            // Keep that internal hex out of the UI while roster enrichment is
            // still resolving the peer account.
            return Display(
                title: L10n.string("Direct message"),
                avatarURL: fallbackAvatarURL,
                avatarSeed: row.groupIdHex,
                isDirectMessage: true,
                directPeerAccountIdHex: nil
            )
        }
        guard let details, let appState else {
            return Display(
                title: Item.sanitizedTitle(for: row),
                avatarURL: fallbackAvatarURL,
                avatarSeed: row.groupIdHex,
                isDirectMessage: ContentSanitizer.groupName(row.groupName) == nil
                    ? nil
                    : false,
                directPeerAccountIdHex: nil
            )
        }

        let groupDisplay = Self.groupDisplay(for: details, appState: appState)
        let directPeerAccountIdHex = groupDisplay.isDirectMessage ? groupDisplay.otherMember : nil
        return Display(
            title: GroupDisplay.title(for: groupDisplay, appState: appState),
            avatarURL: GroupDisplay.avatarURL(for: groupDisplay, appState: appState) ?? fallbackAvatarURL,
            avatarSeed: GroupDisplay.avatarSeed(for: groupDisplay),
            isDirectMessage: groupDisplay.isDirectMessage,
            directPeerAccountIdHex: directPeerAccountIdHex
        )
    }

    static func nextLiveSubscriptionRetryDelay(after delay: UInt64) -> UInt64 {
        guard delay < liveSubscriptionMaximumRetryDelayNanoseconds else {
            return liveSubscriptionMaximumRetryDelayNanoseconds
        }
        let doubled = delay.multipliedReportingOverflow(by: 2)
        guard !doubled.overflow else { return liveSubscriptionMaximumRetryDelayNanoseconds }
        return min(doubled.partialValue, liveSubscriptionMaximumRetryDelayNanoseconds)
    }

    static func displayTitle(
        for row: ChatListRowFfi,
        details: GroupDetailsFfi?,
        appState: AppState?
    ) -> String {
        display(for: row, details: details, appState: appState).title
    }

    private static func groupDisplay(
        for details: GroupDetailsFfi,
        appState: AppState
    ) -> GroupDisplay.Resolved {
        let members = memberRecords(from: details)
        let otherMember = GroupDisplay.otherMemberAccount(
            in: members,
            myAccountId: appState.activeAccount?.accountIdHex
        )
        return GroupDisplay.resolve(
            group: details.group,
            otherMember: otherMember,
            memberCount: members.count
        )
    }

    static func memberRecords(from details: GroupDetailsFfi) -> [AppGroupMemberRecordFfi] {
        details.members.map {
            AppGroupMemberRecordFfi(
                memberIdHex: $0.memberIdHex,
                account: $0.account,
                local: $0.local
            )
        }
    }

    private static func rowNeedsDisplayEnrichment(_ row: ChatListRowFfi) -> Bool {
        ContentSanitizer.groupName(row.groupName) == nil
    }

    private func rowNeedsDirectPeerEnrichment(_ row: ChatListRowFfi) -> Bool {
        selectedPresentationByGroupId[row.groupIdHex] == nil
            && row.conversationKind != .group
            && Self.rowNeedsDisplayEnrichment(row)
            && directPeerAccountIdByGroupId[row.groupIdHex] == nil
            && !directPeerLookupCompletedGroupIds.contains(row.groupIdHex)
    }

    /// A known direct peer already names a two-member invite's inviter, so
    /// only invites without one need the welcomer read.
    private func rowNeedsInviterEnrichment(_ row: ChatListRowFfi) -> Bool {
        row.pendingConfirmation
            && inviterAccountIdByGroupId[row.groupIdHex] == nil
            && directPeerAccountIdByGroupId[row.groupIdHex] == nil
            && !inviterLookupCompletedGroupIds.contains(row.groupIdHex)
    }

    nonisolated static func inviterReadPlan(
        groupIds: [String],
        pendingInviteGroupIds: Set<String>,
        resolvedInviterGroupIds: Set<String>,
        completedLookupGroupIds: Set<String>,
        knownPeerGroupIds: Set<String>,
        limit: Int
    ) -> (read: [String], deferred: Set<String>) {
        let needsRead = groupIds.filter {
            pendingInviteGroupIds.contains($0)
                && !resolvedInviterGroupIds.contains($0)
                && !completedLookupGroupIds.contains($0)
                && !knownPeerGroupIds.contains($0)
        }
        let read = Array(needsRead.prefix(max(0, limit)))
        return (read: read, deferred: Set(needsRead.dropFirst(read.count)))
    }

    nonisolated static func shouldRetryInviterLookup(failureCount: Int) -> Bool {
        failureCount < inviterLookupFailureLimit
    }

    /// A pending invite's inviter: Marmot's welcomer once the group read has
    /// resolved it, else the direct peer, who is the only other member a DM
    /// invite can have come from. Nil once the invite has been answered.
    nonisolated static func inviterAccountIdHex(
        pendingConfirmation: Bool,
        welcomerAccountIdHex: String?,
        directPeerAccountIdHex: String?
    ) -> String? {
        guard pendingConfirmation else { return nil }
        return normalizedInviterAccountId(welcomerAccountIdHex)
            ?? normalizedInviterAccountId(directPeerAccountIdHex)
    }

    private nonisolated static func normalizedInviterAccountId(_ value: String?) -> String? {
        ConversationInvitePresentation.normalizedInviterAccountId(value)
    }

    nonisolated static func directPeerAccountId(
        memberIdsHex: [String],
        myAccountIdHex: String
    ) -> String? {
        let myAccountIdHex = myAccountIdHex.lowercased()
        let memberIds = Set(memberIdsHex.map { $0.lowercased() })
        guard memberIds.count == 2, memberIds.contains(myAccountIdHex) else { return nil }
        return memberIds.first { $0 != myAccountIdHex }
    }

    @discardableResult
    private func publishItems() -> Bool {
        defer {
            schedulePreviewExpiry()
            scheduleMuteExpiry()
            scheduleTitleFallbackGrace()
        }
        let timing = appState?.productAnalytics.beginTiming()
        defer { appState?.productAnalytics.recordTiming(.inboxPublish, since: timing) }

        let signpost = Self.performanceSignposter.beginInterval("ChatsListViewModel.publishItems")
        defer { Self.performanceSignposter.endInterval("ChatsListViewModel.publishItems", signpost) }

        let all = Array(itemByGroupId.values)
        let nextItems = all.filter { !$0.row.archived }.sorted(by: Self.sortRule)
        let nextArchivedItems = all.filter { $0.row.archived }.sorted(by: Self.sortRule)
        guard items != nextItems || archivedItems != nextArchivedItems else { return false }
        items = nextItems
        archivedItems = nextArchivedItems
        visibleRowsRevision &+= 1
        return true
    }

    func refreshExpiredPreviews() {
        let now = Date()
        for (id, item) in itemByGroupId where !item.previewExpired
            && ChatPreviewRetention.isExpired(item.row.lastMessage, at: now) {
            itemByGroupId[id] = makeItem(for: item.row)
        }
        for (id, item) in destinationItems where !item.previewExpired
            && ChatPreviewRetention.isExpired(item.row.lastMessage, at: now) {
            destinationItems[id] = makeItem(for: item.row)
        }
        publishItems()
    }

    private func scheduleMuteExpiry() {
        muteExpiryTask?.cancel()
        guard let accountIdHex = currentAccountIdHex,
              let snapshot = ChatMuteStore.notifyModeSnapshot(),
              let next = ChatMuteStore.nextMuteExpiry(accountIdHex: accountIdHex, in: snapshot)
        else { muteExpiryTask = nil; return }
        let delay = max(0.01, min(next.timeIntervalSinceNow, 86_400))
        muteExpiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            self?.refreshDisplayProjections()
        }
    }

    private func scheduleTitleFallbackGrace() {
        titleFallbackGraceTask?.cancel()
        guard let deadline = titleFallbackGrace.nextDeadline() else {
            titleFallbackGraceTask = nil
            return
        }
        titleFallbackGraceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            self?.refreshDisplayProjections()
        }
    }

    private func schedulePreviewExpiry() {
        previewExpiryTask?.cancel()
        let pending = itemByGroupId.values.filter { !$0.previewExpired }
        guard let next = pending.compactMap({ ChatPreviewRetention.expiry($0.row.lastMessage) }).min()
        else { previewExpiryTask = nil; return }
        let delay = max(0.01, min(next.timeIntervalSinceNow, 86_400))
        previewExpiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            self?.refreshExpiredPreviews()
        }
    }

    private func scheduleRowEnrichment(for rows: [ChatListRowFfi]) {
        guard let accountRef = currentAccount,
              let appState,
              let myAccountIdHex = appState.activeAccount?.accountIdHex
        else { return }
        let groupIds = rows.compactMap { row -> String? in
            guard rowNeedsDirectPeerEnrichment(row) || rowNeedsInviterEnrichment(row) else {
                return nil
            }
            return row.groupIdHex
        }
        guard !groupIds.isEmpty else { return }

        pendingDirectPeerRefreshGroupIds.formUnion(groupIds)
        guard !avatarEnrichmentTask.isActive else { return }
        let taskID = UUID()
        avatarEnrichmentTask.install(taskID, Task { @MainActor [weak self, weak appState] in
            defer { self?.finishAvatarEnrichmentTask(taskID: taskID) }
            guard let self, let appState else { return }
            while !Task.isCancelled,
                  appState.canUseLiveRuntimeWork,
                  self.currentAccount == accountRef {
                let pendingGroupIds = self.pendingDirectPeerRefreshGroupIds
                self.pendingDirectPeerRefreshGroupIds = []
                let groupIds = Self.prioritizedEnrichmentGroupIds(
                    pendingGroupIds,
                    rowsByGroupId: self.rowByGroupId
                )
                guard !groupIds.isEmpty else { break }

                var changed = false
                var unresolvedGroupIds: Set<String> = []
                let muteLookup = self.currentMuteLookup()
                let membership: GroupMembershipPageLoadResult
                do {
                    let client = try appState.currentMarmotClient()
                    membership = try await GroupMembershipPageLoader.load(
                        groupIdsHex: groupIds,
                        pageRead: { groupIdsHex in
                            try await client.groupMemberIdsPage(
                                accountRef: accountRef,
                                groupIdsHex: groupIdsHex
                            )
                        },
                        fallbackRead: { groupIdHex in
                            try await client.groupMembers(
                                accountRef: accountRef,
                                groupIdHex: groupIdHex
                            ).map(\.memberIdHex)
                        }
                    )
                } catch is CancellationError {
                    return
                } catch {
                    unresolvedGroupIds.formUnion(groupIds)
                    membership = GroupMembershipPageLoadResult(
                        memberIdsByGroupId: [:],
                        adminIdsByGroupId: [:],
                        firstUnresolvedError: error,
                        pageReadCount: 0,
                        fallbackReadCount: 0
                    )
                }
                guard appState.canUseLiveRuntimeWork,
                      self.ownsAvatarEnrichmentTask(taskID: taskID, accountRef: accountRef)
                else { return }

                var peersByGroupId: [String: String] = [:]
                for groupId in groupIds {
                    guard let memberIds = membership.memberIdsByGroupId[groupId] else { continue }
                    if let other = Self.directPeerAccountId(
                        memberIdsHex: memberIds,
                        myAccountIdHex: myAccountIdHex
                    ) {
                        peersByGroupId[groupId] = other
                    }
                }

                // A two-member invite's peer is already its inviter.
                let invitePlan = Self.inviterReadPlan(
                    groupIds: groupIds,
                    pendingInviteGroupIds: Set(
                        groupIds.filter { self.rowByGroupId[$0]?.pendingConfirmation == true }
                    ),
                    resolvedInviterGroupIds: Set(self.inviterAccountIdByGroupId.keys),
                    completedLookupGroupIds: self.inviterLookupCompletedGroupIds,
                    knownPeerGroupIds: Set(peersByGroupId.keys),
                    limit: Self.inviterEnrichmentBatchLimit
                )
                var welcomersByGroupId: [String: String] = [:]
                var inviteGroupIdsToRetry = invitePlan.deferred
                unresolvedGroupIds.formUnion(invitePlan.deferred)
                for groupId in invitePlan.read {
                    do {
                        let client = try appState.currentMarmotClient()
                        let details = try await client.groupDetails(
                            accountRef: accountRef,
                            groupIdHex: groupId
                        )
                        if let welcomer = Self.normalizedInviterAccountId(
                            details.group.welcomerAccountIdHex
                        ) {
                            welcomersByGroupId[groupId] = welcomer
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        let failureCount =
                            (self.inviterLookupFailureCountByGroupId[groupId] ?? 0) + 1
                        self.inviterLookupFailureCountByGroupId[groupId] = failureCount
                        if Self.shouldRetryInviterLookup(failureCount: failureCount) {
                            inviteGroupIdsToRetry.insert(groupId)
                            unresolvedGroupIds.insert(groupId)
                        }
                    }
                }
                guard appState.canUseLiveRuntimeWork,
                      self.ownsAvatarEnrichmentTask(taskID: taskID, accountRef: accountRef)
                else { return }

                for groupId in groupIds {
                    guard let row = self.rowByGroupId[groupId] else { continue }
                    if membership.memberIdsByGroupId[groupId] != nil {
                        self.directPeerLookupCompletedGroupIds.insert(groupId)
                        if let other = peersByGroupId[groupId],
                           row.conversationKind != .group {
                            self.directPeerAccountIdByGroupId[groupId] = other
                            appState.warmProfileProjection(
                                forAccountIdHex: other,
                                refreshAfterLoad: true
                            )
                        }
                    } else if self.rowNeedsDirectPeerEnrichment(row) {
                        unresolvedGroupIds.insert(groupId)
                    }
                    if row.pendingConfirmation, !inviteGroupIdsToRetry.contains(groupId) {
                        self.inviterLookupCompletedGroupIds.insert(groupId)
                        // `storeRow` clears the peer cache for group rows, so the
                        // resolved inviter has to live in this store to survive.
                        if let inviter = Self.inviterAccountIdHex(
                            pendingConfirmation: true,
                            welcomerAccountIdHex: welcomersByGroupId[groupId],
                            directPeerAccountIdHex: peersByGroupId[groupId]
                        ) {
                            self.inviterAccountIdByGroupId[groupId] = inviter
                            appState.warmProfileProjection(
                                forAccountIdHex: inviter,
                                refreshAfterLoad: true
                            )
                        }
                    }
                    let item = self.makeItem(for: row, muteLookup: muteLookup)
                    if self.itemByGroupId[groupId] != item {
                        self.itemByGroupId[groupId] = item
                        changed = true
                    }
                }
                guard !Task.isCancelled,
                      appState.canUseLiveRuntimeWork,
                      self.ownsAvatarEnrichmentTask(taskID: taskID, accountRef: accountRef)
                else { break }
                self.pendingDirectPeerRefreshGroupIds.formUnion(
                    unresolvedGroupIds.filter { self.rowByGroupId[$0] != nil }
                )
                if changed {
                    self.publishItems()
                }
                if !unresolvedGroupIds.isEmpty {
                    do {
                        try await Task.sleep(nanoseconds: Self.rowEnrichmentRetryDelayNanoseconds)
                    } catch {
                        return
                    }
                }
            }
        })
    }

    private func ownsChatListTask(taskID: UUID, accountRef: String) -> Bool {
        currentAccount == accountRef && chatListTaskID == taskID
    }

    private func finishChatListTask(taskID: UUID) {
        guard chatListTaskID == taskID else { return }
        chatListTask = nil
        chatListTaskID = nil
    }

    private func ownsAvatarEnrichmentTask(taskID: UUID, accountRef: String) -> Bool {
        currentAccount == accountRef && avatarEnrichmentTask.owns(taskID)
    }

    private func finishAvatarEnrichmentTask(taskID: UUID) {
        avatarEnrichmentTask.finish(taskID)
    }

    /// Resolve the rows a user is most likely to see first. The previous set
    /// conversion made enrichment order arbitrary, so an off-screen old chat
    /// could delay a visible DM even though every read was local.
    static func prioritizedEnrichmentGroupIds(
        _ groupIds: Set<String>,
        rowsByGroupId: [String: ChatListRowFfi]
    ) -> [String] {
        groupIds.sorted { lhs, rhs in
            guard let lhsRow = rowsByGroupId[lhs] else { return false }
            guard let rhsRow = rowsByGroupId[rhs] else { return true }
            if lhsRow.pinned != rhsRow.pinned {
                return lhsRow.pinned
            }
            if lhsRow.pinned {
                let lhsPosition = lhsRow.pinnedPosition ?? UInt32.max
                let rhsPosition = rhsRow.pinnedPosition ?? UInt32.max
                if lhsPosition != rhsPosition {
                    return lhsPosition < rhsPosition
                }
            }
            if lhsRow.activitySortAt != rhsRow.activitySortAt {
                return lhsRow.activitySortAt > rhsRow.activitySortAt
            }
            return lhs < rhs
        }
    }

    /// Match Marmot's durable chat-list ordering: manually ordered pinned rows
    /// first, then activity order. `activitySortAt` survives secure pruning
    /// even when a row no longer has a last-message preview.
    private static let sortRule: (Item, Item) -> Bool = { a, b in
        if a.row.pinned != b.row.pinned {
            return a.row.pinned
        }
        if a.row.pinned {
            let aPosition = a.row.pinnedPosition ?? UInt32.max
            let bPosition = b.row.pinnedPosition ?? UInt32.max
            if aPosition != bPosition {
                return aPosition < bPosition
            }
        }
        if a.row.activitySortAt != b.row.activitySortAt {
            return a.row.activitySortAt > b.row.activitySortAt
        }
        return a.id < b.id
    }

    private static func row(from group: AppGroupRecordFfi) -> ChatListRowFfi {
        let title = ContentSanitizer.groupName(group.name) ?? IdentityFormatter.short(group.groupIdHex)
        let now = UInt64(Date().timeIntervalSince1970)
        return ChatListRowFfi(
            groupIdHex: group.groupIdHex,
            pinned: false,
            pinnedPosition: nil,
            archived: group.archived,
            pendingConfirmation: group.pendingConfirmation,
            lifecycleState: group.disbanded ? .disbanded : .stable,
            disbanding: group.disbanding,
            disbandRequest: group.disbandRequest,
            title: title,
            groupName: group.name,
            avatarUrl: group.avatarUrl,
            avatar: nil,
            lastMessage: nil,
            unreadCount: 0,
            hasUnread: false,
            manuallyMarkedUnread: false,
            unreadMentionCount: 0,
            unreadMention: false,
            firstUnreadMessageIdHex: nil,
            lastReadMessageIdHex: nil,
            lastReadTimelineAt: nil,
            conversationCreatedAt: now,
            activitySortAt: now,
            updatedAt: now,
            selfMembership: group.selfMembership,
            conversationKind: .group,
            muted: false,
            mutedUntilMs: nil,
            leaveRequestPending: group.leaveRequestPending,
            leaveRequestedAtMs: group.leaveRequestedAtMs,
            leaveBlocked: group.leaveBlocked
        )
    }
}

extension PresentedChatRowFfi {
    /// `draftVersion` is an opaque, device-local correlation token (MDK 0.13
    /// object, not `Equatable`); it is never rendered, so rows that differ only
    /// there keep the same window layout. Items are still rebuilt from every
    /// accepted snapshot, which re-checks any pending-send draft handoff.
    nonisolated func hasSameContent(as other: PresentedChatRowFfi) -> Bool {
        preview == other.preview && actions == other.actions && row == other.row
            && presentation == other.presentation && avatarAsset == other.avatarAsset
    }

    nonisolated static func sameContent(_ lhs: [PresentedChatRowFfi]?, _ rhs: [PresentedChatRowFfi]?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.hasSameContent(as: $1) }
    }
}
