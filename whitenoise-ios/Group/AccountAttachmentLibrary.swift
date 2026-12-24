import Foundation
import MarmotKit

nonisolated enum AccountAttachmentCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case media
    case files
    case audio

    var id: String { rawValue }
}

/// One attachment row in the account-wide media & files library. Keeps its
/// owning conversation ID alongside the attachment so reads, handoffs, and
/// jump-to-message always stay scoped to the source chat.
nonisolated struct AccountAttachmentItem: Identifiable, Equatable, Sendable {
    let id: String
    let groupIdHex: String
    let messageIdHex: String
    let sourceMessageIdHex: String
    let senderPubkeyHex: String
    let timestamp: UInt64
    let metadataLimited: Bool
    let attachment: MessageMediaAttachment

    var isVisual: Bool {
        attachment.isImage || attachment.isVideo
    }

    var isAudio: Bool {
        attachment.kind == .audio
    }

    var isFile: Bool {
        !isVisual && !isAudio
    }

    var category: AccountAttachmentCategory {
        if isVisual { return .media }
        if isAudio { return .audio }
        return .files
    }

    var groupSharedMediaItem: GroupSharedMediaItem {
        GroupSharedMediaItem(
            id: id,
            attachment: attachment,
            timestamp: timestamp,
            messageIdHex: messageIdHex,
            senderAccountIdHex: senderPubkeyHex
        )
    }
}

