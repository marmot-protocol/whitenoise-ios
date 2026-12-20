import Foundation
import Synchronization
import UIKit

@MainActor
enum LinkPreviewLoader {
    typealias PageFetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias ImageFetch = @Sendable (URL) async throws -> Data

    nonisolated static let maximumConcurrentLoads = 3
    nonisolated static let maximumHTMLBytes = LinkPreviewMetadata.maximumScannedBytes
    nonisolated static let htmlMIMETypes: Set<String> = ["text/html", "application/xhtml+xml"]
    nonisolated private static let acceptHeader = "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1"

    struct Key: Hashable, Sendable {
        let accountID: String
        let url: URL

        var cacheKey: String { "\(accountID)|\(url.absoluteString)" }

        func image(_ url: URL) -> Key {
            Key(accountID: accountID, url: url)
        }
    }

    nonisolated private static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    nonisolated private static let retryInterval: TimeInterval = 15 * 60
    nonisolated private static let disk = RemoteAvatarDiskCache(
        directoryName: "LinkPreviews",
        maximumBytes: 25 * 1024 * 1024,
        maximumEntryBytes: 3 * 1024 * 1024,
        maximumEntries: 1_000
    )

    /// Thread-safe waiter set so `withTaskCancellationHandler.onCancel` removes
    /// a cancelled waiter and cancels the underlying task synchronously without
    /// waiting for a MainActor hop that could race a limiter permit release.
    nonisolated private final class WaiterState: Sendable {
        private struct State {
            var waiters: Set<UUID>
            var cancelled: Bool
        }

        private let state: Mutex<State>

        init(initialWaiter: UUID) {
            state = Mutex(State(waiters: [initialWaiter], cancelled: false))
        }

        func addWaiter(_ id: UUID) -> Bool {
            state.withLock {
                guard !$0.cancelled else { return false }
                $0.waiters.insert(id)
                return true
            }
        }

        /// Removes `id` and returns `true` when this call removed the last live
        /// waiter (transitioning the load to cancelled).
        func removeWaiter(_ id: UUID) -> Bool {
            state.withLock {
                guard $0.waiters.remove(id) != nil else { return false }
                guard $0.waiters.isEmpty else { return false }
                $0.cancelled = true
                return true
            }
        }

        func cancelAll() {
            state.withLock {
                $0.waiters.removeAll()
                $0.cancelled = true
            }
        }

        var hasActiveWaiters: Bool {
            state.withLock { !$0.cancelled && !$0.waiters.isEmpty }
        }
    }

    private struct InFlightLoad<Value: Sendable> {
        let id: UUID
        let task: Task<Value, Error>
        let waiters: WaiterState
    }

    nonisolated private static let loadLimiter = CancellableLoadLimiter(
        maximumConcurrentLoads: maximumConcurrentLoads
    )

    /// Metadata and thumbnails share cancellation and eviction rules. A failed
    /// request is remembered only in memory, and never after cancellation.
    @MainActor
    private final class Cache<Value: Sendable> {
        private final class Cached: NSObject {
            let result: Result<Value, Error>
            let expires: Date

            init(_ result: Result<Value, Error>, expires: Date) {
                self.result = result
                self.expires = expires
            }
        }

        private let memory = NSCache<NSString, Cached>()
        private var flights: [String: InFlightLoad<Value>] = [:]

        init(costLimit: Int = 0) {
            memory.countLimit = 300
            memory.totalCostLimit = costLimit
        }

        func cached(_ key: String, now: Date) -> Result<Value, Error>? {
            guard !AvatarCacheErasure.isInProgress,
                  let hit = memory.object(forKey: key as NSString), hit.expires > now else { return nil }
            return hit.result
        }

