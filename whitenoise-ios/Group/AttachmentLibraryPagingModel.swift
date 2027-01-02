import Foundation
import MarmotKit

/// One normalized page response for `AttachmentLibraryPagingModel`.
/// Unifies single-chat (`AttachmentPageFfi`) and account-wide
/// (`AccountAttachmentPageFfi`) history reads behind one paging contract,
/// including `nextExpiry` so both screens handle expired attachments identically.
nonisolated enum AttachmentLibraryPageRead<Item: Sendable>: Sendable {
    struct VersionBox: Sendable {
        let raw: any Sendable
    }

    struct CursorBox: Sendable {
        let raw: any Sendable
    }

    case page(
        items: [Item],
        version: VersionBox,
        nextCursor: CursorBox?,
        canLoadMore: Bool,
        nextExpiry: UInt64?
    )
    case restartRequired
    case cursorMismatch
    case invalidQuery
    case invalidLimit
}

/// Type-erased page/version source for `AttachmentLibraryPagingModel`.
/// Keeping this parameterized lets production screens wrap live Marmot calls
/// while unit tests drive deterministic sequences without UniFFI handles.
nonisolated struct AttachmentLibraryPageSource<Query: Equatable & Sendable, Item: Sendable>: Sendable {
    let readPage: @Sendable (
        _ accountRef: String,
        _ query: Query,
        _ limit: UInt32,
        _ cursor: AttachmentLibraryPageRead<Item>.CursorBox?
    ) async throws -> AttachmentLibraryPageRead<Item>
    let readVersion: @Sendable (_ accountRef: String) async throws -> AttachmentLibraryPageRead<Item>.VersionBox
    let compareVersion: @Sendable (
        _ current: AttachmentLibraryPageRead<Item>.VersionBox,
        _ previous: AttachmentLibraryPageRead<Item>.VersionBox
    ) -> AttachmentHistoryChangeFfi
}

/// Shared cursor pagination, bounded filtered-page hops, version/expiry
/// invalidation, and account/runtime-generation fencing for attachment
/// libraries (`SharedMediaLibraryViewModel` and `AccountAttachmentLibraryModel`).
/// Each screen owns its own filters, links, and derived presentation on top of
/// `items`.
@MainActor
@Observable
final class AttachmentLibraryPagingModel<
    Item: Identifiable & Sendable,
    Scope: Equatable,
    Query: Equatable & Sendable
