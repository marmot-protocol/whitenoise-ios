import Foundation
import Observation
import UIKit
import MarmotKit

/// Loads and caches decoded inline NIP-30 custom emoji for one conversation.
///
/// Bytes come only through the conversation's attachment path as automatic
/// loads: retained local bytes first, then `requestAutomaticAttachment`, which
/// MDK admits only under the account's host-managed image permission. Never
/// legacy `downloadMedia`, never an explicit job. A failed load (including a
/// policy block) is retried only after the attachment policy revision changes.
/// Decoded images are keyed by account, runtime generation and chat plus the
/// row-scoped attachment id, and a result is dropped if that scope changed
/// while it was loading. Views own cancellation through their `.task(id:)`.
@MainActor
@Observable
final class ConversationCustomEmojiStore {
    typealias LoadData = @MainActor (MessageMediaAttachment) async throws -> Data
    typealias Decode = @MainActor (Data, Int, CGFloat) async -> UIImage?
    /// The image slot of a `:shortcode:` reaction event, or nil when MDK
    /// reports it has none. Throws when that can't be read right now.
    typealias ResolveReaction = @MainActor (_ emoji: String, _ reactionMessageIdHex: String) async throws -> CustomEmojiReactionArtwork?

    /// What a `:shortcode:` reaction label may draw.
    enum ReactionImage {
        /// The reaction event's own image.
        case image(key: CustomEmojiImageKey, image: UIImage)
        /// The reaction carries no image, so a built-in may stand in.
        case noArtwork
    }

    static let imageLimit = 128
    static let totalCostLimitBytes = 8 * 1024 * 1024

    nonisolated private final class CacheKey: NSObject {
        let key: CustomEmojiImageKey

        init(_ key: CustomEmojiImageKey) {
            self.key = key
        }

        override var hash: Int { key.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? CacheKey else { return false }
            return key == other.key
        }
    }

    private struct InlineInFlightKey: Hashable {
        let imageKey: CustomEmojiImageKey
        let scale: CGFloat
        let policyRevision: String
        let localBytesRevision: Int
    }

    private struct ReactionInFlightKey: Hashable {
        let scope: CustomEmojiScope
        let emoji: String
        let reactionID: String
        let pixelSize: Int
        let scale: CGFloat
        let policyRevision: String
    }

    private struct SentEmojiCacheEntry {
        let scope: CustomEmojiScope
        let reference: MediaAttachmentReferenceFfi
        let generation: Int
    }

    @ObservationIgnored private let scopeProvider: @MainActor () -> CustomEmojiScope?
    @ObservationIgnored private let loadData: LoadData
    @ObservationIgnored private let decode: Decode
    @ObservationIgnored private let resolveReaction: ResolveReaction
    @ObservationIgnored private let lockdownMode: LockdownModeStore
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var backgroundObserver: NSObjectProtocol?

    @ObservationIgnored private var scope: CustomEmojiScope?
    @ObservationIgnored private let images: NSCache<CacheKey, UIImage> = {
        let cache = NSCache<CacheKey, UIImage>()
        cache.countLimit = ConversationCustomEmojiStore.imageLimit
        cache.totalCostLimit = ConversationCustomEmojiStore.totalCostLimitBytes
        return cache
    }()
    /// Policy revision at which a load failed; retried after the policy changes.
    @ObservationIgnored private var failures: [CustomEmojiImageKey: String] = [:]
    @ObservationIgnored private var sentCacheEntries: [String: SentEmojiCacheEntry] = [:]
    @ObservationIgnored private let inFlightInline = ImageLoadPool<InlineInFlightKey, UIImage>()
    @ObservationIgnored private let inFlightReactions = ImageLoadPool<ReactionInFlightKey, ReactionImage>()
    private(set) var localBytesRevision = 0

    func noteLocalBytesStored(
        uploaded: [CustomEmojiUploadCache.Uploaded] = [],
        scope: CustomEmojiScope? = nil,
        generation: Int = MessageMediaCache.currentProducerEpoch()
    ) {
        if let scope {
            for item in uploaded where item.plaintext != nil {
                sentCacheEntries[item.reference.plaintextSha256.lowercased()] = SentEmojiCacheEntry(
                    scope: scope,
                    reference: item.reference,
                    generation: generation
                )
            }
        }
        failures.removeAll()
        localBytesRevision &+= 1
    }