        func load(
            _ key: String,
            now: Date,
            cost: @escaping (Value) -> Int = { _ in 0 },
            work: @escaping @Sendable () async throws -> PreviewRecord<Value>
        ) async throws -> Value {
            try checkLoadAllowed()
            if let hit = cached(key, now: now) { return try hit.get() }
            let waiterID = UUID()
            let load: InFlightLoad<Value>
            if let existing = flights[key], existing.waiters.addWaiter(waiterID) {
                load = existing
            } else {
                let id = UUID()
                let waiters = WaiterState(initialWaiter: waiterID)
                let task = Task {
                    do {
                        guard waiters.hasActiveWaiters else { throw CancellationError() }
                        let record = try await work()
                        try checkLoadAllowed()
                        guard flights[key]?.id == id else { throw CancellationError() }
                        let hit = Cached(.success(record.value), expires: record.expires)
                        memory.setObject(hit, forKey: key as NSString, cost: cost(record.value))
                        return record.value
                    } catch {
                        // Only remember unusable responses. DNS and connection
                        // failures say nothing about whether a preview exists.
                        let code = (error as? URLError)?.code
                        let unusable = error is PinnedHTTPSFetcher.FetchError
                            || code == .cannotDecodeContentData || code == .dataLengthExceedsMaximum
                        if unusable, !Task.isCancelled,
                           !AvatarCacheErasure.isInProgress, flights[key]?.id == id {
                            let failure = Cached(.failure(error), expires: now.addingTimeInterval(retryInterval))
                            memory.setObject(failure, forKey: key as NSString)
                        }
                        throw error
                    }
                }
                load = InFlightLoad(id: id, task: task, waiters: waiters)
                flights[key] = load
            }

            defer {
                if load.waiters.removeWaiter(waiterID) { load.task.cancel() }
                if !load.waiters.hasActiveWaiters, flights[key]?.id == load.id {
                    flights.removeValue(forKey: key)
                }
            }
            return try await withTaskCancellationHandler {
                let value = try await load.task.value
                try checkLoadAllowed()
                return value
            } onCancel: {
                if load.waiters.removeWaiter(waiterID) { load.task.cancel() }
            }
        }

        func clear() {
            memory.removeAllObjects()
            for load in flights.values {
                load.waiters.cancelAll()
                load.task.cancel()
            }
            flights.removeAll()
        }
    }

    private static let metadataCache = Cache<LinkPreviewMetadata?>()
    private static let imageCache = Cache<UIImage>(costLimit: 20 * 1024 * 1024)

    static func cachedMetadata(for key: Key) -> LinkPreviewMetadata? {
        try? metadataCache.cached(key.cacheKey, now: Date())?.get()
    }

    static func cachedImage(for key: Key) -> UIImage? {
        try? imageCache.cached(key.cacheKey, now: Date())?.get()
    }

    static func metadata(
        for key: Key,
        now: Date = Date(),
        fetch: @escaping PageFetch = fetchHTML(for:),
        limiter: CancellableLoadLimiter? = nil
    ) async throws -> LinkPreviewMetadata? {
        let name = "page|" + key.cacheKey
        return try await metadataCache.load(key.cacheKey, now: now) {
            if let record = await disk.preview(LinkPreviewMetadata.self, key: name, now: now) {
                return PreviewRecord(value: record.value, expires: record.expires)
            }
            let fetched = try await withLimiter(limiter ?? loadLimiter) {
                try await fetchMetadata(for: key.url, fetch: fetch)
            }
            guard let metadata = fetched else {
                return PreviewRecord(value: nil, expires: now.addingTimeInterval(retryInterval))
            }
            let expires = now.addingTimeInterval(lifetime)
            await disk.storePreview(PreviewRecord(value: metadata, expires: expires), key: name, now: now)
            return PreviewRecord(value: metadata, expires: expires)
        }
    }

