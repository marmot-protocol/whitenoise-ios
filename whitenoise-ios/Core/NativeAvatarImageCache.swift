import Foundation
import UIKit

/// A bounded pixel handoff between visible views, never a second avatar source or disk cache.
@MainActor
final class NativeAvatarImageCache {
    static let shared = NativeAvatarImageCache(
        clearsOnMemoryPressure: true,
        allowsLoading: { !AvatarCacheErasure.isInProgress }
    )
    nonisolated static let thumbnailPixelSize = 384

    nonisolated static func viewerPixelSize(for size: CGFloat, displayScale: CGFloat) -> Int {
        max(thumbnailPixelSize, Int((size * max(displayScale, 1)).rounded(.up)))
    }

    private struct Key: Hashable {
        let account: String
        let generation: Int
        let reference: String
        let revision: UInt64
        let maxPixelSize: Int
    }

    // A manual reveal can outlive automatic permission for the same pixels.
    // Only share pending reads when the owner's permission checks also match.
    private struct InFlightKey: Hashable {
        let image: Key
        let ownerAccountIdHex: String?
        let isManuallyRevealed: Bool
    }

    private var images: [Key: UIImage] = [:]
    private var recency: [Key] = []
    private let inFlight = ImageLoadPool<InFlightKey, NativeAvatarBubble.LoadResult>()
    private var erasureGeneration: UInt64 = 0
    private let capacity: Int
    let allowsLoading: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    init(
        capacity: Int = 64,
        clearsOnMemoryPressure: Bool = false,
        notificationCenter: NotificationCenter = .default,
        allowsLoading: @escaping @MainActor () -> Bool = { true }
    ) {
        self.allowsLoading = allowsLoading
        self.capacity = max(1, capacity)
        self.notificationCenter = notificationCenter
        if clearsOnMemoryPressure {
            let names: [Notification.Name] = [
                UIApplication.didEnterBackgroundNotification,
                UIApplication.didReceiveMemoryWarningNotification,
            ]
            observers = names.map { name in
                notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.evictCachedImages()
                    }
                }
            }
        }
    }

    nonisolated deinit {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
    }

    func image(account: String, generation: Int, reference: String, revision: UInt64,
               maxPixelSize: Int = thumbnailPixelSize) -> UIImage? {
        let key = Key(account: account, generation: generation, reference: reference, revision: revision,
                      maxPixelSize: maxPixelSize)
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    func insert(_ image: UIImage, account: String, generation: Int, reference: String, revision: UInt64,
                maxPixelSize: Int = thumbnailPixelSize) {
        guard allowsLoading() else { return }
        let key = Key(account: account, generation: generation, reference: reference, revision: revision,
                      maxPixelSize: maxPixelSize)
        images[key] = image
        touch(key)
        while recency.count > capacity { images.removeValue(forKey: recency.removeFirst()) }
    }

    func load(
        account: String,
        generation: Int,
        reference: String,
        revision: UInt64,
        maxPixelSize: Int = thumbnailPixelSize,
        ownerAccountIdHex: String? = nil,
        isManuallyRevealed: Bool = false,
        isCurrent: () -> Bool,
        operation: @escaping @MainActor () async throws -> NativeAvatarBubble.LoadResult?
    ) async throws -> NativeAvatarBubble.LoadResult? {
        guard !Task.isCancelled, allowsLoading(), isCurrent() else { return nil }
        let capturedErasureGeneration = erasureGeneration
        let key = Key(
            account: account,
            generation: generation,
            reference: reference,
            revision: revision,
            maxPixelSize: maxPixelSize
        )
        if let cached = images[key] {
            touch(key)
            return NativeAvatarBubble.LoadResult(reference: reference, revision: revision, image: cached)
        }
        let readKey = InFlightKey(image: key, ownerAccountIdHex: ownerAccountIdHex, isManuallyRevealed: isManuallyRevealed)
        let result = try await inFlight.value(for: readKey) { [weak self] in
            guard let self, self.allowsLoading(), self.erasureGeneration == capturedErasureGeneration else { return nil }
            return try await operation()
        }
        // Only a still-current waiter may publish pixels.
        try Task.checkCancellation()
        guard let result, erasureGeneration == capturedErasureGeneration,
              allowsLoading(), isCurrent() else { return nil }
        insert(result.image, account: account, generation: generation, reference: result.reference,
               revision: result.revision, maxPixelSize: maxPixelSize)
        return result
    }

    func removeAll() {
        erasureGeneration &+= 1
        evictCachedImages()
        inFlight.cancelAll()
    }

    private func evictCachedImages() {
        images.removeAll()
        recency.removeAll()
    }

    private func touch(_ key: Key) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }
}
