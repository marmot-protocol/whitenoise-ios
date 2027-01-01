import Foundation
import Testing
import UIKit
import SwiftUI
import MarmotKit
@testable import whitenoise_ios

@MainActor
struct NativeAvatarImageCacheTests {
    @Test(.sharedAvatarCacheAccess) func firstFrameUsesWarmPixelsWithoutWaitingForTheConversationOrRuntime() throws {
        let suite = "NativeAvatarImageCacheTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.test(client: nil, notifications: .shared, accountDefaults: defaults, erasureDefaults: defaults)
        state.activeAccountRef = "avatar-first-frame"
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.cyan.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        NativeAvatarImageCache.shared.insert(image, account: "avatar-first-frame", generation: state.runtimeGeneration,
            reference: "warm", revision: 1)
        defer { NativeAvatarImageCache.shared.removeAll() }
        let asset = AvatarAssetFfi(target: "visible", reference: "warm", availability: .ready,
            acquisition: nil, contentRevision: 1, byteCount: 100)
        func render(_ asset: AvatarAssetFfi?) throws -> Data {
            let renderer = ImageRenderer(content: NativeAvatarBubble(seed: "peer", title: "Ren", asset: asset)
                .frame(width: 40, height: 40).environment(state))
            return try #require(renderer.uiImage?.pngData())
        }
        let expected = ImageRenderer(content: AvatarBubble(seed: "peer", title: "Ren", pictureImage: image)
            .frame(width: 40, height: 40))
        #expect(try render(asset) == #require(expected.uiImage?.pngData()))
        #expect(try render(nil) != render(asset))
        var replaced = asset
        replaced.contentRevision = 2
        #expect(try render(replaced) == render(nil))
        var invalidated = asset
        invalidated.availability = .invalidated
        #expect(try render(invalidated) == render(nil))
    }