    static func image(
        for key: Key,
        now: Date = Date(),
        fetch: @escaping ImageFetch = RemoteImageFetch.imageData(for:)
    ) async throws -> UIImage {
        let name = "image|" + key.cacheKey
        return try await imageCache.load(
            key.cacheKey, now: now, cost: DecodedImageCost.decodedBitmapByteCost
        ) {
            // One thumbnail covers the 256 pt card at 3x, independent of layout.
            if let record = await disk.preview(Data.self, key: name, now: now),
               let image = await RemoteImageDecoder.downsampledImage(from: record.value, maxPixelSize: 768, scale: 1) {
                return PreviewRecord(value: image, expires: record.expires)
            }
            let image = try await withLimiter(loadLimiter) {
                let bytes = try await fetch(key.url)
                try Task.checkCancellation()
                guard let image = await RemoteImageDecoder.downsampledImage(from: bytes, maxPixelSize: 768, scale: 1)
                else { throw URLError(.cannotDecodeContentData) }
                return image
            }
            let expires = now.addingTimeInterval(lifetime)
            await disk.storeThumbnail(image, key: name, expires: expires, now: now)
            return PreviewRecord(value: image, expires: expires)
        }
    }

    static func clearMemory() {
        metadataCache.clear()
        imageCache.clear()
    }

    static func eraseCaches() async -> Bool {
        clearMemory()
        return await disk.removeAll()
    }

    nonisolated static func fetchHTML(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await PinnedHTTPSFetcher.fetch(request, maximumResponseBytes: maximumHTMLBytes)
    }

    @concurrent
    nonisolated static func fetchMetadata(
        for url: URL,
        fetch: PageFetch = fetchHTML(for:)
    ) async throws -> LinkPreviewMetadata? {
        guard let validated = ContentSanitizer.imageURL(url.absoluteString) else { return nil }
        let request = RemoteImageFetch.request(for: validated, accept: acceptHeader)
        let (data, response) = try await fetch(request)
        guard let mimeType = response.mimeType?.lowercased(), htmlMIMETypes.contains(mimeType) else { return nil }
        return LinkPreviewMetadata.parse(html: data, baseURL: response.url ?? validated)
    }

    nonisolated private static func withLimiter<Value: Sendable>(
        _ limiter: CancellableLoadLimiter,
        work: @Sendable () async throws -> Value
    ) async throws -> Value {
        guard let reservation = await limiter.acquire() else {
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
            let value = try await work()
            await limiter.release(reservation)
            return value
        } catch {
            await limiter.release(reservation)
            throw error
        }
    }

    private static func checkLoadAllowed() throws {
        try Task.checkCancellation()
        guard !AvatarCacheErasure.isInProgress else { throw CancellationError() }
    }
}

// Reads touch the file's modification date for LRU. The original expiry must
// survive both those touches and promotion back into memory.
nonisolated private struct PreviewRecord<Value: Sendable>: Sendable {
    let value: Value
    let expires: Date
}

extension PreviewRecord: Codable where Value: Codable {}

private extension RemoteAvatarDiskCache {
    func preview<Value: Codable & Sendable>(_ type: Value.Type, key: String, now: Date) -> PreviewRecord<Value>? {
        guard !Task.isCancelled, let bytes = data(forKey: key, now: now),
              let record = try? PropertyListDecoder().decode(PreviewRecord<Value>.self, from: bytes),
              record.expires > now else { return nil }
        return record
    }

    func storeThumbnail(_ image: UIImage, key: String, expires: Date, now: Date) {
        guard !Task.isCancelled, let cgImage = image.cgImage else { return }
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
        guard let bytes = opaque ? image.jpegData(compressionQuality: 0.82) : image.pngData() else { return }
        storePreview(PreviewRecord(value: bytes, expires: expires), key: key, now: now)
    }

    func storePreview<Value: Codable & Sendable>(_ record: PreviewRecord<Value>, key: String, now: Date) {
        // Check cancellation on the disk actor so a write cannot race past
        // removeAll() even if a network request ignored cancellation.
        guard !Task.isCancelled, let bytes = try? PropertyListEncoder().encode(record) else { return }
        store(bytes, forKey: key, now: now)
    }
}
