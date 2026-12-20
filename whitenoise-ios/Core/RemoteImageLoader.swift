import CryptoKit
import Foundation
import ImageIO
import MarmotKit
import OSLog
import UIKit
import UniformTypeIdentifiers

actor CancellableLoadLimiter {
    private struct Waiter {
        let id: UUID
        let priority: Int
        let sequence: UInt64
    }

    private let maximumConcurrentLoads: Int
    private var reservations: Set<UUID> = []
    private var waiterOrder: [Waiter] = []
    private var waiters: [UUID: CheckedContinuation<UUID?, Never>] = [:]
    private var nextSequence: UInt64 = 0

    init(maximumConcurrentLoads: Int) {
        self.maximumConcurrentLoads = max(1, maximumConcurrentLoads)
    }

    func acquire(priority: Int = 0) async -> UUID? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if reservations.count < maximumConcurrentLoads {
                    let reservation = UUID()
                    reservations.insert(reservation)
                    continuation.resume(returning: reservation)
                } else {
                    waiterOrder.append(Waiter(
                        id: waiterID,
                        priority: priority,
                        sequence: nextSequence
                    ))
                    nextSequence &+= 1
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    func release(_ reservation: UUID) {
        guard reservations.remove(reservation) != nil else { return }
        resumeNextWaiter()
    }

    func snapshot() -> (active: Int, waiting: Int) {
        (reservations.count, waiters.count)
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let continuation = waiters.removeValue(forKey: waiterID) else { return }
        waiterOrder.removeAll { $0.id == waiterID }
        continuation.resume(returning: nil)
    }

    private func resumeNextWaiter() {
        while let index = waiterOrder.indices.max(by: { lhs, rhs in
            let left = waiterOrder[lhs]
            let right = waiterOrder[rhs]
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            return left.sequence > right.sequence
        }) {
            let waiter = waiterOrder.remove(at: index)
            guard let continuation = waiters.removeValue(forKey: waiter.id) else { continue }
            let reservation = UUID()
            reservations.insert(reservation)
            continuation.resume(returning: reservation)
            return
        }
    }
}

nonisolated enum RemoteImageFetch {
    static let maximumImageBytes = 2 * 1024 * 1024
    /// Byte cap for non-image responses (e.g. the DuckDuckGo image-search
    /// JSON/HTML fetched via `data(for:)`). Mirrors `maximumImageBytes` so a
    /// hostile/oversized search response cannot be buffered unbounded into
    /// memory. Larger than `maximumImageBytes` because a search payload can
    /// legitimately exceed a single thumbnail's size.
    static let maximumResponseBytes = 8 * 1024 * 1024
    /// Only formats `RemoteImageDecoder` accepts (APNG decodes as PNG), so a
    /// server never negotiates one the app then refuses.
    static let remoteImageAcceptHeader = [
        "image/webp",
        "image/apng",
        "image/png",
        "image/jpeg",
        "image/gif",
        "image/heic",
        "image/heif",
        "*/*;q=0.8",
    ].joined(separator: ",")

    static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        // The pinned transport receives whole network chunks and rejects the
        // response as soon as headers plus body exceed the configured cap.
        return try await download(request, maximumResponseBytes: maximumResponseBytes)
    }

    static func imageData(for url: URL) async throws -> Data {
        try await imageData(for: url, maximumBytes: maximumImageBytes)
    }

    static func imageData(for url: URL, maximumBytes: Int) async throws -> Data {
        // Self-enforcing chokepoint: re-validate at the egress instead of
        // trusting every caller to have pre-sanitized. The redirect guard only
        // re-checks hops after the first; the first hop must pass the same
        // allowlist.
        guard let validated = ContentSanitizer.imageURL(url.absoluteString) else {
            throw PinnedHTTPSFetcher.FetchError.invalidRequest
        }
        let request = request(
            for: validated,
            accept: remoteImageAcceptHeader
        )
        let (data, _) = try await download(request, maximumResponseBytes: maximumBytes)
        return data
    }

    private static func download(
        _ request: URLRequest,
        maximumResponseBytes cap: Int
    ) async throws -> (Data, URLResponse) {
        // Resolve exactly once and connect to that validated numeric address.
        // Keeping the original host only for HTTP Host and TLS SNI closes the
        // DNS-rebinding gap between a preflight lookup and URLSession's lookup.
        try await PinnedHTTPSFetcher.fetch(request, maximumResponseBytes: cap)
    }

    static func request(for url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        return request
    }

}