nonisolated enum AccountAttachmentLibraryPresentation {
    /// Bounded page hops when a client-side category or search filter matches
    /// nothing on the current page. Avoids draining unbounded history in one go.
    static let maxFilteredPageHops = 10
    static let defaultPageLimit: UInt32 = 100

    static func items(from entries: [AccountAttachmentEntryFfi]) -> [AccountAttachmentItem] {
        entries.filter { $0.entry.role == .shared }.flatMap { entry in
            let ownerID = "account-media:\(entry.groupIdHex):\(entry.entry.messageIdHex)"
            return MessageMediaAttachment.displayItems(
                fromOutcomes: [entry.entry.attachment],
                ownerId: ownerID,
                messageId: entry.entry.messageIdHex,
                sourceMessageId: entry.entry.sourceMessageIdHex
            ).map { attachment in
                let slotIndex: UInt32
                switch entry.entry.attachment {
                case .accepted(let slot, _), .rejected(let slot, _):
                    slotIndex = slot
                }
                return AccountAttachmentItem(
                    id: "\(entry.groupIdHex):\(entry.entry.messageIdHex):\(slotIndex)",
                    groupIdHex: entry.groupIdHex,
                    messageIdHex: entry.entry.messageIdHex,
                    sourceMessageIdHex: entry.entry.sourceMessageIdHex,
                    senderPubkeyHex: entry.entry.sender,
                    timestamp: entry.entry.timelineAt,
                    metadataLimited: entry.metadataLimited,
                    attachment: attachment
                )
            }
        }
    }

    static func matches(
        _ item: AccountAttachmentItem,
        category: AccountAttachmentCategory,
        searchText: String,
        allowedGroupIds: Set<String>? = nil
    ) -> Bool {
        if let allowedGroupIds, !allowedGroupIds.contains(item.groupIdHex) {
            return false
        }
        switch category {
        case .all:
            break
        case .media:
            guard item.isVisual else { return false }
        case .files:
            guard item.isFile else { return false }
        case .audio:
            guard item.isAudio else { return false }
        }
        return AttachmentSearchMetadata.matches(query: searchText, attachment: item.attachment)
    }

    static func filteredItems(
        _ items: [AccountAttachmentItem],
        category: AccountAttachmentCategory,
        searchText: String,
        allowedGroupIds: Set<String>? = nil
    ) -> [AccountAttachmentItem] {
        items.filter {
            matches($0, category: category, searchText: searchText, allowedGroupIds: allowedGroupIds)
        }
    }

    static func monthSections(
        _ items: [AccountAttachmentItem],
        calendar: Calendar = .current,
        locale: Locale = AppLanguage.currentLocale
    ) -> [SharedMediaLibraryPresentation.MonthSection] {
        SharedMediaLibraryPresentation.monthSections(
            items.map(\.groupSharedMediaItem),
            calendar: calendar,
            locale: locale
        )
    }

    static func shouldReadPastFilteredPage(
        matchedCount: Int,
        hasMore: Bool
    ) -> Bool {
        matchedCount == 0 && hasMore
    }

    @MainActor
    static func rowTitle(for item: AccountAttachmentItem) -> String {
        if item.isAudio {
            let trimmed = item.attachment.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == L10n.string("Attachment") {
                return L10n.string("Voice message")
            }
            return ContentSanitizer.compactSingleLine(trimmed, maxLength: 120) ?? L10n.string("Voice message")
        }
        return ContentSanitizer.compactSingleLine(item.attachment.fileName, maxLength: 120)
            ?? L10n.string("Attachment")
    }

    @MainActor
    static func subtitle(
        for item: AccountAttachmentItem,
        chatTitle: String?
    ) -> String {
        var parts: [String] = []
        if let sanitizedChat = chatTitle.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 60) }) {
            parts.append(sanitizedChat)
        }
        let mediaType = ContentSanitizer.compactSingleLine(item.attachment.mediaType, maxLength: 60)
            ?? L10n.string("Attachment")
        parts.append(mediaType)
        if item.timestamp > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(item.timestamp))
            parts.append(RelativeTime.short(date))
        }
        return parts.joined(separator: " · ")
    }

    /// Filters cross-chat fullscreen gallery swipes so passive swipes across
    /// accepted chats never reach `metadataLimited` items from unaccepted
    /// pending invites, while an explicit tap on a pending-invite item still
    /// opens that single item.
    static func galleryItems(
        from visualItems: [AccountAttachmentItem],
        openingAttachmentID: String
    ) -> [AccountAttachmentItem] {
        visualItems.filter { !$0.metadataLimited || $0.attachment.id == openingAttachmentID }
    }

    /// Authorizes non-user-initiated reads (automatic grid thumbnails, passive
    /// preload, video admission) only when automatic loads are permitted,
    /// the unified attachment auto-load scope permits the sender, and the item
    /// does not belong to a metadata-limited pending invite.
    static func allowsAutomaticRead(
        for item: AccountAttachmentItem,
        allowsAutomaticMediaLoads: Bool,
        allowsAttachmentScope: Bool
    ) -> Bool {
        allowsAutomaticMediaLoads && allowsAttachmentScope && !item.metadataLimited
    }

    /// Bounds automatic image reads to `MediaDraftProcessor.maxImageSourceBytes`
    /// so scrolling the media grid never pulls an unbounded 512 MiB image into RAM.
    static func boundedRequest(for media: MessageMediaAttachment) -> MessageMediaAttachment {
        var request = media
        if request.demand == .automatic, request.isImage, request.previewByteLimit == nil {
            request.previewByteLimit = MediaDraftProcessor.maxImageSourceBytes
        }
        return request
    }
}

/// Type-erased MDK account attachment history interface so the production
/// screen store can be tested deterministically without constructing UniFFI handles.
nonisolated struct AccountAttachmentHistoryClient: Sendable {
    struct CursorBox: Sendable {
        let raw: any Sendable
    }

    struct VersionBox: Sendable {
        let raw: any Sendable
    }

    enum PageRead: Sendable {
        case page(
            entries: [AccountAttachmentEntryFfi],
            version: VersionBox,
            nextCursor: CursorBox?,
            nextExpiry: UInt64?
        )
        case restartRequired
        case cursorMismatch
        case invalidQuery
        case invalidLimit
    }

    let readPage: @Sendable (
        _ accountRef: String,
        _ query: AccountAttachmentQueryFfi,
        _ limit: UInt32,
        _ cursor: CursorBox?
    ) async throws -> PageRead
    let readVersion: @Sendable (_ accountRef: String) async throws -> VersionBox
    let compareVersion: @Sendable (
        _ current: VersionBox,
        _ previous: VersionBox
    ) -> AttachmentHistoryChangeFfi

    static func live(_ marmot: Marmot) -> Self {
        Self(
            readPage: { accountRef, query, limit, cursorBox in
                let cursor = cursorBox?.raw as? AccountAttachmentCursor
                let result = try await marmot.accountAttachmentHistoryPage(
                    accountRef: accountRef,
                    query: query,
                    limit: limit,
                    cursor: cursor
                )
                switch result {
                case .page(let page):
                    return .page(
                        entries: page.entries,
                        version: VersionBox(raw: page.version),
                        nextCursor: page.nextCursor.map { CursorBox(raw: $0) },
                        nextExpiry: page.nextExpiry
                    )
                case .restartRequired:
                    return .restartRequired
                case .cursorMismatch:
                    return .cursorMismatch
                case .invalidQuery:
                    return .invalidQuery
                case .invalidLimit:
                    return .invalidLimit
                }
            },
            readVersion: { accountRef in
                let version = try await marmot.accountAttachmentHistoryVersion(accountRef: accountRef)
                return VersionBox(raw: version)
            },
            compareVersion: { current, previous in
                guard let currentVersion = current.raw as? AccountAttachmentVersion,
                      let previousVersion = previous.raw as? AccountAttachmentVersion else {
                    return .restartRequired
                }
                return currentVersion.changeSince(previous: previousVersion)
            }
        )
    }
}

