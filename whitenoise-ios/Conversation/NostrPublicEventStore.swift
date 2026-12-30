import Foundation
import MarmotKit
import Observation
import UIKit

/// Account-scoped, generation-aware resolver and memory cache for public Nostr
/// event preview cards (`note`, `nevent`, `naddr`).
///
/// MDK owns relay fetching, signature verification, deletion tracking, and
/// per-account encrypted persistence. This store coordinates first-frame cached
/// reads, deduplicated relay lookups, explicit retries, and strict cancellation
/// on account switching, runtime replacement, and app-data erasure.
@MainActor
@Observable
final class NostrPublicEventStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    typealias CachedPreviewsReader = @Sendable (String, [String]) async throws -> [PublicEventPreviewFfi]
    typealias RemotePreviewResolver = @Sendable (String, String) async throws -> PublicEventPreviewFfi

    static let maxCacheBatchSize = 16
    static let maxCachedEntries = 128

    struct Key: Hashable, Sendable {
        let accountScope: String
        let stableId: String

        init(accountScope: String, stableId: String) {
            self.accountScope = accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.stableId = stableId
        }
    }

    private(set) var states: [Key: NostrPublicEventCardState] = [:]
    @ObservationIgnored private var accessOrder: [Key] = []
    @ObservationIgnored private var inFlightTasks: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let readCachedOverride: CachedPreviewsReader?
    @ObservationIgnored private let resolveRemoteOverride: RemotePreviewResolver?

    init(
        readCached: CachedPreviewsReader? = nil,
        resolveRemote: RemotePreviewResolver? = nil
    ) {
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
    /// local cache first in batches of at most 16, then resolves missing items
    /// over relays only when `allowNetwork` is true.
    func resolveIfNeeded(
        references: [NostrPublicEventReference],
        accountRef: String,
        accountScope: String,
        runtimeGeneration: Int,
        client: MarmotClient?,
        allowNetwork: Bool = true
    ) {
        let validReferences = references.filter(\.isValid)
        guard !validReferences.isEmpty else { return }

        var pending: [NostrPublicEventReference] = []
        var queuedKeys: Set<Key> = []
        for reference in validReferences {
            let key = Key(accountScope: accountScope, stableId: reference.stableId)
            guard !queuedKeys.contains(key) else { continue }
            if let existing = states[key], existing != .loading {
                touch(key)
                continue
            }
            if inFlightTasks[key] != nil {
                continue
            }
            queuedKeys.insert(key)
            pending.append(reference)
        }
        guard !pending.isEmpty else { return }

        let storeGeneration = generation
        let cachedReader = makeCachedReader(client: client)
        let remoteResolver = makeRemoteResolver(client: client)

        guard let cachedReader else {
            for reference in pending {
                setState(.failed, for: Key(accountScope: accountScope, stableId: reference.stableId))
            }
            return
        }

        // Batch cached reads in chunks of at most 16 (MDK's contract) while
        // tracking one cancellable task per key so duplicate rows share work.
        let batches = stride(from: 0, to: pending.count, by: Self.maxCacheBatchSize).map { start in
            Array(pending[start..<min(start + Self.maxCacheBatchSize, pending.count)])
        }

        for batch in batches {
            let batchTask = Task { [weak self] in
                guard let self else { return }
                let cachedPreviews = await self.performCachedBatch(
                    references: batch,
                    accountRef: accountRef,
                    reader: cachedReader
                )
                guard !Task.isCancelled, self.generation == storeGeneration else { return }

                for (index, reference) in batch.enumerated() {
                    guard !Task.isCancelled, self.generation == storeGeneration else { return }
                    let key = Key(accountScope: accountScope, stableId: reference.stableId)
                    let cachedPreview = cachedPreviews.indices.contains(index) ? cachedPreviews[index] : nil
                    if let cachedPreview, cachedPreview.state != .missing {
                        let resolvedState = NostrPublicEventCardModel.state(from: cachedPreview)
                        self.finishResolution(key: key, newState: resolvedState, generation: storeGeneration)
                        continue
                    }

                    guard allowNetwork, let remoteResolver else {
                        self.finishResolution(key: key, newState: .unavailable, generation: storeGeneration)
                        continue
                    }

                    self.startRemoteTask(
                        reference: reference,
                        key: key,
                        accountRef: accountRef,
                        runtimeGeneration: runtimeGeneration,
                        storeGeneration: storeGeneration,
                        resolver: remoteResolver
                    )
                }
            }

            for reference in batch {
                let key = Key(accountScope: accountScope, stableId: reference.stableId)
                setState(.loading, for: key)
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
        guard reference.isValid else { return }
        let key = Key(accountScope: accountScope, stableId: reference.stableId)
        inFlightTasks.removeValue(forKey: key)?.cancel()

        guard let remoteResolver = makeRemoteResolver(client: client) else {
            if case .loaded = states[key] { return }
            setState(.failed, for: key)
            return
        }

        if case .loaded = states[key] {
            // Keep previously loaded content visible while refreshing.
        } else {
            setState(.loading, for: key)
        }

        let storeGeneration = generation
        startRemoteTask(
            reference: reference,
            key: key,
            accountRef: accountRef,
            runtimeGeneration: runtimeGeneration,
            storeGeneration: storeGeneration,
            resolver: remoteResolver
        )
    }

    func cancelAndClear(forAccountScope accountScope: String) {
        let normalized = accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        generation &+= 1
        let matchingKeys = inFlightTasks.keys.filter { $0.accountScope == normalized }
        for key in matchingKeys {
            inFlightTasks.removeValue(forKey: key)?.cancel()
        }
        states = states.filter { $0.key.accountScope != normalized }
        accessOrder.removeAll { $0.accountScope == normalized }
    }

    func clearAll() {
        generation &+= 1
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
        states.removeAll()
        accessOrder.removeAll()
    }

    // MARK: - Private Resolution Helpers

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
        resolver: @escaping RemotePreviewResolver
    ) {
        _ = runtimeGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            let nextState: NostrPublicEventCardState
            do {
                let preview = try await resolver(accountRef, reference.authoredReference)
                try Task.checkCancellation()
                nextState = NostrPublicEventCardModel.state(from: preview)
            } catch is CancellationError {
                return
            } catch {
                nextState = .failed
            }
            guard !Task.isCancelled, self.generation == storeGeneration else { return }
            self.finishResolution(key: key, newState: nextState, generation: storeGeneration)
        }
        inFlightTasks[key] = task
    }

    private func finishResolution(
        key: Key,
        newState: NostrPublicEventCardState,
        generation expectedGeneration: UInt64
    ) {
        guard generation == expectedGeneration else { return }
        inFlightTasks.removeValue(forKey: key)
        let settled = settleState(previous: states[key], refreshed: newState)
        setState(settled, for: key)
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

    private func setState(_ state: NostrPublicEventCardState, for key: Key) {
        states[key] = state
        touch(key)
        evictIfNeeded()
    }

    private func touch(_ key: Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        while states.count > Self.maxCachedEntries, let oldest = accessOrder.first {
            accessOrder.removeFirst()
            if inFlightTasks[oldest] != nil { continue }
            states.removeValue(forKey: oldest)
        }
    }
}

// MARK: - Consent-Gated Reader Image Cache & Session

/// Bounded in-memory image cache for consented Nostr reader images, isolated per
/// account scope and cleared on sign-out wipe, account erasure, or memory reset.
@MainActor
final class NostrReaderImageCache {
    static let shared = NostrReaderImageCache()

    private final class CachedImage: NSObject {
        let image: UIImage

        init(_ image: UIImage) {
            self.image = image
        }
    }

    private let cache: NSCache<NSString, CachedImage> = {
        let cache = NSCache<NSString, CachedImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private var keysByAccount: [String: Set<String>] = [:]

    func image(for url: URL, accountScope: String) -> UIImage? {
        guard !AvatarCacheErasure.isInProgress else { return nil }
        return cache.object(forKey: cacheKey(for: url, accountScope: accountScope) as NSString)?.image
    }

    func store(_ image: UIImage, for url: URL, accountScope: String) {
        guard !AvatarCacheErasure.isInProgress else { return }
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

/// Reader-lifetime session enforcing explicit user consent before any remote
/// image is downloaded or displayed, bounded concurrent on-demand loading while
/// scrolling, per-image retry, deduplication, and cancellation on exit or
/// account switch.
@MainActor
@Observable
final class NostrReaderImageSession {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    typealias ImageFetcher = @Sendable (URL) async throws -> Data
    typealias ImageDecoder = @Sendable (Data, Int, CGFloat) async -> UIImage?

    static let maxDecodedPixelSize = 1440
    static let maxConcurrentDownloads = 3

    let accountScope: String
    private(set) var hasConsented = false
    private(set) var statesByItemID: [String: NostrReaderImageLoadState] = [:]
    private(set) var retryGenerations: [String: Int] = [:]

    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var itemTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlightByURL: [URL: Task<UIImage, Error>] = [:]
    @ObservationIgnored private let limiter: CancellableLoadLimiter
    @ObservationIgnored private let cache: NostrReaderImageCache
    @ObservationIgnored private let fetchImage: ImageFetcher
    @ObservationIgnored private let decodeImage: ImageDecoder
    @ObservationIgnored private let displayScale: CGFloat

    init(
        accountScope: String,
        cache: NostrReaderImageCache = .shared,
        maxConcurrentDownloads: Int = NostrReaderImageSession.maxConcurrentDownloads,
        displayScale: CGFloat = 1,
        fetchImage: @escaping ImageFetcher = RemoteImageFetch.imageData(for:),
        decodeImage: @escaping ImageDecoder = RemoteImageDecoder.downsampledImage(from:maxPixelSize:scale:)
    ) {
        self.accountScope = accountScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.cache = cache
        self.limiter = CancellableLoadLimiter(maximumConcurrentLoads: maxConcurrentDownloads)
        self.displayScale = max(displayScale, 1)
        self.fetchImage = fetchImage
        self.decodeImage = decodeImage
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
        for task in itemTasks.values {
            task.cancel()
        }
        itemTasks.removeAll()
        for task in inFlightByURL.values {
            task.cancel()
        }
        inFlightByURL.removeAll()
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
            inFlightByURL[url] = task
            sharedTask = task
        }

        let itemTask = Task { [weak self] in
            guard let self else { return }
            do {
                let image = try await sharedTask.value
                guard !Task.isCancelled, self.isActive, !AvatarCacheErasure.isInProgress else { return }
                self.inFlightByURL.removeValue(forKey: url)
                self.itemTasks.removeValue(forKey: itemID)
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
        itemTasks[itemID] = itemTask
    }

    private func cleanupAfterCancellation(url: URL, itemID: String) {
        itemTasks.removeValue(forKey: itemID)
        if inFlightByURL[url]?.isCancelled == true {
            inFlightByURL.removeValue(forKey: url)
        }
    }
}