nonisolated enum RemoteImageDecoder {
    /// The formats a peer's image may decode as. ImageIO reads many more (TIFF,
    /// RAW, PSD, OpenEXR, JPEG 2000, ICNS and others); keeping sender bytes away
    /// from those codecs narrows what an image shown without a tap can reach.
    private static let allowedRemoteImageTypes = AllowedImageFormat.allowedTypeIdentifiers

    /// The largest first frame a peer's image may declare, read from its header
    /// before ImageIO decodes any pixels. Leaves room for camera originals and
    /// panoramas while refusing decompression bombs.
    static let maxRemoteImagePixels = 100_000_000

    static func isAllowedRemoteImageType(_ typeIdentifier: CFString?) -> Bool {
        AllowedImageFormat.isAllowedTypeIdentifier(typeIdentifier)
    }

    /// Resolves the expected automatic image `UTType` from MDK's verified kind
    /// when available, falling back to local magic-byte sniffing for avatars,
    /// link previews, and unverified/unknown inputs.
    static func expectedAutomaticImageType(
        for data: Data,
        verifiedKind: AttachmentKindFfi? = nil
    ) -> UTType? {
        if let verifiedKind, verifiedKind != .unknown {
            return verifiedKind.allowedAutomaticImageType
        }
        return AllowedImageFormat.sniff(data)
    }

    /// Whether a peer's image may be thumbnailed: an allowed format whose
    /// header declares a size within the pixel budget.
    static func isAllowedRemoteImage(_ source: CGImageSource, type: CFString?) -> Bool {
        guard isAllowedRemoteImageType(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0
        else { return false }
        return width <= maxRemoteImagePixels / height
    }

    static func decodedDownsampledImage(
        from data: Data,
        maxPixelSize: Int,
        scale: CGFloat,
        verifiedKind: AttachmentKindFfi? = nil
    ) -> UIImage? {
        guard let expectedType = expectedAutomaticImageType(for: data, verifiedKind: verifiedKind),
              let source = CGImageSourceCreateWithData(
                  data as CFData,
                  AllowedImageFormat.sourceOptions(hint: expectedType) as CFDictionary
              )
        else { return nil }
        let detected = CGImageSourceGetType(source)
        guard AllowedImageFormat.matches(detectedType: detected, expected: expectedType),
              isAllowedRemoteImage(source, type: detected)
        else { return nil }
        return downsampledImage(of: source, maxPixelSize: maxPixelSize, scale: scale)
    }

    static func downsampledImage(
        of source: CGImageSource,
        maxPixelSize: Int,
        scale: CGFloat,
        shouldCacheImmediately: Bool = true
    ) -> UIImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: shouldCacheImmediately,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1),
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: max(scale, 1), orientation: .up)
    }

    static func downsampledImage(from data: Data, maxPixelSize: Int, scale: CGFloat) async -> UIImage? {
        await Task.detached(priority: .utility) { () -> UIImage? in
            Self.decodedDownsampledImage(from: data, maxPixelSize: maxPixelSize, scale: scale)
        }.value
    }
}

nonisolated enum DecodedImageCost {
    static func decodedBitmapByteCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            let cost = cgImage.bytesPerRow.multipliedReportingOverflow(by: cgImage.height)
            return cost.overflow ? Int.max : max(1, cost.partialValue)
        }
        let pixelWidth = max(1, Int(ceil(image.size.width * image.scale)))
        let pixelHeight = max(1, Int(ceil(image.size.height * image.scale)))
        let pixels = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        guard !pixels.overflow else { return Int.max }
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
        return bytes.overflow ? Int.max : max(1, bytes.partialValue)
    }
}