/// Account- and runtime-generation fence for the account-wide attachment library.
@MainActor
struct AccountAttachmentScope: Equatable {
    struct Availability: Equatable {
        let owner: AccountAttachmentScope?
        let readable: AccountAttachmentScope?

        init(_ appState: AppState) {
            owner = AccountAttachmentScope(ownerOf: appState)
            readable = appState.runtimeEventsGeneration == nil ? nil : owner
        }
    }

    let account: String
    let accountID: String
    let runtimeGeneration: Int
    private let clientID: ObjectIdentifier?

    init(account: String, accountID: String, runtimeGeneration: Int, clientID: ObjectIdentifier? = nil) {
        self.account = account
        self.accountID = accountID
        self.runtimeGeneration = runtimeGeneration
        self.clientID = clientID
    }

    init?(appState: AppState) {
        guard appState.runtimeEventsGeneration != nil else { return nil }
        self.init(ownerOf: appState)
    }

    init?(ownerOf appState: AppState) {
        guard appState.phaseOwnsLiveRuntime,
              !appState.runtimeSuspendedForBackground,
              let account = appState.activeAccountRef,
              let accountID = appState.activeAccount?.accountIdHex,
              let client = appState.client else { return nil }
        self.account = account
        self.accountID = accountID
        self.runtimeGeneration = appState.runtimeGeneration
        self.clientID = ObjectIdentifier(client)
    }
}

/// Screen store for the account-wide Media & Files browser. Owns serialized
/// cursor pagination, bounded filtered-page hops, version/expiry invalidation,
/// and strict account/runtime isolation.
@MainActor
@Observable
final class AccountAttachmentLibraryModel {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var items: [AccountAttachmentItem] = []
    private(set) var filteredItems: [AccountAttachmentItem] = []
    private(set) var visualItems: [AccountAttachmentItem] = []
    private(set) var visualMonthSections: [SharedMediaLibraryPresentation.MonthSection] = []
    private(set) var itemByID: [String: AccountAttachmentItem] = [:]
    private(set) var itemByAttachmentID: [String: AccountAttachmentItem] = [:]

    var category: AccountAttachmentCategory = .all {
        didSet {
            guard oldValue != category else { return }
            recomputeDerivedPresentation()
        }
    }

    var searchText = "" {
        didSet {
            guard oldValue != searchText else { return }
            recomputeDerivedPresentation()
        }
    }

    var allowedGroupIds: Set<String>? {
        didSet {
            guard oldValue != allowedGroupIds else { return }
            recomputeDerivedPresentation()
        }
    }

    private(set) var selectedGroupIdHex: String?
    private(set) var isLoading = false
    private(set) var loadError: String?
    private(set) var hasNewAttachments = false
    private(set) var scope: AccountAttachmentScope?
    private(set) var nextExpiry: UInt64?

    private var baseline: AccountAttachmentHistoryClient.VersionBox?
    private var cursor: AccountAttachmentHistoryClient.CursorBox?
    private var canLoadMore = true
    private(set) var didLoad = false
    private var loadedQuery: AccountAttachmentQueryFfi?
    private var inFlightQuery: AccountAttachmentQueryFfi?
    private var pendingVersionRefreshNowSeconds: UInt64?
    private var generation = 0
    private var filterOwnerAccount: String?
    private let pageLimit: UInt32
    private let maxFilteredPageHops: Int