> where Item.ID: Hashable {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var items: [Item] = []
    private(set) var isLoading = false
    var loadError: String?
    private(set) var hasNewAttachments = false
    private(set) var scope: Scope?
    private(set) var nextExpiry: UInt64?
    private(set) var didLoad = false
    private(set) var canLoadMore = true
    private(set) var loadedQuery: Query?

    private var baseline: AttachmentLibraryPageRead<Item>.VersionBox?
    private var cursor: AttachmentLibraryPageRead<Item>.CursorBox?
    private var inFlightQuery: Query?
    private var pendingVersionRefreshNowSeconds: UInt64?
    private var generation = 0
    private let pageLimit: UInt32
    private let maxFilteredPageHops: Int

    init(pageLimit: UInt32, maxFilteredPageHops: Int) {
        self.pageLimit = pageLimit
        self.maxFilteredPageHops = maxFilteredPageHops
    }

    var hasMore: Bool { didLoad && canLoadMore }
    var waitingForFirstPage: Bool { items.isEmpty && (isLoading || (!didLoad && loadError == nil)) }

    func reset(onPagesReset: @MainActor () -> Void = {}) {
        generation &+= 1
        scope = nil
        inFlightQuery = nil
        isLoading = false
        loadError = nil
        resetPages(onPagesReset: onPagesReset)
    }

    /// Cancels any in-flight page load and clears scope/pages (used when a
    /// sibling tab like Links detects a scope change or loss).
    func cancelAndResetScope(
        hasActiveAccount: Bool,
        errorMessage: String?,
        onPagesReset: @MainActor () -> Void = {}
    ) {
        generation &+= 1
        scope = nil
        inFlightQuery = nil
        isLoading = false
        resetPages(onPagesReset: onPagesReset)
        loadError = hasActiveAccount ? nil : errorMessage
    }

    /// Synchronizes `scope` for a sibling loader (such as `loadLinks`) and
    /// returns `true` when the scope changed and pages were cleared.
    @discardableResult
    func synchronizeScope(_ newScope: Scope, onPagesReset: @MainActor () -> Void = {}) -> Bool {
        guard scope != newScope else { return false }
        generation &+= 1
        scope = newScope
        inFlightQuery = nil
        isLoading = false
        resetPages(onPagesReset: onPagesReset)
        return true
    }

    func load(
        scope newScope: Scope?,
        ownerScope: Scope?,
        accountRef: (Scope) -> String,
        hasActiveAccount: Bool,
        query queryProvider: @MainActor () -> Query,
        errorMessage: String,
        sourceProvider: @MainActor () throws -> AttachmentLibraryPageSource<Query, Item>,
        force: Bool = false,
        nextPage: Bool = false,
        onScopeLost: @MainActor () -> Void = {},
        onScopeChanged: @MainActor (_ newScope: Scope) -> Void = { _ in },
        onPagesReset: @MainActor () -> Void = {},
        onItemsChanged: @MainActor () -> Void = {},
        shouldContinueAfterPage: @MainActor (
            _ pageItems: [Item],
            _ newlyAdded: [Item],
            _ allItems: [Item],
            _ isNextPage: Bool,
            _ hasMore: Bool
        ) -> Bool = { _, _, _, _, _ in false }
    ) async {
        guard let newScope else {
            if let ownerScope, scope == ownerScope {
                let shouldReset = force || loadedQuery != queryProvider()
                if shouldReset {
                    generation &+= 1
                    isLoading = false
                    inFlightQuery = nil
                    resetPages(onPagesReset: onPagesReset)
                } else if isLoading {
                    generation &+= 1
                    isLoading = false
                    inFlightQuery = nil
                }
                return
            }
            generation &+= 1
            scope = nil
            inFlightQuery = nil
            resetPages(onPagesReset: onPagesReset)
            onScopeLost()
            loadError = hasActiveAccount ? nil : errorMessage
            isLoading = hasActiveAccount
            return
        }

        if scope != newScope {
            generation &+= 1
            scope = newScope
            isLoading = false
            inFlightQuery = nil
            resetPages(onPagesReset: onPagesReset)
            onScopeChanged(newScope)
        }

        let query = queryProvider()
        let queryChanged = (loadedQuery != nil && loadedQuery != query)
            || (inFlightQuery != nil && inFlightQuery != query)
        guard !isLoading || force || queryChanged, force || nextPage || !didLoad || queryChanged else { return }
        guard !nextPage || hasMore else { return }
        if force || queryChanged {
            generation &+= 1
            inFlightQuery = nil
            resetPages(onPagesReset: onPagesReset)
        }

        let requestGeneration = generation
        inFlightQuery = query
        isLoading = true
        loadError = nil
        var ownsLoadState = true
        defer {
            if ownsLoadState, generation == requestGeneration {
                isLoading = false
                inFlightQuery = nil
            }
        }

        do {
            var hops = 0
            while true {
                let (pageItems, pageVersion, pageNextCursor, pageHasMore, pageNextExpiry) = try await readNextPage(
                    in: newScope,
                    accountRef: accountRef(newScope),
                    query: query,
                    requestGeneration: requestGeneration,
                    sourceProvider: sourceProvider,
                    onPagesReset: onPagesReset
                )
                guard generation == requestGeneration, scope == newScope else { return }

                var seenIDs = Set(items.map(\.id))
                let uniqueNew = pageItems.filter { seenIDs.insert($0.id).inserted }
                items.append(contentsOf: uniqueNew)
                baseline = baseline ?? pageVersion
                cursor = pageNextCursor
                canLoadMore = pageHasMore
                nextExpiry = Self.earliestExpiry(nextExpiry, pageNextExpiry)
                loadedQuery = query
                didLoad = true
                onItemsChanged()

                if shouldContinueAfterPage(pageItems, uniqueNew, items, nextPage, canLoadMore),
                   hops < maxFilteredPageHops {
                    hops += 1
                    continue
                }
                break
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            loadError = errorMessage
            return
        }

        guard generation == requestGeneration, scope == newScope else { return }
        ownsLoadState = false
        isLoading = false
        inFlightQuery = nil
        guard !Task.isCancelled else { return }
        if let pendingNowSeconds = pendingVersionRefreshNowSeconds {
            pendingVersionRefreshNowSeconds = nil
            await refreshVersion(
                scope: newScope,
                ownerScope: ownerScope,
                accountRef: accountRef,
                hasActiveAccount: hasActiveAccount,
                query: queryProvider,
                errorMessage: errorMessage,
                sourceProvider: sourceProvider,
                nowSeconds: pendingNowSeconds,
                onScopeLost: onScopeLost,
                onScopeChanged: onScopeChanged,
                onPagesReset: onPagesReset,
                onItemsChanged: onItemsChanged,
                shouldContinueAfterPage: shouldContinueAfterPage
            )
        }
    }

    func refreshVersion(
        scope currentScope: Scope?,
        ownerScope: Scope?,
        accountRef: (Scope) -> String,
        hasActiveAccount: Bool,
        query queryProvider: @MainActor () -> Query,
        errorMessage: String,
        sourceProvider: @MainActor () throws -> AttachmentLibraryPageSource<Query, Item>,
        nowSeconds: UInt64 = UInt64(Date().timeIntervalSince1970),
        onScopeLost: @MainActor () -> Void = {},
        onScopeChanged: @MainActor (_ newScope: Scope) -> Void = { _ in },
        onPagesReset: @MainActor () -> Void = {},
        onItemsChanged: @MainActor () -> Void = {},
        shouldContinueAfterPage: @MainActor (
            _ pageItems: [Item],
            _ newlyAdded: [Item],
            _ allItems: [Item],
            _ isNextPage: Bool,
            _ hasMore: Bool
        ) -> Bool = { _, _, _, _, _ in false }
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
                accountRef: accountRef,
                hasActiveAccount: hasActiveAccount,
                query: queryProvider,
                errorMessage: errorMessage,
                sourceProvider: sourceProvider,
                force: true,
                onScopeLost: onScopeLost,
                onScopeChanged: onScopeChanged,
                onPagesReset: onPagesReset,
                onItemsChanged: onItemsChanged,
                shouldContinueAfterPage: shouldContinueAfterPage
            )
            return
        }

        let ticket = generation
        do {
            let source = try sourceProvider()
            let current = try await source.readVersion(accountRef(activeScope))
            _ = try sourceProvider()
            guard ticket == generation, scope == activeScope else { return }
            switch source.compareVersion(current, previous) {
            case .unchanged:
                break
            case .additions:
                hasNewAttachments = true
            case .restartRequired:
                await load(
                    scope: currentScope,
                    ownerScope: ownerScope,
                    accountRef: accountRef,
                    hasActiveAccount: hasActiveAccount,
                    query: queryProvider,
                    errorMessage: errorMessage,
                    sourceProvider: sourceProvider,
                    force: true,
                    onScopeLost: onScopeLost,
                    onScopeChanged: onScopeChanged,
                    onPagesReset: onPagesReset,
                    onItemsChanged: onItemsChanged,
                    shouldContinueAfterPage: shouldContinueAfterPage
                )
            }
        } catch {
            // Explicit pull-to-refresh or Retry surfaces read failures.
        }
    }

    private func readNextPage(
        in activeScope: Scope,
        accountRef: String,
        query: Query,
        requestGeneration: Int,
        sourceProvider: @MainActor () throws -> AttachmentLibraryPageSource<Query, Item>,
        onPagesReset: @MainActor () -> Void
    ) async throws -> (
        items: [Item],
        version: AttachmentLibraryPageRead<Item>.VersionBox,
        nextCursor: AttachmentLibraryPageRead<Item>.CursorBox?,
        canLoadMore: Bool,
        nextExpiry: UInt64?
    ) {
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard generation == requestGeneration, scope == activeScope, inFlightQuery == query else {
                throw CancellationError()
            }
            let source = try sourceProvider()
            let result = try await source.readPage(accountRef, query, pageLimit, cursor)
            try Task.checkCancellation()
            _ = try sourceProvider()
            guard generation == requestGeneration, scope == activeScope, inFlightQuery == query else {
                throw CancellationError()
            }

            switch result {
            case .page(let pageItems, let version, let nextCursor, let hasMore, let pageExpiry):
                if let previous = baseline,
                   source.compareVersion(version, previous) == .restartRequired {
                    resetPages(onPagesReset: onPagesReset)
                    guard attempt == 0 else { throw AttachmentReadError.stale }
                    continue
                }
                return (pageItems, version, nextCursor, hasMore, pageExpiry)
            case .restartRequired, .cursorMismatch:
                resetPages(onPagesReset: onPagesReset)
                guard attempt == 0 else { throw AttachmentReadError.stale }
            case .invalidQuery, .invalidLimit:
                throw AttachmentReadError.unavailable
            }
        }
        throw AttachmentReadError.stale
    }

    private func resetPages(onPagesReset: @MainActor () -> Void) {
        items = []
        baseline = nil
        cursor = nil
        canLoadMore = true
        nextExpiry = nil
        hasNewAttachments = false
        loadedQuery = nil
        pendingVersionRefreshNowSeconds = nil
        didLoad = false
        onPagesReset()
    }

    private static func earliestExpiry(_ lhs: UInt64?, _ rhs: UInt64?) -> UInt64? {
        switch (lhs, rhs) {
        case (nil, let right): return right
        case (let left, nil): return left
        case (let left?, let right?): return min(left, right)
        }
    }
}