actor RemoteAvatarDiskCache {
    static let shared = RemoteAvatarDiskCache()
    static let groupShared = RemoteAvatarDiskCache(
        directoryName: "GroupAvatars",
        maximumBytes: 75 * 1024 * 1024,
        maximumEntryBytes: 10 * 1024 * 1024,
        maximumAge: 30 * 24 * 60 * 60
    )
    static let groupThumbnailShared = RemoteAvatarDiskCache(
        directoryName: "GroupAvatarThumbnails",
        maximumBytes: 50 * 1024 * 1024,
        maximumEntryBytes: 2 * 1024 * 1024,
        maximumAge: 30 * 24 * 60 * 60
    )

    private let directoryURL: URL
    private let maximumBytes: Int
    private let maximumEntryBytes: Int
    private let maximumEntries: Int
    private let maximumAge: TimeInterval

    init(
        directoryURL: URL? = nil,
        directoryName: String = "ProfileAvatars",
        maximumBytes: Int = 50 * 1024 * 1024,
        maximumEntryBytes: Int = RemoteImageFetch.maximumImageBytes,
        maximumEntries: Int = .max,
        maximumAge: TimeInterval = 7 * 24 * 60 * 60
    ) {
        let cacheRoot = directoryURL
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directoryURL = cacheRoot.appendingPathComponent(directoryName, isDirectory: true)
        self.maximumBytes = maximumBytes
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumEntries = maximumEntries
        self.maximumAge = maximumAge
    }

    func data(for url: URL, now: Date = Date()) -> Data? {
        data(forKey: url.absoluteString, now: now)
    }

    func data(forKey key: String, now: Date = Date()) -> Data? {
        guard prepareDirectory() else { return nil }
        let fileURL = cachedFileURL(forKey: key)
        do {
            let values = try fileURL.resourceValues(forKeys: [
                .contentModificationDateKey,
                .fileSizeKey,
                .isRegularFileKey,
            ])
            guard values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= maximumEntryBytes
            else {
                try? FileManager.default.removeItem(at: fileURL)
                return nil
            }
            if let modifiedAt = values.contentModificationDate,
               now.timeIntervalSince(modifiedAt) > maximumAge {
                try? FileManager.default.removeItem(at: fileURL)
                return nil
            }
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            guard !data.isEmpty, data.count <= maximumEntryBytes else {
                try? FileManager.default.removeItem(at: fileURL)
                return nil
            }
            // The modification date doubles as a bounded least-recently-used
            // signal. Touch only after a complete, size-checked read.
            try? FileManager.default.setAttributes(
                [.modificationDate: now],
                ofItemAtPath: fileURL.path
            )
            return data
        } catch {
            return nil
        }
    }

    func store(_ data: Data, for url: URL, now: Date = Date()) {
        store(data, forKey: url.absoluteString, now: now)
    }

    func store(_ data: Data, forKey key: String, now: Date = Date()) {
        guard !data.isEmpty,
              data.count <= maximumEntryBytes,
              prepareDirectory()
        else { return }

        let fileURL = cachedFileURL(forKey: key)
        do {
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            try FileManager.default.setAttributes(
                [.modificationDate: now],
                ofItemAtPath: fileURL.path
            )
            pruneIfNeeded()
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    @discardableResult
    func removeAll() -> Bool {
        do {
            try FileManager.default.removeItem(at: directoryURL)
            return true
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            return true
        } catch {
            return false
        }
    }

    private func prepareDirectory() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDirectoryURL = directoryURL
            try? mutableDirectoryURL.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private func cachedFileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent(name, isDirectory: false)
    }

    private func pruneIfNeeded() {
        let keys: Set<URLResourceKey> = [
            .contentModificationDateKey,
            .fileSizeKey,
            .isRegularFileKey,
        ]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, modifiedAt: Date, size: Int)] = []
        var totalBytes = 0
        for file in files {
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0
            else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            totalBytes += size
            entries.append((
                url: file,
                modifiedAt: values.contentModificationDate ?? .distantPast,
                size: size
            ))
        }

        var count = entries.count
        guard totalBytes > maximumBytes || count > maximumEntries else { return }
        for entry in entries.sorted(by: { $0.modifiedAt < $1.modifiedAt }) {
            try? FileManager.default.removeItem(at: entry.url)
            totalBytes -= entry.size
            count -= 1
            if totalBytes <= maximumBytes, count <= maximumEntries { break }
        }
    }
}