    init(
        pageLimit: UInt32 = AccountAttachmentLibraryPresentation.defaultPageLimit,
        maxFilteredPageHops: Int = AccountAttachmentLibraryPresentation.maxFilteredPageHops
    ) {
        self.pageLimit = pageLimit
        self.maxFilteredPageHops = maxFilteredPageHops
    }

    var hasMore: Bool { didLoad && canLoadMore }
    var waitingForFirstPage: Bool { items.isEmpty && (isLoading || (!didLoad && loadError == nil)) }

    var currentQuery: AccountAttachmentQueryFfi {
        AccountAttachmentQueryFfi(
            groups: selectedGroupIdHex.map { [$0] } ?? [],
            senders: [],
            minTimelineAt: nil,
            maxTimelineAt: nil
        )
    }

    func rebuildMonthSections() {
        visualMonthSections = AccountAttachmentLibraryPresentation.monthSections(visualItems)
    }

    func reset() {
        generation &+= 1
        scope = nil
        filterOwnerAccount = nil
        inFlightQuery = nil
        isLoading = false
        loadError = nil
        resetPages()
        selectedGroupIdHex = nil
        searchText = ""
        allowedGroupIds = nil
    }

    func load(using appState: AppState, force: Bool = false, nextPage: Bool = false) async {
        let readable = AccountAttachmentScope(appState: appState)
        let owner = AccountAttachmentScope(ownerOf: appState)
        await load(
            scope: readable,
            ownerScope: owner,
            hasActiveAccount: appState.activeAccountRef != nil,
            clientProvider: {
                guard let current = AccountAttachmentScope(appState: appState),
                      current == readable,
                      let client = appState.client else {
                    throw CancellationError()
                }
                return .live(client.marmot)
            },
            force: force,
            nextPage: nextPage
        )
    }

    func selectGroupFilter(_ groupIdHex: String?, using appState: AppState) async {
        guard selectedGroupIdHex != groupIdHex else { return }
        selectedGroupIdHex = groupIdHex
        await load(using: appState, force: true)
    }

    func selectGroupFilter(
        _ groupIdHex: String?,
        scope: AccountAttachmentScope?,
        ownerScope: AccountAttachmentScope?,
        hasActiveAccount: Bool,
        clientProvider: @escaping @MainActor () throws -> AccountAttachmentHistoryClient
    ) async {
        guard selectedGroupIdHex != groupIdHex else { return }
        selectedGroupIdHex = groupIdHex
        await load(
            scope: scope,
            ownerScope: ownerScope,
            hasActiveAccount: hasActiveAccount,
            clientProvider: clientProvider,
            force: true
        )
    }