    @Test func decodedPixelsTransferOnlyWithinTheSameAccountRuntimeAndContent() {
        let cache = NativeAvatarImageCache()
        let image = UIImage()
        cache.insert(image, account: "alice", generation: 1, reference: "avatar", revision: 2)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 2) === image)
        #expect(cache.image(account: "bob", generation: 1, reference: "avatar", revision: 2) == nil)
        #expect(cache.image(account: "alice", generation: 2, reference: "avatar", revision: 2) == nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "replacement", revision: 2) == nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 3) == nil)
    }

    @Test func viewerSizedPixelsAreCachedApartFromThumbnails() {
        let cache = NativeAvatarImageCache()
        let thumbnail = UIImage()
        let viewer = UIImage()
        let viewerSize = NativeAvatarImageCache.viewerPixelSize(for: 400, displayScale: 3)
        cache.insert(thumbnail, account: "alice", generation: 1, reference: "avatar", revision: 2)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 2,
                            maxPixelSize: viewerSize) == nil)
        cache.insert(viewer, account: "alice", generation: 1, reference: "avatar", revision: 2, maxPixelSize: viewerSize)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 2) === thumbnail)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 2,
                            maxPixelSize: 1_200) === viewer)
    }

    @Test func visiblePixelsStayWarmWhileLeastRecentlyUsedPixelsAreEvicted() {
        let cache = NativeAvatarImageCache(capacity: 2)
        let image = UIImage()
        for reference in ["visible", "old"] {
            cache.insert(image, account: "alice", generation: 1, reference: reference, revision: 1)
        }
        #expect(cache.image(account: "alice", generation: 1, reference: "visible", revision: 1) === image)
        cache.insert(image, account: "alice", generation: 1, reference: "new", revision: 1)
        #expect(cache.image(account: "alice", generation: 1, reference: "old", revision: 1) == nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "visible", revision: 1) === image)
        cache.removeAll()
        #expect(cache.image(account: "alice", generation: 1, reference: "visible", revision: 1) == nil)
    }

    @Test(.sharedAvatarCacheAccess) func erasureInvalidatesDecodedPixelsAndInFlightRequestGeneration() {
        let cache = NativeAvatarImageCache.shared
        cache.insert(UIImage(), account: "erasure-test", generation: 1, reference: "avatar", revision: 1)
        let generation = AvatarCacheErasure.generation
        AvatarCacheErasure.begin()
        defer { AvatarCacheErasure.end() }
        #expect(AvatarCacheErasure.generation > generation)
        #expect(cache.image(account: "erasure-test", generation: 1, reference: "avatar", revision: 1) == nil)
    }

    @Test func readyAvatarWithExactRamCacheHitSkipsRequestAvatarAssets() async throws {
        let cache = NativeAvatarImageCache()
        let cachedImage = UIImage()
        cache.insert(cachedImage, account: "alice", generation: 3, reference: "ref-1", revision: 7,
                     maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize)

        let readyAsset = AvatarAssetFfi(
            target: "target-1",
            reference: "ref-1",
            availability: .ready,
            acquisition: nil,
            contentRevision: 7,
            byteCount: 120
        )

        var requestCalls = 0
        var readCalls = 0
        let hit = try await NativeAvatarBubble.resolveImage(
            asset: readyAsset,
            account: "alice",
            generation: 3,
            maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
            cache: cache,
            requestAssets: { _, _ in
                requestCalls += 1
                return [readyAsset]
            },
            readAssets: { _, _, _ in
                readCalls += 1
                return []
            },
            decodeImage: { _, _ in UIImage() }
        )

        #expect(hit?.image === cachedImage)
        #expect(hit?.reference == "ref-1")
        #expect(hit?.revision == 7)
        #expect(requestCalls == 0)
        #expect(readCalls == 0)

        // Requesting viewer size when only thumbnail is cached must still hit MDK.
        let decodedViewer = UIImage()
        let viewerHit = try await NativeAvatarBubble.resolveImage(
            asset: readyAsset,
            account: "alice",
            generation: 3,
            maxPixelSize: 1_200,
            cache: cache,
            requestAssets: { _, _ in
                requestCalls += 1
                return [readyAsset]
            },
            readAssets: { _, _, _ in
                readCalls += 1
                return [AvatarBytesFfi(
                    reference: "ref-1",
                    availability: .ready,
                    contentRevision: 7,
                    byteCount: 3,
                    deferred: false,
                    bytes: Data([1, 2, 3]),
                    mediaType: "image/png",
                    width: 1_200,
                    height: 1_200
                )]
            },
            decodeImage: { _, _ in decodedViewer }
        )
        #expect(viewerHit?.image === decodedViewer)
        #expect(requestCalls == 1)
        #expect(readCalls == 1)

        // Stale availability still calls requestAvatarAssets to trigger refresh,
        // but reuses the warm pixels if MDK returns the same revision.
        var staleAsset = readyAsset
        staleAsset.availability = .stale
        let staleHit = try await NativeAvatarBubble.resolveImage(
            asset: staleAsset,
            account: "alice",
            generation: 3,
            maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
            cache: cache,
            requestAssets: { _, _ in
                requestCalls += 1
                return [staleAsset]
            },
            readAssets: { _, _, _ in
                readCalls += 1
                return []
            },
            decodeImage: { _, _ in UIImage() }
        )
        #expect(staleHit?.image === cachedImage)
        #expect(requestCalls == 2)
        #expect(readCalls == 1)

        // Missing and invalidated avatars always register demand via requestAvatarAssets.
        for availability in [AvatarAvailabilityFfi.missing, .invalidated] {
            let unavailable = AvatarAssetFfi(
                target: "target-1",
                reference: nil,
                availability: availability,
                acquisition: nil,
                contentRevision: 0,
                byteCount: 0
            )
            let before = requestCalls
            let result = try await NativeAvatarBubble.resolveImage(
                asset: unavailable,
                account: "alice",
                generation: 3,
                maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
                cache: cache,
                requestAssets: { _, _ in
                    requestCalls += 1
                    return [unavailable]
                },
                readAssets: { _, _, _ in
                    readCalls += 1
                    return []
                },
                decodeImage: { _, _ in UIImage() }
            )
            #expect(result == nil)
            #expect(requestCalls == before + 1)
        }
    }

    @Test func aFreshCacheRendersMDKsStoredAvatarThroughPassiveDemand() async throws {
        let target = "opaque-chat-target"
        let initial = AvatarAssetFfi(target: target, reference: nil, availability: .missing,
                                     acquisition: .idle, contentRevision: 0, byteCount: 0)
        let stored = AvatarAssetFfi(target: target, reference: "opaque-ref", availability: .ready,
                                    acquisition: nil, contentRevision: 8, byteCount: 3)
        let image = UIImage()
        var requests = 0
        var reads = 0
        // Model reopening with no decoded pixels or session reveal. MDK owns the bytes.
        for generation in 1...2 {
            let cache = NativeAvatarImageCache()
            let result = try await NativeAvatarBubble.resolveImage(
                asset: initial, account: "alice", generation: generation, maxPixelSize: 64, cache: cache,
                requestAssets: { account, targets in
                    #expect(account == "alice")
                    #expect(targets == [target])
                    requests += 1
                    return [stored]
                },
                readAssets: { account, refs, _ in
                    #expect(account == "alice")
                    #expect(refs == ["opaque-ref"])
                    reads += 1
                    return [AvatarBytesFfi(reference: "opaque-ref", availability: .ready, contentRevision: 8,
                                           byteCount: 3, deferred: false, bytes: Data([1, 2, 3]),
                                           mediaType: "image/png", width: 1, height: 1)]
                },
                decodeImage: { _, _ in image }
            )
            #expect(result?.image === image)
            #expect(cache.image(account: "bob", generation: generation, reference: "opaque-ref",
                                revision: 8, maxPixelSize: 64) == nil)
        }
        #expect(requests == 2)
        #expect(reads == 2)
    }

    @Test func sessionRevealNeverEscalatesPassiveDemandOrBypassesABlock() async throws {
        var asset = AvatarAssetFfi(target: "opaque", reference: nil, availability: .missing,
                                   acquisition: .heldForPolicy, contentRevision: 0, byteCount: 0)
        var requests = 0
        for state in [AvatarAcquisitionStateFfi.heldForPolicy, .heldForBlockedAccount, .blocked] {
            asset.acquisition = state
            let result = try await NativeAvatarBubble.resolveImage(
                asset: asset, account: "viewer", generation: 1, maxPixelSize: 64, cache: NativeAvatarImageCache(),
                isManuallyRevealed: true,
                requestAssets: { _, targets in
                    requests += 1
                    #expect(targets == ["opaque"])
                    return [asset]
                },
                readAssets: { _, _, _ in Issue.record("No local reference"); return [] }
            )
            #expect(result == nil)
        }
        #expect(requests == 1)
    }

    @Test func newerRevisionReplacesPixelsAndTransientStaleFailureRetainsWarmPixels() async throws {
        enum SimulatedAvatarError: Error { case transient }

        let cache = NativeAvatarImageCache()
        let oldImage = UIImage()
        let newImage = UIImage()
        cache.insert(
            oldImage,
            account: "alice",
            generation: 1,
            reference: "ref-peer",
            revision: 1,
            maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize
        )

        // Transient failure while MDK reports `.stale` throws without evicting
        // the still-valid revision-1 pixels from cache.
        let staleRev1 = AvatarAssetFfi(
            target: "target-peer",
            reference: "ref-peer",
            availability: .stale,
            acquisition: nil,
            contentRevision: 1,
            byteCount: 100
        )
        await #expect(throws: SimulatedAvatarError.self) {
            _ = try await NativeAvatarBubble.resolveImage(
                asset: staleRev1,
                account: "alice",
                generation: 1,
                maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
                cache: cache,
                requestAssets: { _, _ in throw SimulatedAvatarError.transient },
                readAssets: { _, _, _ in [] }
            )
        }
        #expect(cache.image(account: "alice", generation: 1, reference: "ref-peer", revision: 1) === oldImage)

        // When MDK advances to revision 2, resolveImage reads and caches the new
        // pixels under revision 2 without leaking to another account.
        let readyRev2 = AvatarAssetFfi(
            target: "target-peer",
            reference: "ref-peer",
            availability: .ready,
            acquisition: nil,
            contentRevision: 2,
            byteCount: 200
        )
        let upgraded = try await NativeAvatarBubble.resolveImage(
            asset: staleRev1,
            account: "alice",
            generation: 1,
            maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
            cache: cache,
            requestAssets: { _, _ in [readyRev2] },
            readAssets: { _, _, _ in
                [AvatarBytesFfi(
                    reference: "ref-peer",
                    availability: .ready,
                    contentRevision: 2,
                    byteCount: 4,
                    deferred: false,
                    bytes: Data([4, 5, 6, 7]),
                    mediaType: "image/png",
                    width: 120,
                    height: 120
                )]
            },
            decodeImage: { _, _ in newImage }
        )
        #expect(upgraded?.image === newImage)
        #expect(upgraded?.revision == 2)
        #expect(cache.image(account: "alice", generation: 1, reference: "ref-peer", revision: 2) === newImage)
        #expect(cache.image(account: "bob", generation: 1, reference: "ref-peer", revision: 2) == nil)
    }

    /// Where MDK holds a chat's avatars, the bubble shows only bytes MDK
    /// already stored and never asks it to fetch (a request would end the hold).
    @Test func heldAvatarReadsStoredBytesWithoutRequestingThem() async throws {
        var requestCalls = 0
        var readCalls = 0
        let decoded = UIImage()
        func resolve(_ asset: AvatarAssetFfi) async throws -> NativeAvatarBubble.LoadResult? {
            try await NativeAvatarBubble.resolveImage(
                asset: asset,
                account: "alice",
                generation: 1,
                maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
                cache: NativeAvatarImageCache(),
                requestsAssets: false,
                requestAssets: { _, _ in
                    requestCalls += 1
                    return [asset]
                },
                readAssets: { _, references, _ in
                    readCalls += 1
                    return [AvatarBytesFfi(
                        reference: references[0], availability: asset.availability, contentRevision: 2,
                        byteCount: 3, deferred: false, bytes: Data([1, 2, 3]), mediaType: "image/png",
                        width: 1, height: 1
                    )]
                },
                decodeImage: { _, _ in decoded }
            )
        }

        for availability in [AvatarAvailabilityFfi.ready, .stale] {
            let stored = AvatarAssetFfi(target: "target", reference: "ref", availability: availability,
                                        acquisition: nil, contentRevision: 2, byteCount: 3)
            #expect(try await resolve(stored)?.image === decoded)
        }
        let missing = AvatarAssetFfi(target: "target", reference: nil, availability: .missing,
                                     acquisition: nil, contentRevision: 0, byteCount: 0)
        #expect(try await resolve(missing) == nil)
        #expect(requestCalls == 0)
        #expect(readCalls == 2)
    }

    @Test(.sharedAvatarCacheAccess) func heldAvatarCannotStartReadingDuringErasure() async throws {
        let asset = AvatarAssetFfi(target: "held", reference: "ref-held", availability: .ready,
                                   acquisition: nil, contentRevision: 1, byteCount: 3)
        AvatarCacheErasure.begin()
        defer { AvatarCacheErasure.end() }
        let result = try await NativeAvatarBubble.resolveImage(
            asset: asset, account: "alice", generation: 1, maxPixelSize: 64, requestsAssets: false,
            requestAssets: { _, _ in Issue.record("Unexpected avatar request"); return [] },
            readAssets: { _, _, _ in Issue.record("Read during erasure"); return [] }
        )
        #expect(result == nil)
    }

    @Test func avatarPolicyChangeDuringReadPreventsDecode() async throws {
        var allowed = true
        let cache = NativeAvatarImageCache(allowsLoading: { allowed })
        let asset = AvatarAssetFfi(target: "alice", reference: "ref", availability: .ready,
                                   acquisition: nil, contentRevision: 1, byteCount: 3)
        let result = try await NativeAvatarBubble.resolveImage(
            asset: asset, account: "alice", generation: 1, maxPixelSize: 64, cache: cache, requestsAssets: false,
            requestAssets: { _, _ in [] },
            readAssets: { _, _, _ in
                allowed = false
                return [AvatarBytesFfi(reference: "ref", availability: .ready, contentRevision: 1,
                    byteCount: 3, deferred: false, bytes: Data([1, 2, 3]), mediaType: "image/png", width: 1, height: 1)]
            },
            decodeImage: { _, _ in
                Issue.record("Decoded an avatar after automatic loads were disabled")
                return UIImage()
            }
        )
        #expect(!allowed)
        #expect(result == nil)
    }

    @Test func staleWaiterCannotPublishDecodedAvatar() async throws {
        let cache = NativeAvatarImageCache()
        var current = true
        let result = try await cache.load(
            account: "alice", generation: 1, reference: "ref-stale", revision: 1, isCurrent: { current }
        ) {
            current = false
            return NativeAvatarBubble.LoadResult(reference: "ref-stale", revision: 1, image: UIImage())
        }
        #expect(result == nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "ref-stale", revision: 1) == nil)
    }

    @Test(arguments: [false, true])
    func permittedAvatarSurvivesAnotherRowsPermissionRevocation(manualReveal: Bool) async throws {
        let suite = "NativeAvatarImageCacheTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let policy = LockdownModeStore(defaults: defaults, detect: { false }, onChange: {})
        let sender = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        policy.setAvatarScope(.contacts)
        policy.updateContacts([sender, other], forAccountIdHex: "viewer")
        let cache = NativeAvatarImageCache()
        let asset = AvatarAssetFfi(target: "sender", reference: "ref", availability: .ready,
                                   acquisition: nil, contentRevision: 1, byteCount: 3)
        let started = TestLatch()
        let joining = TestLatch()
        let release = TestLatch()
        let decoded = UIImage()

        func resolve(owner: String, revealed: Bool, first: Bool) -> Task<NativeAvatarBubble.LoadResult?, Error> {
            Task { @MainActor in
                @MainActor func allowed() -> Bool {
                    policy.allowsAvatar(viewerAccountKey: "viewer", ownerAccountIdHex: owner,
                                        isManuallyRevealed: revealed)
                }
                if !first { joining.signal() }
                return try await NativeAvatarBubble.resolveImage(
                    asset: asset, account: "viewer", generation: 1, maxPixelSize: 64, cache: cache,
                    ownerAccountIdHex: owner, isManuallyRevealed: revealed,
                    requestsAssets: false, requestAssets: { _, _ in [] },
                    readAssets: { _, _, _ in
                        if first { started.signal() }
                        try await release.wait()
                        guard allowed() else { return [] }
                        return [AvatarBytesFfi(reference: "ref", availability: .ready, contentRevision: 1,
                            byteCount: 3, deferred: false, bytes: Data([1, 2, 3]), mediaType: "image/png", width: 1, height: 1)]
                    },
                    decodeImage: { _, _ in decoded },
                    isCurrent: allowed
                )
            }
        }

        let automatic = resolve(owner: sender, revealed: false, first: true)
        try await started.wait()
        // The second row either reveals the same sender or belongs to another allowed contact.
        let permitted = resolve(owner: manualReveal ? sender : other, revealed: manualReveal, first: false)
        try await joining.wait()
        policy.updateContacts([other], forAccountIdHex: "viewer")
        release.signal()
        let hidden = try await automatic.value
        let visible = try await permitted.value
        #expect(hidden == nil)
        #expect(visible?.image === decoded)
    }

    @Test func concurrentReadsCoalesceAndSurviveSingleWaiterCancellation() async throws {
        let cache = NativeAvatarImageCache()
        let asset = AvatarAssetFfi(
            target: "target-coalesce",
            reference: "ref-coalesce",
            availability: .ready,
            acquisition: nil,
            contentRevision: 4,
            byteCount: 3
        )
        let decoded = UIImage()
        let readStarted = TestLatch()
        let releaseRead = TestLatch()
        var readCalls = 0
        var decodeCalls = 0

        func startResolve(joining: TestLatch? = nil) -> Task<NativeAvatarBubble.LoadResult?, Error> {
            Task { @MainActor in
                joining?.signal()
                return try await NativeAvatarBubble.resolveImage(
                    asset: asset,
                    account: "alice",
                    generation: 1,
                    maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
                    cache: cache,
                    requestsAssets: false,
                    requestAssets: { _, _ in [asset] },
                    readAssets: { _, references, _ in
                        readCalls += 1
                        readStarted.signal()
                        try await releaseRead.wait()
                        return [AvatarBytesFfi(
                            reference: references[0],
                            availability: .ready,
                            contentRevision: 4,
                            byteCount: 3,
                            deferred: false,
                            bytes: Data([1, 2, 3]),
                            mediaType: "image/png",
                            width: 1,
                            height: 1
                        )]
                    },
                    decodeImage: { _, _ in
                        decodeCalls += 1
                        return decoded
                    }
                )
            }
        }

        let first = startResolve()
        try await readStarted.wait()
        let joining = TestLatch()
        let second = startResolve(joining: joining)
        try await joining.wait()

        first.cancel()
        _ = try? await first.value
        releaseRead.signal()

        let surviving = try await second.value
        #expect(surviving?.image === decoded)
        #expect(readCalls == 1)
        #expect(decodeCalls == 1)
        #expect(cache.image(account: "alice", generation: 1, reference: "ref-coalesce", revision: 4) === decoded)
    }

    @Test func removeAllCancelsInFlightReadAndRejectsStalePixels() async throws {
        let cache = NativeAvatarImageCache()
        let asset = AvatarAssetFfi(
            target: "target-erase",
            reference: "ref-erase",
            availability: .ready,
            acquisition: nil,
            contentRevision: 1,
            byteCount: 3
        )
        let staleImage = UIImage()
        let readStarted = TestLatch()
        let releaseRead = TestLatch()
        let readFinished = TestLatch()
        var sawCancellation = false

        let task = Task { @MainActor in
            try await NativeAvatarBubble.resolveImage(
                asset: asset,
                account: "alice",
                generation: 1,
                maxPixelSize: NativeAvatarImageCache.thumbnailPixelSize,
                cache: cache,
                requestsAssets: false,
                requestAssets: { _, _ in [asset] },
                readAssets: { _, references, _ in
                    readStarted.signal()
                    try await releaseRead.wait()
                    sawCancellation = Task.isCancelled
                    defer { readFinished.signal() }
                    return [AvatarBytesFfi(
                        reference: references[0],
                        availability: .ready,
                        contentRevision: 1,
                        byteCount: 3,
                        deferred: false,
                        bytes: Data([1, 2, 3]),
                        mediaType: "image/png",
                        width: 1,
                        height: 1
                    )]
                },
                decodeImage: { _, _ in staleImage }
            )
        }

        try await readStarted.wait()
        cache.removeAll()
        releaseRead.signal()
        try await readFinished.wait()

        let resolved = try? await task.value
        #expect(resolved == nil)
        #expect(sawCancellation)
        #expect(cache.image(account: "alice", generation: 1, reference: "ref-erase", revision: 1) == nil)
    }

    @Test func memoryPressureAndBackgroundNotificationsEvictCachedPixels() {
        let center = NotificationCenter()
        let cache = NativeAvatarImageCache(clearsOnMemoryPressure: true, notificationCenter: center)
        let image = UIImage()

        cache.insert(image, account: "alice", generation: 1, reference: "avatar", revision: 1)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 1) === image)

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 1) == nil)

        cache.insert(image, account: "alice", generation: 1, reference: "avatar", revision: 1)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(cache.image(account: "alice", generation: 1, reference: "avatar", revision: 1) == nil)
    }
}