@MainActor
enum RemoteAvatarImageLoader {
    private final class CachedImage: NSObject {
        let image: UIImage

        init(image: UIImage) {
            self.image = image
        }
    }

    private final class CachedFailure: NSObject {
        let error: Error
        let expiresAt: Date

        init(error: Error, expiresAt: Date) {
            self.error = error
            self.expiresAt = expiresAt
        }

        func isExpired(now: Date) -> Bool {
            now >= expiresAt
        }
    }

    /// Short negative-cache window: long enough to dampen layout/scroll retry
    /// storms, short enough that a transiently broken avatar can recover soon.
    private static let failureCacheTTL: TimeInterval = 60
    /// Bound peer-controlled bad URL churn independently from decoded-image cost.
    private static let failureCacheCountLimit = 500

    private static let cache: NSCache<NSString, CachedImage> = {
        let cache = NSCache<NSString, CachedImage>()
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    private static let failureCache: NSCache<NSString, CachedFailure> = {
        let cache = NSCache<NSString, CachedFailure>()
        cache.countLimit = failureCacheCountLimit
        return cache
    }()

    private static var inFlightTasks: [String: Task<Data, Error>] = [:]
    private static var inFlightImageTasks: [String: Task<UIImage, Error>] = [:]
    private static var blockedAccountsByViewer: [String: Set<String>] = [:]
    private static var cacheDrainTask: Task<Void, Never>?
    private static var cacheGeneration: UInt64 = 0
    private static let cacheLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "avatar-cache"
    )

    static func updateBlockedAccounts(_ blockedIds: Set<String>, forAccount viewerAccountRef: String) {
        let viewerKey = viewerAccountRef.lowercased()
        let normalized = Set(blockedIds.map { $0.lowercased() })
        let previous = blockedAccountsByViewer[viewerKey] ?? []
        blockedAccountsByViewer[viewerKey] = normalized
        if !normalized.subtracting(previous).isEmpty {
            cache.removeAllObjects()
        }
    }

    static func clearBlockedAccounts() {
        blockedAccountsByViewer.removeAll()
    }

    static func isBlocked(profileAccountIdHex: String?, forAccount viewerAccountRef: String?) -> Bool {
        guard let viewer = viewerAccountRef?.lowercased(), !viewer.isEmpty,
              let profile = profileAccountIdHex?.lowercased(), !profile.isEmpty,
              let blocked = blockedAccountsByViewer[viewer]
        else { return false }
        return blocked.contains(profile)
    }

    private static func mayUseSharedDiskCache(
        viewerAccountRef: String?,
        profileAccountIdHex: String?
    ) -> Bool {
        guard let viewer = viewerAccountRef?.lowercased(), !viewer.isEmpty,
              let profile = profileAccountIdHex?.lowercased(), !profile.isEmpty,
              profile != viewer
        else { return true }
        guard let blocked = blockedAccountsByViewer[viewer] else { return false }
        return !blocked.contains(profile)
    }