    func load(
        scope newScope: AccountAttachmentScope?,
        ownerScope: AccountAttachmentScope?,
        hasActiveAccount: Bool,
        clientProvider: @MainActor () throws -> AccountAttachmentHistoryClient,
        force: Bool = false,
        nextPage: Bool = false
    ) async {
        guard let newScope else {
            if let ownerScope, scope == ownerScope {
                if force || loadedQuery != currentQuery {
                    generation &+= 1
                    isLoading = false
                    inFlightQuery = nil
                    resetPages()
                } else if isLoading {
                    generation &+= 1
                    isLoading = false
                    inFlightQuery = nil
                    pendingVersionRefreshNowSeconds = nil
                }
                return
            }
            generation &+= 1
            scope = nil
            inFlightQuery = nil
            resetPages()
            if !hasActiveAccount {
                filterOwnerAccount = nil
                selectedGroupIdHex = nil
                searchText = ""
                allowedGroupIds = nil
            }
            loadError = hasActiveAccount ? nil : L10n.string("Couldn't load media and files.")
            isLoading = hasActiveAccount
            return
        }

        if scope != newScope {
            let accountChanged = filterOwnerAccount != nil && filterOwnerAccount != newScope.account
            generation &+= 1
            scope = newScope
            filterOwnerAccount = newScope.account
            isLoading = false
            inFlightQuery = nil
            resetPages()
            if accountChanged {
                selectedGroupIdHex = nil
                searchText = ""
                allowedGroupIds = nil
            }
        }

        let queryChanged = (loadedQuery != nil && loadedQuery != currentQuery)
            || (inFlightQuery != nil && inFlightQuery != currentQuery)
        guard !isLoading || force || queryChanged, force || nextPage || !didLoad || queryChanged else { return }
        guard !nextPage || hasMore else { return }
        if force || queryChanged {
            generation &+= 1
            inFlightQuery = nil
            resetPages()
        }

        let requestGeneration = generation
        let query = currentQuery
        inFlightQuery = query
        isLoading = true
        loadError = nil
        defer {
            if generation == requestGeneration {
                isLoading = false
                inFlightQuery = nil
            }
        }

        do {
            var hops = 0
            while true {
                let (entries, pageVersion, pageNextCursor, pageNextExpiry) = try await readNextPage(
                    in: newScope,
                    query: query,
                    requestGeneration: requestGeneration,
                    clientProvider: clientProvider
                )
                guard generation == requestGeneration, scope == newScope else { return }

                let mapped = AccountAttachmentLibraryPresentation.items(from: entries)
                var seenIDs = Set(items.map(\.id))
                let uniqueNew = mapped.filter { seenIDs.insert($0.id).inserted }
                items.append(contentsOf: uniqueNew)
                baseline = baseline ?? pageVersion
                cursor = pageNextCursor
                canLoadMore = pageNextCursor != nil
                nextExpiry = Self.earliestExpiry(nextExpiry, pageNextExpiry)
                loadedQuery = query
                didLoad = true
                recomputeDerivedPresentation()

                let newlyMatchedCount = uniqueNew.filter {
                    AccountAttachmentLibraryPresentation.matches(
                        $0,
                        category: category,
                        searchText: searchText,
                        allowedGroupIds: allowedGroupIds
                    )
                }.count
                let totalMatchedCount = filteredItems.count
                let shouldContinueForFilter = nextPage
                    ? AccountAttachmentLibraryPresentation.shouldReadPastFilteredPage(
                        matchedCount: newlyMatchedCount,
                        hasMore: canLoadMore
                    )
                    : AccountAttachmentLibraryPresentation.shouldReadPastFilteredPage(
                        matchedCount: totalMatchedCount,
                        hasMore: canLoadMore
                    )

                if shouldContinueForFilter, hops < maxFilteredPageHops {
                    hops += 1
                    continue
                }
                break
            }
        } catch is CancellationError {
            if generation == requestGeneration {
                pendingVersionRefreshNowSeconds = nil
            }
            return
        } catch {
            guard generation == requestGeneration else { return }
            pendingVersionRefreshNowSeconds = nil
            loadError = L10n.string("Couldn't load media and files.")
            return
        }

        guard generation == requestGeneration, scope == newScope else { return }
        isLoading = false
        inFlightQuery = nil
        if let pendingNowSeconds = pendingVersionRefreshNowSeconds {
            pendingVersionRefreshNowSeconds = nil
            guard !Task.isCancelled else { return }
            await refreshVersion(
                scope: newScope,
                ownerScope: ownerScope,
                hasActiveAccount: hasActiveAccount,
                clientProvider: clientProvider,
                nowSeconds: pendingNowSeconds
            )
        }
    }

    func refreshVersion(
        using appState: AppState,
        nowSeconds: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) async {
        let readable = AccountAttachmentScope(appState: appState)
        await refreshVersion(
            scope: readable,
            ownerScope: AccountAttachmentScope(ownerOf: appState),
            hasActiveAccount: appState.activeAccountRef != nil,
            clientProvider: {
                guard let current = AccountAttachmentScope(appState: appState),
                      current == readable,
                      let client = appState.client else {
                    throw CancellationError()
                }
                return .live(client.marmot)
            },
            nowSeconds: nowSeconds
        )
    }