    init(
        scopeProvider: @escaping @MainActor () -> CustomEmojiScope?,
        loadData: @escaping LoadData,
        decode: @escaping Decode = { data, pixelSize, scale in
            await MessageMediaThumbnailDecoder.image(data: data, maxPixelSize: pixelSize, scale: scale)
        },
        resolveReaction: @escaping ResolveReaction = { _, _ in nil },
        lockdownMode: LockdownModeStore? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.scopeProvider = scopeProvider
        self.loadData = loadData
        self.decode = decode
        self.resolveReaction = resolveReaction
        self.lockdownMode = lockdownMode ?? .shared
        self.notificationCenter = notificationCenter
        backgroundObserver = notificationCenter.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.images.removeAllObjects()
                self?.sentCacheEntries.removeAll()
            }
        }
    }

    nonisolated deinit {
        if let backgroundObserver {
            notificationCenter.removeObserver(backgroundObserver)
        }
    }

    /// The scope images are currently shown under. Reading it from a view body
    /// observes the account, runtime generation and chat it derives from.
    var currentScope: CustomEmojiScope? { scopeProvider() }

    /// The image for an inline emoji attachment of a message row, with the key
    /// it was decoded under.
    func inlineImage(for item: MessageMediaAttachment, pixelSize: Int, scale: CGFloat,
                     policyRevision: String) async -> (key: CustomEmojiImageKey, image: UIImage)? {
        guard !Task.isCancelled, lockdownMode.attachmentScope != .off,
              item.isImage, item.rejectionKind == nil, let reference = item.reference,
              let scope = syncedScope() else { return nil }
        let key = CustomEmojiImageKey(scope: scope, itemID: item.id, pixelSize: pixelSize)
        if let cached = images.object(forKey: CacheKey(key)) { return (key, cached) }
        guard failures[key] != policyRevision else { return nil }

        let expectedLocalBytesRevision = localBytesRevision
        let inFlightKey = InlineInFlightKey(
            imageKey: key,
            scale: scale,
            policyRevision: policyRevision,
            localBytesRevision: expectedLocalBytesRevision
        )
        let image = try? await inFlightInline.value(for: inFlightKey) { [weak self] in
            guard let self, self.canLoadInline(key) else { return nil }
            var requested = item
            requested.demand = .automatic
            return await self.performInlineLoad(
                requested: requested,
                expectedSha256: reference.plaintextSha256,
                key: key,
                pixelSize: pixelSize,
                scale: scale,
                policyRevision: policyRevision,
                expectedLocalBytesRevision: expectedLocalBytesRevision
            )
        }
        guard let image, canLoadInline(key) else { return nil }
        return (key, image)
    }

    /// The image for a `:shortcode:` reaction, read from that reaction
    /// event's own attachment exactly as an inline emoji is. NIP-30
    /// definitions belong to one event, so artwork is never borrowed from
    /// another reaction. Nil (not yet known, or failed) keeps the literal
    /// shortcode text.
    func reactionImage(emoji: String, reactionMessageIdHex: String?, pixelSize: Int, scale: CGFloat,
                       policyRevision: String) async -> ReactionImage? {
        guard !Task.isCancelled, CustomEmojiShortcode(reactionContent: emoji) != nil, let scope = syncedScope() else { return nil }
        guard let reactionID = reactionMessageIdHex, !reactionID.isEmpty else { return .noArtwork }

        let inFlightKey = ReactionInFlightKey(
            scope: scope,
            emoji: emoji,
            reactionID: reactionID,
            pixelSize: pixelSize,
            scale: scale,
            policyRevision: policyRevision
        )
        let result = try? await inFlightReactions.value(for: inFlightKey) { [weak self] in
            guard let self, self.scopeProvider() == scope else { return nil }
            return await self.performReactionLoad(
                scope: scope,
                emoji: emoji,
                reactionID: reactionID,
                pixelSize: pixelSize,
                scale: scale,
                policyRevision: policyRevision
            )
        }
        guard let result, !Task.isCancelled, scopeProvider() == scope else { return nil }
        if case .image = result, lockdownMode.attachmentScope == .off { return nil }
        return result
    }

    /// Sets the image scale so its longest side spans the requested point
    /// size even when the source has fewer pixels than the target (ImageIO
    /// thumbnails never upscale).
    nonisolated static func sizedToPoints(_ image: UIImage, pixelSize: Int, scale: CGFloat) -> UIImage {
        guard let cgImage = image.cgImage else { return image }
        let longest = CGFloat(max(cgImage.width, cgImage.height))
        let points = CGFloat(max(1, pixelSize)) / max(1, scale)
        guard longest > 0, points > 0 else { return image }
        return UIImage(cgImage: cgImage, scale: longest / points, orientation: .up)
    }

    // MARK: Private

    private func canLoadInline(_ key: CustomEmojiImageKey) -> Bool {
        !Task.isCancelled && lockdownMode.attachmentScope != .off && CustomEmojiImageKey.accepts(key, currentScope: scopeProvider())
    }

    private func performInlineLoad(
        requested: MessageMediaAttachment,
        expectedSha256: String,
        key: CustomEmojiImageKey,
        pixelSize: Int,
        scale: CGFloat,
        policyRevision: String,
        expectedLocalBytesRevision: Int
    ) async -> UIImage? {
        do {
            let data = try await loadData(requested)
            guard canLoadInline(key) else { return nil }
            guard await MediaPlaintextHash.matches(data, expectedSha256: expectedSha256),
                  canLoadInline(key),
                  let image = await decode(data, pixelSize, scale) else {
                if canLoadInline(key), localBytesRevision == expectedLocalBytesRevision {
                    failures[key] = policyRevision
                }
                return nil
            }
            guard canLoadInline(key) else { return nil }
            let sized = Self.sizedToPoints(image, pixelSize: pixelSize, scale: scale)
            store(sized, for: key)
            return sized
        } catch is CancellationError {
            return nil
        } catch let error as AttachmentReadError where error == .stale || error == .unavailable {
            if let entry = sentCacheEntries[expectedSha256.lowercased()],
               entry.scope == key.scope,
               MessageMediaCache.currentProducerEpoch() == entry.generation,
               let cached = await MessageMediaCache.cachedData(for: entry.reference),
               canLoadInline(key),
               await MediaPlaintextHash.matches(cached, expectedSha256: expectedSha256),
               canLoadInline(key),
               let image = await decode(cached, pixelSize, scale),
               canLoadInline(key) {
                let sized = Self.sizedToPoints(image, pixelSize: pixelSize, scale: scale)
                store(sized, for: key)
                return sized
            }
            if canLoadInline(key), localBytesRevision == expectedLocalBytesRevision {
                failures[key] = policyRevision
            }
            return nil
        } catch {
            if canLoadInline(key), localBytesRevision == expectedLocalBytesRevision {
                failures[key] = policyRevision
            }
            return nil
        }
    }

    private func performReactionLoad(
        scope: CustomEmojiScope,
        emoji: String,
        reactionID: String,
        pixelSize: Int,
        scale: CGFloat,
        policyRevision: String
    ) async -> ReactionImage? {
        let artwork: CustomEmojiReactionArtwork?
        do {
            artwork = try await resolveReaction(emoji, reactionID)
        } catch {
            return nil
        }
        guard !Task.isCancelled, scopeProvider() == scope else { return nil }
        guard let artwork else { return .noArtwork }
        guard let loaded = await inlineImage(
            for: artwork.attachment,
            pixelSize: pixelSize,
            scale: scale,
            policyRevision: policyRevision
        ) else { return nil }
        return .image(key: loaded.key, image: loaded.image)
    }

    /// Drops every cached image, failure, and in-flight load when the scope changes.
    private func syncedScope() -> CustomEmojiScope? {
        let current = scopeProvider()
        if current != scope {
            images.removeAllObjects()
            failures.removeAll()
            inFlightInline.cancelAll()
            inFlightReactions.cancelAll()
            scope = current
        }
        return current
    }

    private func store(_ image: UIImage, for key: CustomEmojiImageKey) {
        images.setObject(
            image,
            forKey: CacheKey(key),
            cost: DecodedImageCost.decodedBitmapByteCost(for: image)
        )
        failures[key] = nil
    }
}