    /// `now` dates the 60-second failure cache; the default is the wall clock.
    static func image(
        for url: URL,
        maxPixelSize: Int,
        scale: CGFloat,
        viewerAccountRef: String? = nil,
        profileAccountIdHex: String? = nil,
        fetch: @escaping @Sendable (URL) async throws -> Data = RemoteImageFetch.imageData,
        now: () -> Date = Date.init
    ) async throws -> UIImage {
        try checkCacheWorkAllowed()
        if isBlocked(profileAccountIdHex: profileAccountIdHex, forAccount: viewerAccountRef) {
            throw MarmotKitError.HeldForBlockedAccount
        }
        let generation = cacheGeneration
        let targetPixelSize = max(maxPixelSize, 1)
        let key = cacheKey(
            for: url,
            maxPixelSize: targetPixelSize,
            viewerAccountRef: viewerAccountRef,
            profileAccountIdHex: profileAccountIdHex
        )
        let failureKey = failureCacheKey(
            for: url,
            viewerAccountRef: viewerAccountRef,
            profileAccountIdHex: profileAccountIdHex
        )
        let failureKeyString = failureKey as String
        if let cached = cache.object(forKey: key)?.image {
            return cached
        }

        if let cachedFailure = cachedFailureError(for: failureKey, now: now()) {
            throw cachedFailure
        }

        let imageTaskKey = key as String
        if let task = inFlightImageTasks[imageTaskKey] {
            return try await task.value
        }

        let allowDiskCache = mayUseSharedDiskCache(
            viewerAccountRef: viewerAccountRef,
            profileAccountIdHex: profileAccountIdHex
        )
        let task = Task { @MainActor in
            let data = try await cachedImageData(
                for: url,
                keyString: failureKeyString,
                allowDiskCache: allowDiskCache,
                fetch: fetch
            )
            guard let image = await RemoteImageDecoder.downsampledImage(
                from: data,
                maxPixelSize: targetPixelSize,
                scale: scale
            ) else { throw URLError(.cannotDecodeContentData) }
            return image
        }
        inFlightImageTasks[imageTaskKey] = task
        defer { if generation == cacheGeneration { inFlightImageTasks[imageTaskKey] = nil } }
        do {
            let image = try await task.value
            try checkCacheWorkAllowed()
            guard !task.isCancelled else { throw CancellationError() }
            if isBlocked(profileAccountIdHex: profileAccountIdHex, forAccount: viewerAccountRef) {
                throw MarmotKitError.HeldForBlockedAccount
            }

            failureCache.removeObject(forKey: failureKey)
            cache.setObject(
                CachedImage(image: image),
                forKey: key,
                cost: DecodedImageCost.decodedBitmapByteCost(for: image)
            )
            return image
        } catch {
            if !task.isCancelled { cacheFailure(error, for: failureKey, now: now()) }
            throw error
        }
    }

    private static func cachedImageData(
        for url: URL,
        keyString: String,
        allowDiskCache: Bool,
        fetch: @escaping @Sendable (URL) async throws -> Data
    ) async throws -> Data {
        try checkCacheWorkAllowed()
        if allowDiskCache, let cached = await RemoteAvatarDiskCache.shared.data(for: url) {
            try checkCacheWorkAllowed()
            cacheLog.debug("disk_hit bytes=\(cached.count, privacy: .public)")
            return cached
        }

        let startedAt = ContinuousClock.now
        let data = try await imageData(for: url, keyString: keyString, fetch: fetch)
        try checkCacheWorkAllowed()
        if allowDiskCache {
            await RemoteAvatarDiskCache.shared.store(data, for: url)
        }
        cacheLog.debug(
            "network_fetch bytes=\(data.count, privacy: .public) duration_ms=\(elapsedMilliseconds(since: startedAt), format: .fixed(precision: 0), privacy: .public)"
        )
        return data
    }

    private static func imageData(
        for url: URL,
        keyString: String,
        fetch: @escaping @Sendable (URL) async throws -> Data
    ) async throws -> Data {
        try checkCacheWorkAllowed()
        let generation = cacheGeneration
        if let inFlightTask = inFlightTasks[keyString] {
            // A just-completed task may still be present until its owner resumes
            // and clears the slot; reusing that result is safe and still avoids
            // a redundant fetch for simultaneous rows.
            return try await inFlightTask.value
        }

        let task = Task {
            try await fetch(url)
        }
        inFlightTasks[keyString] = task
        defer { if generation == cacheGeneration { inFlightTasks[keyString] = nil } }
        return try await task.value
    }