    func refreshVersion(
        scope currentScope: AccountAttachmentScope?,
        ownerScope: AccountAttachmentScope?,
        hasActiveAccount: Bool,
        clientProvider: @MainActor () throws -> AccountAttachmentHistoryClient,
        nowSeconds: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) async {
        if isLoading {
            if let activeScope = scope, currentScope == activeScope {
                pendingVersionRefreshNowSeconds = max(pendingVersionRefreshNowSeconds ?? nowSeconds, nowSeconds)
            }
            return
        }
        guard let previous = baseline,
              let activeScope = scope,
              currentScope == activeScope else { return }

        if let expiry = nextExpiry, nowSeconds >= expiry {
            await load(
                scope: currentScope,
                ownerScope: ownerScope,
                hasActiveAccount: hasActiveAccount,
                clientProvider: clientProvider,
                force: true
            )
            return
        }

        let ticket = generation
        do {
            let client = try clientProvider()
            let current = try await client.readVersion(activeScope.account)
            _ = try clientProvider()
            guard ticket == generation, scope == activeScope else { return }
            switch client.compareVersion(current, previous) {
            case .unchanged:
                break
            case .additions:
                hasNewAttachments = true
            case .restartRequired:
                await load(
                    scope: currentScope,
                    ownerScope: ownerScope,
                    hasActiveAccount: hasActiveAccount,
                    clientProvider: clientProvider,
                    force: true
                )
            }
        } catch {
            // Explicit pull-to-refresh or Retry surfaces read failures.
        }
    }

    private func readNextPage(
        in activeScope: AccountAttachmentScope,
        query: AccountAttachmentQueryFfi,
        requestGeneration: Int,
        clientProvider: @MainActor () throws -> AccountAttachmentHistoryClient
    ) async throws -> (
        entries: [AccountAttachmentEntryFfi],
        version: AccountAttachmentHistoryClient.VersionBox,
        nextCursor: AccountAttachmentHistoryClient.CursorBox?,
        nextExpiry: UInt64?
    ) {
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard generation == requestGeneration, scope == activeScope, inFlightQuery == query else {
                throw CancellationError()
            }
            let client = try clientProvider()
            let result = try await client.readPage(
                activeScope.account,
                query,
                pageLimit,
                cursor
            )
            _ = try clientProvider()
            guard generation == requestGeneration, scope == activeScope, inFlightQuery == query else {
                throw CancellationError()
            }

            switch result {
            case .page(let entries, let version, let nextCursor, let pageExpiry):
                if let previous = baseline,
                   client.compareVersion(version, previous) == .restartRequired {
                    resetPages()
                    guard attempt == 0 else { throw AttachmentReadError.stale }
                    continue
                }
                return (entries, version, nextCursor, pageExpiry)
            case .restartRequired, .cursorMismatch:
                resetPages()
                guard attempt == 0 else { throw AttachmentReadError.stale }
            case .invalidQuery, .invalidLimit:
                throw AttachmentReadError.unavailable
            }
        }
        throw AttachmentReadError.stale
    }

    private func resetPages() {
        items = []
        filteredItems = []
        visualItems = []
        visualMonthSections = []
        itemByID = [:]
        itemByAttachmentID = [:]
        baseline = nil
        cursor = nil
        canLoadMore = true
        nextExpiry = nil
        hasNewAttachments = false
        loadedQuery = nil
        pendingVersionRefreshNowSeconds = nil
        didLoad = false
    }

    private func recomputeDerivedPresentation() {
        filteredItems = AccountAttachmentLibraryPresentation.filteredItems(
            items,
            category: category,
            searchText: searchText,
            allowedGroupIds: allowedGroupIds
        )
        visualItems = filteredItems.filter(\.isVisual)
        visualMonthSections = AccountAttachmentLibraryPresentation.monthSections(visualItems)
        var byID: [String: AccountAttachmentItem] = [:]
        byID.reserveCapacity(items.count)
        var byAttachmentID: [String: AccountAttachmentItem] = [:]
        byAttachmentID.reserveCapacity(items.count)
        for item in items {
            byID[item.id] = item
            byAttachmentID[item.attachment.id] = item
        }
        itemByID = byID
        itemByAttachmentID = byAttachmentID
    }

    private static func earliestExpiry(_ lhs: UInt64?, _ rhs: UInt64?) -> UInt64? {
        switch (lhs, rhs) {
        case (nil, let right): return right
        case (let left, nil): return left
        case (let left?, let right?): return min(left, right)
        }
    }
}
