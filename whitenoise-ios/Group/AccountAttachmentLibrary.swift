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
        attachment.isVisualGalleryMedia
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

/// Screen store for the account-wide Media & Files browser. Delegates cursor
/// pagination, bounded filtered-page hops, version/expiry invalidation, and
/// account/runtime isolation to `AttachmentLibraryPagingModel`.
@MainActor
@Observable
final class AccountAttachmentLibraryModel {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private let paging: AttachmentLibraryPagingModel<
        AccountAttachmentItem,
        AccountAttachmentScope,
        AccountAttachmentQueryFfi
    >

    var items: [AccountAttachmentItem] { paging.items }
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
    var isLoading: Bool { paging.isLoading }
    var loadError: String? { paging.loadError }
    var hasNewAttachments: Bool { paging.hasNewAttachments }
    var scope: AccountAttachmentScope? { paging.scope }
    var nextExpiry: UInt64? { paging.nextExpiry }
    var didLoad: Bool { paging.didLoad }
    var hasMore: Bool { paging.hasMore }
    var waitingForFirstPage: Bool { paging.waitingForFirstPage }

    private var filterOwnerAccount: String?

    init(
        pageLimit: UInt32 = AccountAttachmentLibraryPresentation.defaultPageLimit,
        maxFilteredPageHops: Int = AccountAttachmentLibraryPresentation.maxFilteredPageHops
    ) {
        paging = AttachmentLibraryPagingModel(
            pageLimit: pageLimit,
            maxFilteredPageHops: maxFilteredPageHops
        )
    }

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
        paging.reset { self.resetDerivedPresentation() }
        filterOwnerAccount = nil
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
        await paging.load(
            scope: newScope,
            ownerScope: ownerScope,
            accountRef: \.account,
            hasActiveAccount: hasActiveAccount,
            query: { self.currentQuery },
            errorMessage: L10n.string("Couldn't load media and files."),
            sourceProvider: { Self.pageSource(from: try clientProvider()) },
            force: force,
            nextPage: nextPage,
            onScopeLost: {
                if !hasActiveAccount {
                    self.clearFilters()
                }
            },
            onScopeChanged: { updatedScope in
                let accountChanged = self.filterOwnerAccount != nil && self.filterOwnerAccount != updatedScope.account
                self.filterOwnerAccount = updatedScope.account
                if accountChanged {
                    self.selectedGroupIdHex = nil
                    self.searchText = ""
                    self.allowedGroupIds = nil
                }
            },
            onPagesReset: { self.resetDerivedPresentation() },
            onItemsChanged: { self.recomputeDerivedPresentation() },
            shouldContinueAfterPage: { _, newlyAdded, _, isNextPage, hasMore in
                self.shouldContinueAfterPage(newlyAdded: newlyAdded, isNextPage: isNextPage, hasMore: hasMore)
            }
        )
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
        await paging.refreshVersion(
            scope: currentScope,
            ownerScope: ownerScope,
            accountRef: \.account,
            hasActiveAccount: hasActiveAccount,
            query: { self.currentQuery },
            errorMessage: L10n.string("Couldn't load media and files."),
            sourceProvider: { Self.pageSource(from: try clientProvider()) },
            nowSeconds: nowSeconds,
            onScopeLost: {
                if !hasActiveAccount {
                    self.clearFilters()
                }
            },
            onScopeChanged: { updatedScope in
                let accountChanged = self.filterOwnerAccount != nil && self.filterOwnerAccount != updatedScope.account
                self.filterOwnerAccount = updatedScope.account
                if accountChanged {
                    self.selectedGroupIdHex = nil
                    self.searchText = ""
                    self.allowedGroupIds = nil
                }
            },
            onPagesReset: { self.resetDerivedPresentation() },
            onItemsChanged: { self.recomputeDerivedPresentation() },
            shouldContinueAfterPage: { _, newlyAdded, _, isNextPage, hasMore in
                self.shouldContinueAfterPage(newlyAdded: newlyAdded, isNextPage: isNextPage, hasMore: hasMore)
            }
        )
    }

    private func shouldContinueAfterPage(
        newlyAdded: [AccountAttachmentItem],
        isNextPage: Bool,
        hasMore: Bool
    ) -> Bool {
        let newlyMatchedCount = newlyAdded.filter {
            AccountAttachmentLibraryPresentation.matches(
                $0,
                category: category,
                searchText: searchText,
                allowedGroupIds: allowedGroupIds
            )
        }.count
        return AccountAttachmentLibraryPresentation.shouldReadPastFilteredPage(
            matchedCount: isNextPage ? newlyMatchedCount : filteredItems.count,
            hasMore: hasMore
        )
    }

    private func clearFilters() {
        filterOwnerAccount = nil
        selectedGroupIdHex = nil
        searchText = ""
        allowedGroupIds = nil
    }

    private func resetDerivedPresentation() {
        filteredItems = []
        visualItems = []
        visualMonthSections = []
        itemByID = [:]
        itemByAttachmentID = [:]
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

    private static func pageSource(
        from client: AccountAttachmentHistoryClient
    ) -> AttachmentLibraryPageSource<AccountAttachmentQueryFfi, AccountAttachmentItem> {
        AttachmentLibraryPageSource(
            readPage: { accountRef, query, limit, cursorBox in
                let rawCursor = cursorBox.map { AccountAttachmentHistoryClient.CursorBox(raw: $0.raw) }
                let result = try await client.readPage(accountRef, query, limit, rawCursor)
                switch result {
                case .page(let entries, let version, let nextCursor, let nextExpiry):
                    let mapped = AccountAttachmentLibraryPresentation.items(from: entries)
                    return .page(
                        items: mapped,
                        version: .init(raw: version.raw),
                        nextCursor: nextCursor.map { .init(raw: $0.raw) },
                        canLoadMore: nextCursor != nil,
                        nextExpiry: nextExpiry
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
                let version = try await client.readVersion(accountRef)
                return .init(raw: version.raw)
            },
            compareVersion: { current, previous in
                client.compareVersion(.init(raw: current.raw), .init(raw: previous.raw))
            }
        )
    }
}