    private static func cachedFailureError(for key: NSString, now: Date) -> Error? {
        guard let cachedFailure = failureCache.object(forKey: key) else { return nil }
        if cachedFailure.isExpired(now: now) {
            failureCache.removeObject(forKey: key)
            return nil
        }
        return cachedFailure.error
    }

    private static func cacheFailure(_ error: Error, for key: NSString, now: Date) {
        guard cacheDrainTask == nil, !AvatarCacheErasure.isInProgress else { return }
        guard shouldCacheFailure(error) else { return }
        failureCache.setObject(
            CachedFailure(error: error, expiresAt: now.addingTimeInterval(failureCacheTTL)),
            forKey: key
        )
    }

    private static func shouldCacheFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if case MarmotKitError.HeldForBlockedAccount = error { return false }
        if (error as? URLError)?.code == .cancelled { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return false }
        return true
    }

    private static func scopePrefix(viewerAccountRef: String?, profileAccountIdHex: String?) -> String {
        guard viewerAccountRef != nil || profileAccountIdHex != nil else { return "" }
        return "\(viewerAccountRef?.lowercased() ?? "")|\(profileAccountIdHex?.lowercased() ?? "")|"
    }

    private static func cacheKey(
        for url: URL,
        maxPixelSize: Int,
        viewerAccountRef: String? = nil,
        profileAccountIdHex: String? = nil
    ) -> NSString {
        "\(scopePrefix(viewerAccountRef: viewerAccountRef, profileAccountIdHex: profileAccountIdHex))\(url.absoluteString):\(maxPixelSize)" as NSString
    }

    private static func failureCacheKey(
        for url: URL,
        viewerAccountRef: String? = nil,
        profileAccountIdHex: String? = nil
    ) -> NSString {
        "\(scopePrefix(viewerAccountRef: viewerAccountRef, profileAccountIdHex: profileAccountIdHex))\(url.absoluteString)" as NSString
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now).components
        return Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
    }

    static func clearCachesAndDrain() async {
        if let cacheDrainTask { await cacheDrainTask.value; return }
        let dataTasks = Array(inFlightTasks.values)
        let imageTasks = Array(inFlightImageTasks.values)
        clearBlockedAccounts()
        clearCaches()
        let drain = Task { @MainActor in
            for task in dataTasks { _ = await task.result }
            for task in imageTasks { _ = await task.result }
            clearBlockedAccounts()
            clearCaches()
            cacheDrainTask = nil
        }
        cacheDrainTask = drain
        await drain.value
    }

    private static func checkCacheWorkAllowed() throws {
        try Task.checkCancellation()
        guard cacheDrainTask == nil, !AvatarCacheErasure.isInProgress else { throw CancellationError() }
    }

    static func clearCaches() {
        cacheGeneration &+= 1
        cache.removeAllObjects()
        failureCache.removeAllObjects()
        inFlightTasks.values.forEach { $0.cancel() }
        inFlightTasks.removeAll()
        inFlightImageTasks.values.forEach { $0.cancel() }
        inFlightImageTasks.removeAll()
    }

    static func cachedImage(
        for url: URL,
        maxPixelSize: Int,
        viewerAccountRef: String? = nil,
        profileAccountIdHex: String? = nil
    ) -> UIImage? {
        if isBlocked(profileAccountIdHex: profileAccountIdHex, forAccount: viewerAccountRef) {
            return nil
        }
        return cache.object(forKey: cacheKey(
            for: url,
            maxPixelSize: max(maxPixelSize, 1),
            viewerAccountRef: viewerAccountRef,
            profileAccountIdHex: profileAccountIdHex
        ))?.image
    }
}
