import Foundation
import MarmotKit
import Observation
import Synchronization
import UIKit

/// Account-scoped, runtime-generation-fenced resolver and memory cache for
/// public Nostr event preview cards (`note`, `nevent`, `naddr`).
///
/// MDK owns relay fetching, signature verification, deletion tracking,
/// freshness/cooldown windows, and per-account encrypted persistence. This
/// store serves cached previews on the first frame, lets MDK revalidate stale
/// cached entries (including updated `naddr` articles), fences async work
/// against runtime generation replacement, prevents eviction of visible or
/// in-flight entries, and cancels all lookups on account change or erasure.
@MainActor
@Observable
final class NostrPublicEventStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    typealias CachedPreviewsReader = @Sendable (String, [String]) async throws -> [PublicEventPreviewFfi]
    typealias RemotePreviewResolver = @Sendable (String, String) async throws -> PublicEventPreviewFfi

    nonisolated static let maxCacheBatchSize = 16
    nonisolated static let maxCachedEntries = 128
    /// Matches MDK's 30-minute revalidation window so reopened views within an
    /// active session eventually re-ask MDK to check for `naddr` updates.
    nonisolated static let defaultRevalidationInterval: TimeInterval = 30 * 60

    struct Key: Hashable, Sendable {
        let accountScope: String
        let stableId: String

        init(accountScope: String, stableId: String) {
            self.accountScope = accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.stableId = stableId
        }
    }

    private(set) var states: [Key: NostrPublicEventCardState] = [:]
    private(set) var evictionRevision: UInt64 = 0
    @ObservationIgnored private var accessOrder: [Key] = []
    @ObservationIgnored private var inFlightTasks: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancellingTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var revalidatedAt: [Key: Date] = [:]
    @ObservationIgnored private var activeRuntimeGeneration: Int?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var scopeGenerations: [String: UInt64] = [:]
    @ObservationIgnored private let maxEntries: Int
    @ObservationIgnored private let revalidationInterval: TimeInterval
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let readCachedOverride: CachedPreviewsReader?
    @ObservationIgnored private let resolveRemoteOverride: RemotePreviewResolver?

    init(
        maxEntries: Int = NostrPublicEventStore.maxCachedEntries,
        revalidationInterval: TimeInterval = NostrPublicEventStore.defaultRevalidationInterval,
        now: @escaping () -> Date = Date.init,
        readCached: CachedPreviewsReader? = nil,
        resolveRemote: RemotePreviewResolver? = nil
    ) {
        self.maxEntries = max(1, maxEntries)
        self.revalidationInterval = max(0, revalidationInterval)
        self.now = now
        self.readCachedOverride = readCached
        self.resolveRemoteOverride = resolveRemote
    }

    func state(for reference: NostrPublicEventReference, accountScope: String) -> NostrPublicEventCardState {
        guard reference.isValid else { return .invalid }
        let key = Key(accountScope: accountScope, stableId: reference.stableId)
        return states[key] ?? .loading
    }

    /// Ensures every valid reference in `references` has a resolved or in-flight
    /// state for `(accountRef, accountScope, runtimeGeneration)`. Reads MDK's
    /// local cache first in batches of at most 16 for first-frame display, then
    /// lets MDK revalidate through `resolvePublicEventPreview` when network is
    /// permitted (honoring MDK's built-in 30s cooldown and 30m `naddr` TTL).
    func resolveIfNeeded(
        references: [NostrPublicEventReference],
        accountRef: String,
        accountScope: String,
        runtimeGeneration: Int,
        client: MarmotClient?,
        allowNetwork: Bool = true
    ) {
        syncRuntimeGeneration(runtimeGeneration)
        let validReferences = references.filter(\.isValid)
        guard !validReferences.isEmpty else { return }

        let currentTime = now()
        var pendingCacheReads: [NostrPublicEventReference] = []
        var pendingRevalidations: [NostrPublicEventReference] = []
        var queuedKeys: Set<Key> = []

        for reference in validReferences {
            let key = Key(accountScope: accountScope, stableId: reference.stableId)
            guard !queuedKeys.contains(key) else { continue }
            if inFlightTasks[key] != nil {
                continue
            }
            if let existing = states[key], existing != .loading {
                touch(key)
                if allowNetwork, shouldRevalidateInMemory(key: key, state: existing, now: currentTime) {
                    queuedKeys.insert(key)
                    pendingRevalidations.append(reference)
                }
                continue
            }
            queuedKeys.insert(key)
            pendingCacheReads.append(reference)
        }

        let normalizedScope = Self.normalizeScope(accountScope)
        let storeGeneration = generation
        let scopeGeneration = scopeGenerations[normalizedScope] ?? 0
        let remoteResolver = makeRemoteResolver(client: client)

        for reference in pendingRevalidations {
            guard let remoteResolver else { continue }
            let key = Key(accountScope: accountScope, stableId: reference.stableId)
            startRemoteTask(
                reference: reference,
                key: key,
                accountRef: accountRef,
                runtimeGeneration: runtimeGeneration,
                storeGeneration: storeGeneration,
                scopeGeneration: scopeGeneration,
                resolver: remoteResolver
            )
        }

        guard !pendingCacheReads.isEmpty else { return }

        let cachedReader = makeCachedReader(client: client)
        guard let cachedReader else {
            for reference in pendingCacheReads {
                let key = Key(accountScope: accountScope, stableId: reference.stableId)
                setState(.failed, for: key, touchRecency: true)
            }
            return
        }

        // Batch cached reads in chunks of at most 16 (MDK's contract) while
        // tracking one cancellable task per key so duplicate rows share work.
        let batches = stride(from: 0, to: pendingCacheReads.count, by: Self.maxCacheBatchSize).map { start in
            Array(pendingCacheReads[start..<min(start + Self.maxCacheBatchSize, pendingCacheReads.count)])
        }

        for batch in batches {
            let batchTask = Task { [weak self] in
                guard let self else { return }
                let cachedPreviews = await self.performCachedBatch(
                    references: batch,
                    accountRef: accountRef,
                    reader: cachedReader
                )
                guard !Task.isCancelled,
                      self.isCurrent(
                          storeGeneration: storeGeneration,
                          scope: normalizedScope,
                          scopeGeneration: scopeGeneration,
                          runtimeGeneration: runtimeGeneration
                      )
                else { return }

                for (index, reference) in batch.enumerated() {
                    guard !Task.isCancelled,
                          self.isCurrent(
                              storeGeneration: storeGeneration,
                              scope: normalizedScope,
                              scopeGeneration: scopeGeneration,
                              runtimeGeneration: runtimeGeneration
                          )
                    else { return }
                    let key = Key(accountScope: accountScope, stableId: reference.stableId)
                    let cachedPreview = cachedPreviews.indices.contains(index) ? cachedPreviews[index] : nil

                    if let cachedPreview, cachedPreview.state != .missing {
                        let resolvedState = NostrPublicEventCardModel.state(from: cachedPreview)
                        // Publish cached state immediately for first-frame display.
                        self.applyCachedState(
                            key: key,
                            newState: resolvedState,
                            storeGeneration: storeGeneration,
                            scopeGeneration: scopeGeneration,
                            runtimeGeneration: runtimeGeneration
                        )
                        // Allow MDK to revalidate cached events (e.g. updated naddr
                        // articles or incomplete relay coverage) when network is enabled.
                        if allowNetwork,
                           cachedPreview.state != .unsupported,
                           let remoteResolver {
                            self.startRemoteTask(
                                reference: reference,
                                key: key,
                                accountRef: accountRef,
                                runtimeGeneration: runtimeGeneration,
                                storeGeneration: storeGeneration,
                                scopeGeneration: scopeGeneration,
                                resolver: remoteResolver
                            )
                        } else {
                            self.inFlightTasks.removeValue(forKey: key)
                        }
                        continue
                    }

                    guard allowNetwork, let remoteResolver else {
                        self.finishResolution(
                            key: key,
                            newState: .unavailable,
                            storeGeneration: storeGeneration,
                            scopeGeneration: scopeGeneration,
                            runtimeGeneration: runtimeGeneration,
                            markRevalidated: false
                        )
                        continue
                    }

                    self.startRemoteTask(
                        reference: reference,
                        key: key,
                        accountRef: accountRef,
                        runtimeGeneration: runtimeGeneration,
                        storeGeneration: storeGeneration,
                        scopeGeneration: scopeGeneration,
                        resolver: remoteResolver
                    )
                }
            }

            for reference in batch {
                let key = Key(accountScope: accountScope, stableId: reference.stableId)
                setState(.loading, for: key, touchRecency: true)
                inFlightTasks[key] = batchTask
            }
        }
    }

    /// Explicitly retries relay resolution for one reference. Keeps loaded
    /// content visible if a refresh fails; transitions non-loaded states back
    /// through `.loading`.
    func retry(
        reference: NostrPublicEventReference,
        accountRef: String,
        accountScope: String,
        runtimeGeneration: Int,
        client: MarmotClient?
    ) {
        syncRuntimeGeneration(runtimeGeneration)
        guard reference.isValid else { return }
        let key = Key(accountScope: accountScope, stableId: reference.stableId)
        inFlightTasks.removeValue(forKey: key)?.cancel()

        guard let remoteResolver = makeRemoteResolver(client: client) else {
            if case .loaded = states[key] { return }
            setState(.failed, for: key, touchRecency: true)
            return
        }

        if case .loaded = states[key] {
            touch(key)
        } else {
            setState(.loading, for: key, touchRecency: true)
        }

        let storeGeneration = generation
        let scopeGeneration = scopeGenerations[key.accountScope] ?? 0
        startRemoteTask(
            reference: reference,
            key: key,
            accountRef: accountRef,
            runtimeGeneration: runtimeGeneration,
            storeGeneration: storeGeneration,
            scopeGeneration: scopeGeneration,
            resolver: remoteResolver
        )
    }

    func cancelAndClear(forAccountScope accountScope: String) {
        let normalized = Self.normalizeScope(accountScope)
        guard !normalized.isEmpty else { return }
        // Advance only this scope's generation so in-flight lookups for other
        // active profiles keep running and settle cleanly.
        scopeGenerations[normalized, default: 0] &+= 1
        let matchingKeys = inFlightTasks.keys.filter { $0.accountScope == normalized }
        for key in matchingKeys {
            if let task = inFlightTasks.removeValue(forKey: key) {
                task.cancel()
                cancellingTasks.append(task)
            }
        }
        states = states.filter { $0.key.accountScope != normalized }
        revalidatedAt = revalidatedAt.filter { $0.key.accountScope != normalized }
        accessOrder.removeAll { $0.accountScope == normalized }
    }

    func clearAll() {
        generation &+= 1
        scopeGenerations.removeAll()
        activeRuntimeGeneration = nil
        for task in inFlightTasks.values {
            task.cancel()
            cancellingTasks.append(task)
        }
        inFlightTasks.removeAll()
        states.removeAll()
        revalidatedAt.removeAll()
        accessOrder.removeAll()
    }

    /// Awaits every active and recently cancelled task so callers and tests
    /// can verify post-cancellation state deterministically.
    func drainInFlightTasks() async {
        let tasks = Array(inFlightTasks.values) + cancellingTasks
        cancellingTasks.removeAll()
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Private Resolution Helpers

    private func syncRuntimeGeneration(_ runtimeGeneration: Int) {
        if let current = activeRuntimeGeneration {
            guard current != runtimeGeneration else { return }
            // Runtime replaced (e.g. foreground resume): cancel work bound to
            // the closed runtime, clear stale failures/loading entries, and
            // allow loaded entries to revalidate against the live runtime.
            generation &+= 1
            for task in inFlightTasks.values {
                task.cancel()
                cancellingTasks.append(task)
            }
            inFlightTasks.removeAll()
            revalidatedAt.removeAll()
            states = states.filter { _, value in
                switch value {
                case .loaded, .deleted, .invalid: true
                case .loading, .unavailable, .failed: false
                }
            }
            accessOrder.removeAll { states[$0] == nil }
            activeRuntimeGeneration = runtimeGeneration
        } else {
            activeRuntimeGeneration = runtimeGeneration
        }
    }

    private static func normalizeScope(_ accountScope: String) -> String {
        accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func isCurrent(
        storeGeneration: UInt64,
        scope: String,
        scopeGeneration: UInt64,
        runtimeGeneration: Int
    ) -> Bool {
        generation == storeGeneration
            && (scopeGenerations[scope] ?? 0) == scopeGeneration
            && activeRuntimeGeneration == runtimeGeneration
    }

    private func shouldRevalidateInMemory(
        key: Key,
        state: NostrPublicEventCardState,
        now: Date
    ) -> Bool {
        switch state {
        case .loaded:
            guard let validated = revalidatedAt[key] else { return true }
            return now.timeIntervalSince(validated) >= revalidationInterval
        case .loading, .deleted, .unavailable, .invalid, .failed:
            return false
        }
    }

    private func makeCachedReader(client: MarmotClient?) -> CachedPreviewsReader? {
        if let readCachedOverride { return readCachedOverride }
        guard let client else { return nil }
        return { accountRef, references in
            try await client.cachedPublicEventPreviews(accountRef: accountRef, references: references)
        }
    }

    private func makeRemoteResolver(client: MarmotClient?) -> RemotePreviewResolver? {
        if let resolveRemoteOverride { return resolveRemoteOverride }
        guard let client else { return nil }
        return { accountRef, reference in
            try await client.resolvePublicEventPreview(accountRef: accountRef, reference: reference)
        }
    }

    private func performCachedBatch(
        references: [NostrPublicEventReference],
        accountRef: String,
        reader: CachedPreviewsReader
    ) async -> [PublicEventPreviewFfi] {
        do {
            return try await reader(accountRef, references.map(\.authoredReference))
        } catch {
            // A failed cache read is not proof of absence; fall through to relay resolution.
            return []
        }
    }

    private func startRemoteTask(
        reference: NostrPublicEventReference,
        key: Key,
        accountRef: String,
        runtimeGeneration: Int,
        storeGeneration: UInt64,
        scopeGeneration: UInt64,
        resolver: @escaping RemotePreviewResolver
    ) {
        let task = Task { [weak self] in
            guard let self else { return }
            let nextState: NostrPublicEventCardState
            let didReachResolver: Bool
            do {
                let preview = try await resolver(accountRef, reference.authoredReference)
                try Task.checkCancellation()
                nextState = NostrPublicEventCardModel.state(from: preview)
                didReachResolver = true
            } catch is CancellationError {
                return
            } catch {
                nextState = .failed
                didReachResolver = false
            }
            guard !Task.isCancelled,
                  self.isCurrent(
                      storeGeneration: storeGeneration,
                      scope: key.accountScope,
                      scopeGeneration: scopeGeneration,
                      runtimeGeneration: runtimeGeneration
                  )
            else { return }
            self.finishResolution(
                key: key,
                newState: nextState,
                storeGeneration: storeGeneration,
                scopeGeneration: scopeGeneration,
                runtimeGeneration: runtimeGeneration,
                markRevalidated: didReachResolver
            )
        }
        inFlightTasks[key] = task
    }

    private func applyCachedState(
        key: Key,
        newState: NostrPublicEventCardState,
        storeGeneration: UInt64,
        scopeGeneration: UInt64,
        runtimeGeneration: Int
    ) {
        guard isCurrent(
            storeGeneration: storeGeneration,
            scope: key.accountScope,
            scopeGeneration: scopeGeneration,
            runtimeGeneration: runtimeGeneration
        ) else { return }
        let settled = settleState(previous: states[key], refreshed: newState)
        setState(settled, for: key, touchRecency: false)
    }

    private func finishResolution(
        key: Key,
        newState: NostrPublicEventCardState,
        storeGeneration: UInt64,
        scopeGeneration: UInt64,
        runtimeGeneration: Int,
        markRevalidated: Bool
    ) {
        guard isCurrent(
            storeGeneration: storeGeneration,
            scope: key.accountScope,
            scopeGeneration: scopeGeneration,
            runtimeGeneration: runtimeGeneration
        ) else { return }
        inFlightTasks.removeValue(forKey: key)
        if markRevalidated {
            revalidatedAt[key] = now()
        }
        let settled = settleState(previous: states[key], refreshed: newState)
        setState(settled, for: key, touchRecency: false)
    }

    private func settleState(
        previous: NostrPublicEventCardState?,
        refreshed: NostrPublicEventCardState
    ) -> NostrPublicEventCardState {
        if case .loaded = previous {
            switch refreshed {
            case .loaded, .deleted:
                return refreshed
            case .loading, .unavailable, .failed, .invalid:
                return previous ?? refreshed
            }
        }
        return refreshed
    }

    private func setState(_ state: NostrPublicEventCardState, for key: Key, touchRecency: Bool) {
        states[key] = state
        if touchRecency || !accessOrder.contains(key) {
            touch(key)
        }
        evictIfNeeded()
    }

    private func touch(_ key: Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        var didEvict = false
        while states.count > maxEntries {
            // Only evict settled entries outside the most-recent `maxEntries`
            // window so a newly requested visible entry cannot be evicted
            // while older entries remain in flight.
            let overflowCount = accessOrder.count - maxEntries
            guard overflowCount > 0,
                  let evictIndex = accessOrder.prefix(overflowCount).firstIndex(where: { inFlightTasks[$0] == nil })
            else {
                break
            }
            let evicted = accessOrder.remove(at: evictIndex)
            states.removeValue(forKey: evicted)
            revalidatedAt.removeValue(forKey: evicted)
            didEvict = true
        }
        if didEvict {
            evictionRevision &+= 1
        }
    }
}

// MARK: - Consent-Gated Reader Image Cache & Session

/// Bounded in-memory image cache for consented Nostr reader images, isolated per
/// account scope and cleared on sign-out wipe, account erasure, or memory reset.
@MainActor
final class NostrReaderImageCache {
    static let shared = NostrReaderImageCache(respectsGlobalErasure: true)

    private final class CachedImage: NSObject {
        let image: UIImage

        init(_ image: UIImage) {
            self.image = image
        }
    }

    private let respectsGlobalErasure: Bool

    var isBlockedByErasure: Bool {
        respectsGlobalErasure && AvatarCacheErasure.isInProgress
    }

    private let cache: NSCache<NSString, CachedImage> = {
        let cache = NSCache<NSString, CachedImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private var keysByAccount: [String: Set<String>] = [:]

    init(respectsGlobalErasure: Bool = false) {
        self.respectsGlobalErasure = respectsGlobalErasure
    }

    func image(for url: URL, accountScope: String) -> UIImage? {
        guard !isBlockedByErasure else { return nil }
        return cache.object(forKey: cacheKey(for: url, accountScope: accountScope) as NSString)?.image
    }

    func store(_ image: UIImage, for url: URL, accountScope: String) {
        guard !isBlockedByErasure else { return }
        let normalizedScope = normalize(accountScope)
        let key = cacheKey(for: url, accountScope: normalizedScope)
        cache.setObject(
            CachedImage(image),
            forKey: key as NSString,
            cost: DecodedImageCost.decodedBitmapByteCost(for: image)
        )
        keysByAccount[normalizedScope, default: []].insert(key)
    }

    func clear(forAccountScope accountScope: String) {
        let normalizedScope = normalize(accountScope)
        guard let keys = keysByAccount.removeValue(forKey: normalizedScope) else { return }
        for key in keys {
            cache.removeObject(forKey: key as NSString)
        }
    }

    func clearAll() {
        cache.removeAllObjects()
        keysByAccount.removeAll()
    }

    private func cacheKey(for url: URL, accountScope: String) -> String {
        "\(normalize(accountScope))|\(url.absoluteString)"
    }

    private func normalize(_ accountScope: String) -> String {
        accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum NostrReaderImageLoadState: Equatable {
    case idle
    case loading
    case loaded(UIImage)
    case failed

    static func == (lhs: NostrReaderImageLoadState, rhs: NostrReaderImageLoadState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.loading, .loading), (.failed, .failed):
            return true
        case (.loaded(let left), .loaded(let right)):
            return left === right
        default:
            return false
        }
    }
}

/// Thread-safe cancellation bag so a reader session torn down without an
/// explicit `invalidate()` still cancels every outstanding image task in
/// `nonisolated deinit`.
nonisolated private final class NostrReaderCancellationBag: Sendable {
    private let actions = Mutex<[UUID: @Sendable () -> Void]>([:])

    func register(_ action: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        actions.withLock { $0[id] = action }
        return id
    }

    func remove(_ id: UUID) {
        _ = actions.withLock { $0.removeValue(forKey: id) }
    }

    func cancelAll() {
        let pending = actions.withLock { map -> [@Sendable () -> Void] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for cancel in pending {
            cancel()
        }
    }

    deinit {
        cancelAll()
    }
}

/// Reader-lifetime session enforcing explicit user consent before any remote
/// image is downloaded or displayed, bounded concurrent on-demand loading while
/// scrolling, per-image retry, deduplication, and cancellation on exit or
/// account switch.
@MainActor
@Observable
final class NostrReaderImageSession {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {
        cancellationBag.cancelAll()
    }

    typealias ImageFetcher = @Sendable (URL) async throws -> Data
    typealias ImageDecoder = @Sendable (Data, Int, CGFloat) async -> UIImage?

    nonisolated static let maxDecodedPixelSize = 1440
    nonisolated static let maxConcurrentDownloads = 3

    let accountScope: String
    private(set) var hasConsented = false
    private(set) var statesByItemID: [String: NostrReaderImageLoadState] = [:]
    private(set) var retryGenerations: [String: Int] = [:]

    @ObservationIgnored private(set) var isActive = true
    @ObservationIgnored private var itemTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancellingItemTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var inFlightByURL: [URL: Task<UIImage, Error>] = [:]
    @ObservationIgnored nonisolated private let cancellationBag = NostrReaderCancellationBag()
    @ObservationIgnored private let limiter: CancellableLoadLimiter
    @ObservationIgnored private let cache: NostrReaderImageCache
    @ObservationIgnored private let fetchImage: ImageFetcher
    @ObservationIgnored private let decodeImage: ImageDecoder
    @ObservationIgnored private var displayScale: CGFloat

    init(
        accountScope: String,
        cache: NostrReaderImageCache? = nil,
        maxConcurrentDownloads: Int = NostrReaderImageSession.maxConcurrentDownloads,
        displayScale: CGFloat = 1,
        fetchImage: @escaping ImageFetcher = RemoteImageFetch.imageData(for:),
        decodeImage: @escaping ImageDecoder = RemoteImageDecoder.downsampledImage(from:maxPixelSize:scale:)
    ) {
        self.accountScope = accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.cache = cache ?? .shared
        self.limiter = CancellableLoadLimiter(maximumConcurrentLoads: maxConcurrentDownloads)
        self.displayScale = max(displayScale, 1)
        self.fetchImage = fetchImage
        self.decodeImage = decodeImage
    }

    func updateDisplayScale(_ scale: CGFloat) {
        displayScale = max(scale, 1)
    }

    func state(for item: NostrReaderImageItem) -> NostrReaderImageLoadState {
        statesByItemID[item.id] ?? .idle
    }

    /// Task identity for SwiftUI `.task(id:)` so each visible image loads
    /// automatically once consent is granted and retries when explicitly asked.
    func loadTaskID(for item: NostrReaderImageItem) -> String {
        "\(item.id)|\(hasConsented ? 1 : 0)|\(retryGenerations[item.id] ?? 0)"
    }

    /// Grants consent for this reader session. Visible images begin loading
    /// immediately; off-screen images load on demand as the reader scrolls.
    func grantConsent() {
        guard isActive, !hasConsented else { return }
        hasConsented = true
    }

    /// Loads `item` on demand if consent has been granted and `item` is not
    /// already loaded or loading. Does nothing before explicit consent.
    func loadIfNeeded(_ item: NostrReaderImageItem) {
        guard isActive, hasConsented else { return }
        switch state(for: item) {
        case .loaded, .loading:
            return
        case .idle, .failed:
            startLoad(for: item)
        }
    }

    /// Explicitly retries a failed image (and grants consent if invoked from
    /// an unconsented image slot).
    func retry(_ item: NostrReaderImageItem) {
        guard isActive else { return }
        hasConsented = true
        itemTasks.removeValue(forKey: item.id)?.cancel()
        retryGenerations[item.id, default: 0] += 1
        startLoad(for: item)
    }

    /// Cancels every in-flight image download and drops all late completions.
    func invalidate() {
        guard isActive else { return }
        isActive = false
        cancellationBag.cancelAll()
        for task in itemTasks.values {
            task.cancel()
            cancellingItemTasks.append(task)
        }
        itemTasks.removeAll()
        for task in inFlightByURL.values {
            task.cancel()
        }
        inFlightByURL.removeAll()
    }

    /// Awaits every active and recently cancelled image task so callers and
    /// tests can verify post-cancellation state deterministically.
    func drainInFlightTasks() async {
        let tasks = Array(itemTasks.values) + cancellingItemTasks
        cancellingItemTasks.removeAll()
        for task in tasks {
            await task.value
        }
    }

    private func startLoad(for item: NostrReaderImageItem) {
        if let cached = cache.image(for: item.url, accountScope: accountScope) {
            statesByItemID[item.id] = .loaded(cached)
            return
        }

        statesByItemID[item.id] = .loading
        let url = item.url
        let itemID = item.id

        let sharedTask: Task<UIImage, Error>
        if let existing = inFlightByURL[url] {
            sharedTask = existing
        } else {
            let limiter = self.limiter
            let fetchImage = self.fetchImage
            let decodeImage = self.decodeImage
            let displayScale = self.displayScale
            let task = Task<UIImage, Error> {
                guard let reservation = await limiter.acquire() else {
                    throw CancellationError()
                }
                do {
                    try Task.checkCancellation()
                    let data = try await fetchImage(url)
                    try Task.checkCancellation()
                    guard let image = await decodeImage(data, Self.maxDecodedPixelSize, displayScale) else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    await limiter.release(reservation)
                    return image
                } catch {
                    await limiter.release(reservation)
                    throw error
                }
            }
            let bagID = cancellationBag.register { task.cancel() }
            inFlightByURL[url] = task
            sharedTask = task
            Task { [weak self] in
                _ = await task.result
                self?.cancellationBag.remove(bagID)
            }
        }

        let itemTask = Task { [weak self] in
            guard let self else { return }
            do {
                let image = try await sharedTask.value
                guard !Task.isCancelled, self.isActive else { return }
                self.inFlightByURL.removeValue(forKey: url)
                self.itemTasks.removeValue(forKey: itemID)
                if self.cache.isBlockedByErasure {
                    self.statesByItemID[itemID] = .failed
                    return
                }
                self.cache.store(image, for: url, accountScope: self.accountScope)
                self.statesByItemID[itemID] = .loaded(image)
            } catch is CancellationError {
                self.cleanupAfterCancellation(url: url, itemID: itemID)
            } catch {
                guard !Task.isCancelled, self.isActive else { return }
                self.inFlightByURL.removeValue(forKey: url)
                self.itemTasks.removeValue(forKey: itemID)
                self.statesByItemID[itemID] = .failed
            }
        }
        let itemBagID = cancellationBag.register { itemTask.cancel() }
        itemTasks[itemID] = itemTask
        Task { [weak self] in
            await itemTask.value
            self?.cancellationBag.remove(itemBagID)
        }
    }

    private func cleanupAfterCancellation(url: URL, itemID: String) {
        itemTasks.removeValue(forKey: itemID)
        if inFlightByURL[url]?.isCancelled == true {
            inFlightByURL.removeValue(forKey: url)
        }
    }
}
