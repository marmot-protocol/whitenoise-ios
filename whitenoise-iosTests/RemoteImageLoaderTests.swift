import Foundation
import MarmotKit
import SwiftUI
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers

@testable import whitenoise_ios

@MainActor
@Suite(.serialized)
struct RemoteImageLoaderTests {
    @Test func imageDataRejectsUnsanitizedURLsAtTheEgress() async throws {
        // Self-enforcing chokepoint: a caller that skips ContentSanitizer must
        // not reach the network on the first hop.
        let privateHost = try #require(URL(string: "https://127.0.0.1/a.png"))
        await #expect(throws: PinnedHTTPSFetcher.FetchError.invalidRequest) {
            try await RemoteImageFetch.imageData(for: privateHost)
        }
        let plainHTTP = try #require(URL(string: "http://example.com/a.png"))
        await #expect(throws: PinnedHTTPSFetcher.FetchError.invalidRequest) {
            try await RemoteImageFetch.imageData(for: plainHTTP)
        }
        let oddPort = try #require(URL(string: "https://example.com:8443/a.png"))
        await #expect(throws: PinnedHTTPSFetcher.FetchError.invalidRequest) {
            try await RemoteImageFetch.imageData(for: oddPort)
        }
    }

    @Test func remoteImageFetchAdvertisesOnlyFormatsTheDecoderAccepts() throws {
        let request = RemoteImageFetch.request(
            for: try #require(URL(string: "https://example.com/avatar.png")),
            accept: RemoteImageFetch.remoteImageAcceptHeader
        )
        let accept = try #require(request.value(forHTTPHeaderField: "Accept"))

        #expect(!accept.contains("image/svg+xml"))
        // The decoder refuses AVIF and HEIC/HEIF, so asking for them could break a display.
        #expect(!accept.contains("image/avif"))
        #expect(!accept.contains("image/heic"))
        #expect(!accept.contains("image/heif"))
        #expect(accept.contains("image/png"))
        #expect(accept.contains("image/jpeg"))
        #expect(accept.contains("image/webp"))
    }

    @Test func remoteImageDecoderAllowsOnlyCommonPhotoFormats() {
        for type in [UTType.jpeg, .png, .gif, .webP] {
            #expect(RemoteImageDecoder.isAllowedRemoteImageType(type.identifier as CFString))
        }
        for type in [UTType.heic, .heif, .svg, .tiff, .rawImage, .bmp, .ico, .pdf] {
            #expect(!RemoteImageDecoder.isAllowedRemoteImageType(type.identifier as CFString))
        }
        #expect(!RemoteImageDecoder.isAllowedRemoteImageType("com.adobe.photoshop-image" as CFString))
        #expect(!RemoteImageDecoder.isAllowedRemoteImageType(nil))
    }

    @Test(.sharedAvatarCacheAccess) func avatarLoaderCachesAFailedFetchForItsRetryWindow() async throws {
        let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }
        // Far from the wall clock, so ignoring the injected clock on either the
        // store or the lookup changes the outcome.
        let failedAt = Date(timeIntervalSinceReferenceDate: 0)
        let fetches = Mutex(0)
        func load(at date: Date) async -> URLError? {
            do {
                _ = try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1, fetch: { _ in
                    fetches.withLock { $0 += 1 }
                    throw URLError(.badServerResponse)
                }, now: { date })
                return nil
            } catch {
                return error as? URLError
            }
        }

        #expect(await load(at: failedAt)?.code == .badServerResponse)
        // Within the 60-second window the cached failure answers without a fetch.
        #expect(await load(at: failedAt.addingTimeInterval(30))?.code == .badServerResponse)
        #expect(fetches.withLock { $0 } == 1)
        // After it, the loader fetches again.
        #expect(await load(at: failedAt.addingTimeInterval(61))?.code == .badServerResponse)
        #expect(fetches.withLock { $0 } == 2)
    }

    @Test(.sharedAvatarCacheAccess) func avatarLoaderNeverCachesACancelledFetch() async throws {
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }
        let cancellations: [@Sendable () -> any Error] = [
            { CancellationError() },
            { URLError(.cancelled) },
            { NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled) },
        ]
        for makeCancellation in cancellations {
            let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
            let fetches = Mutex(0)
            for _ in 0..<2 {
                _ = try? await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1, fetch: { _ in
                    fetches.withLock { $0 += 1 }
                    throw makeCancellation()
                })
            }
            // Nothing was cached, so the second load fetched again.
            #expect(fetches.withLock { $0 } == 2, "\(makeCancellation())")
        }
    }

    @Test(.sharedAvatarCacheAccess) func avatarLoaderSharesOneFetchBetweenSizesOfTheSameAvatar() async throws {
        let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
        let data = try #require(UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }.pngData())
        let probe = RemoteImageFetchProbe(data: data)
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }

        let small = Task { @MainActor in
            try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1, fetch: { _ in await probe.fetch() })
        }
        await probe.waitUntilStarted()
        let large = Task { @MainActor in
            try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 16, scale: 1, fetch: { _ in await probe.fetch() })
        }
        // A different size is its own decode, so `large` looks in the disk cache
        // before it reaches the in-flight fetch. Let it start that lookup, queue
        // a read behind it, then let it reach the fetch before releasing it.
        await Task { @MainActor in }.value
        _ = await RemoteAvatarDiskCache.shared.data(for: url)
        await Task { @MainActor in }.value

        await probe.release()
        _ = try await small.value
        _ = try await large.value

        #expect(await probe.callCount() == 1)
    }

    @Test(.sharedAvatarCacheAccess) func avatarLoaderCoalescesDecodeWorkAndPublishesMemoryHit() async throws {
        let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80))
        let source = renderer.image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }
        let data = try #require(source.pngData())
        let probe = RemoteImageFetchProbe(data: data)
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }

        let first = Task { @MainActor in
            try await RemoteAvatarImageLoader.image(
                for: url,
                maxPixelSize: 56,
                scale: 1,
                fetch: { _ in await probe.fetch() }
            )
        }
        await probe.waitUntilStarted()
        let second = Task { @MainActor in
            try await RemoteAvatarImageLoader.image(
                for: url,
                maxPixelSize: 56,
                scale: 1,
                fetch: { _ in await probe.fetch() }
            )
        }
        for _ in 0..<10 { await Task.yield() }

        await probe.release()
        _ = try await first.value
        _ = try await second.value

        #expect(await probe.callCount() == 1)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 56) != nil)
    }

    @Test(.sharedAvatarCacheAccess) func avatarRemoteImageShowsTheCenterOfNonSquareImages() async throws {
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard

        for sourceSize in [CGSize(width: 300, height: 100), CGSize(width: 100, height: 300)] {
            // Red everywhere except a green middle third along the long side.
            let isLandscape = sourceSize.width > sourceSize.height
            let middle = isLandscape
                ? CGRect(x: 100, y: 0, width: 100, height: 100)
                : CGRect(x: 0, y: 100, width: 100, height: 100)
            let data = try #require(UIGraphicsImageRenderer(size: sourceSize, format: format).image { context in
                UIColor.red.setFill()
                context.fill(CGRect(origin: .zero, size: sourceSize))
                UIColor.green.setFill()
                context.fill(middle)
            }.pngData())
            let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
            // Warm the cache the view reads synchronously; ImageRenderer never runs `.task`.
            _ = try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 44, scale: 1, fetch: { _ in data })

            let renderer = ImageRenderer(content: AvatarRemoteImage(url: url, owner: .ownDraft)
                .frame(width: 44, height: 44)
                .environment(\.displayScale, 1))
            let rendered = try #require(renderer.cgImage)
            let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(rendered, in: CGRect(x: -22, y: -22, width: 44, height: 44))
            let centerPixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            #expect(centerPixel[0] < 64, "\(sourceSize) center pixel should not be from the leading band")
            #expect(centerPixel[1] > 192, "\(sourceSize) center pixel should be from the middle band")
        }
    }

    @Test(.sharedAvatarCacheAccess) func erasureDrainsFetchesWithoutRepopulatingAvatarCaches() async throws {
        let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).png"))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let data = try #require(renderer.image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.pngData())
        let probe = RemoteImageFetchProbe(data: data)
        let request = Task {
            try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1,
                                                    fetch: { _ in await probe.fetch() })
        }
        await probe.waitUntilStarted()
        var drained = false
        let cleanup = Task {
            await RemoteAvatarImageLoader.clearCachesAndDrain()
            drained = true
        }
        // The drain is in place before clearCachesAndDrain first suspends, so
        // one main-actor turn is enough; the rejected load below proves it.
        await Task { @MainActor in }.value
        #expect(!drained)
        let arrivingURL = try #require(URL(string: "https://example.com/\(UUID()).png"))
        await #expect(throws: CancellationError.self) {
            try await RemoteAvatarImageLoader.image(for: arrivingURL, maxPixelSize: 8, scale: 1, fetch: { _ in data })
        }
        var secondDrainFinished = false
        let secondCleanup = Task {
            await RemoteAvatarImageLoader.clearCachesAndDrain()
            secondDrainFinished = true
        }
        for _ in 0..<10 { await Task.yield() }
        #expect(!secondDrainFinished)
        await probe.release()
        await cleanup.value
        await secondCleanup.value
        await #expect(throws: CancellationError.self) { _ = try await request.value }
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 8) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: url) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: arrivingURL) == nil)
        _ = try await RemoteAvatarImageLoader.image(for: arrivingURL, maxPixelSize: 8, scale: 1, fetch: { _ in data })
    }

    @Test(.sharedAvatarCacheAccess, .timeLimit(.minutes(5)))
    func avatarDrainFinishesWhileCancelledDNSWorkerIsStillBlocked() async throws {
        let url = try #require(URL(string: "https://cdn.example/\(UUID()).png"))
        let fixture = BlockingDNS()
        defer { fixture.release() }
        let exited = PinnedFetchWaitGate<Void>()
        let slots = PinnedDNSResolutionSlots(limit: 1, onRelease: { exited.complete(.success(())) })
        let connections = Mutex(0)
        RemoteAvatarImageLoader.clearCaches()
        defer { RemoteAvatarImageLoader.clearCaches() }
        let request = Task {
            try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1, fetch: { url in
                let result = try await PinnedHTTPSFetcher.fetch(
                    URLRequest(url: url), maximumResponseBytes: 1024,
                    resolver: fixture.resolve, slots: slots,
                    route: { .direct },
                    attempt: { _, _, _, _, _, _ in
                        connections.withLock { $0 += 1 }
                        throw URLError(.cannotConnectToHost)
                    }
                )
                return result.0
            })
        }
        _ = try await fixture.started.wait { _ in }
        await RemoteAvatarImageLoader.clearCachesAndDrain()
        await #expect(throws: CancellationError.self) { _ = try await request.value }
        #expect(slots.inFlight == 1)
        #expect(!fixture.didTimeOut)
        #expect(connections.withLock { $0 } == 0)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 8) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: url) == nil)
        fixture.release()
        _ = try await exited.wait { _ in }
        #expect(slots.inFlight == 0)
        #expect(connections.withLock { $0 } == 0)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 8) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: url) == nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func groupAvatarDrainBlocksNewLoadsUntilDecodeSettles() async throws {
        try await withTestClient { client in
            let request = GroupAvatarImageRequest(accountRef: "drain-\(UUID())", groupIdHex: "group",
                                                  imageHashHex: "image", maxPixelSize: 8)
            let data = try #require(UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
                UIColor.green.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }.pngData())
            let probe = RemoteImageFetchProbe(data: data)
            GroupAvatarImageLoader.seed(data: data, accountRef: request.accountRef,
                                       groupIdHex: request.groupIdHex, replacingImageHashHex: nil)
            let load = Task {
                try await GroupAvatarImageLoader.image(
                    request: request, scale: 1, priority: .foreground, client: client,
                    downsample: { data, maxPixelSize, scale in
                        _ = await probe.fetch()
                        return await RemoteImageDecoder.downsampledImage(
                            from: data, maxPixelSize: maxPixelSize, scale: scale
                        )
                    }
                )
            }
            await probe.waitUntilStarted()
            let cleanup = Task { await GroupAvatarImageLoader.clearCachesAndDrain() }
            // The drain is in place before clearCachesAndDrain first suspends, so
            // one main-actor turn is enough; the rejected load below proves it.
            // It asks for another image so it can't join the paused load: without
            // the drain it would reach the client and fail with a different error.
            await Task { @MainActor in }.value
            let arriving = GroupAvatarImageRequest(accountRef: request.accountRef, groupIdHex: request.groupIdHex,
                                                   imageHashHex: "arriving", maxPixelSize: 8)
            await #expect(throws: CancellationError.self) {
                try await GroupAvatarImageLoader.image(request: arriving, scale: 1, priority: .foreground, client: client)
            }
            await probe.release()
            await cleanup.value
            await #expect(throws: CancellationError.self) { _ = try await load.value }
            #expect(GroupAvatarImageLoader.cachedImage(for: request) == nil)
            let dataKey = GroupAvatarCacheKey.rawData(accountRef: request.accountRef, imageHashHex: request.imageHashHex)
            #expect(await RemoteAvatarDiskCache.groupShared.data(forKey: dataKey) == nil)
            GroupAvatarImageLoader.seed(data: data, accountRef: request.accountRef,
                                       groupIdHex: request.groupIdHex, replacingImageHashHex: nil)
            _ = try await GroupAvatarImageLoader.image(request: request, scale: 1, priority: .foreground, client: client)
            await GroupAvatarImageLoader.clearCachesAndDrain()
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func erasureKeepsBothLoadersBlockedAfterTheirIndividualDrains() async throws {
        AvatarCacheErasure.begin()
        defer { AvatarCacheErasure.end() }
        await RemoteAvatarImageLoader.clearCachesAndDrain()
        await GroupAvatarImageLoader.clearCachesAndDrain()
        let url = try #require(URL(string: "https://example.com/\(UUID()).png"))
        await #expect(throws: CancellationError.self) {
            try await RemoteAvatarImageLoader.image(for: url, maxPixelSize: 8, scale: 1, fetch: { _ in Data() })
        }
        let request = GroupAvatarImageRequest(accountRef: "erasure", groupIdHex: "group", imageHashHex: "hash", maxPixelSize: 8)
        _ = try await withTestClient { client in
            await #expect(throws: CancellationError.self) {
                try await GroupAvatarImageLoader.image(request: request, scale: 1, priority: .foreground, client: client)
            }
        }
    }

    @Test func remoteAvatarCacheScopesByAccountAndRejectsBlockedProfileBeforeFetchOrCacheHit() async throws {
        RemoteAvatarImageLoader.clearCaches()
        RemoteAvatarImageLoader.clearBlockedAccounts()
        defer {
            RemoteAvatarImageLoader.clearCaches()
            RemoteAvatarImageLoader.clearBlockedAccounts()
        }

        let png = try #require(UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.pngData())
        let url = try #require(URL(string: "https://cdn.example/avatar-\(UUID().uuidString).png"))
        let viewerA = String(repeating: "a", count: 64)
        let viewerB = String(repeating: "b", count: 64)
        let peer = String(repeating: "c", count: 64)

        var fetchCount = 0
        RemoteAvatarImageLoader.updateBlockedAccounts([], forAccount: viewerA)
        _ = try await RemoteAvatarImageLoader.image(
            for: url,
            maxPixelSize: 32,
            scale: 1,
            viewerAccountRef: viewerA,
            profileAccountIdHex: peer,
            fetch: { _ in
                fetchCount += 1
                return png
            }
        )
        #expect(fetchCount == 1)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerA, profileAccountIdHex: peer) != nil)
        // A different viewer account does not inherit viewerA's cached avatar entry.
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerB, profileAccountIdHex: peer) == nil)

        // Blocking the peer immediately hides the cached hit and rejects fetches without dialing.
        RemoteAvatarImageLoader.updateBlockedAccounts([peer], forAccount: viewerA)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerA, profileAccountIdHex: peer) == nil)
        await #expect(throws: MarmotKitError.HeldForBlockedAccount) {
            _ = try await RemoteAvatarImageLoader.image(
                for: url,
                maxPixelSize: 32,
                scale: 1,
                viewerAccountRef: viewerA,
                profileAccountIdHex: peer,
                fetch: { _ in
                    fetchCount += 1
                    return png
                }
            )
        }
        #expect(fetchCount == 1)
    }

    @Test func avatarDiskCacheSurvivesMemoryCacheResetAndExpiresOldEntries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAvatarDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        let cache = RemoteAvatarDiskCache(
            directoryURL: root,
            maximumBytes: 1_024,
            maximumEntryBytes: 128,
            maximumAge: 60
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://example.com/persisted-avatar.png"))
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let writtenAt = Date(timeIntervalSince1970: 1_000)

        await cache.store(data, for: url, now: writtenAt)

        #expect(cachedFileCount(in: root) == 1)
        #expect(await cache.data(for: url, now: writtenAt.addingTimeInterval(59)) == data)
        #expect(await cache.data(for: url, now: writtenAt.addingTimeInterval(120)) == nil)
        #expect(cachedFileCount(in: root) == 0)
    }

    @Test func diskCacheEvictsLeastRecentlyReadEntriesAtCountAndByteLimits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteAvatarDiskCache(directoryURL: root, maximumBytes: 4, maximumEntries: 2)
        let start = Date()
        await cache.store(Data([1]), forKey: "first", now: start)
        await cache.store(Data([2]), forKey: "second", now: start.addingTimeInterval(1))
        #expect(await cache.data(forKey: "first", now: start.addingTimeInterval(2)) == Data([1]))
        await cache.store(Data([3]), forKey: "third", now: start.addingTimeInterval(3))
        #expect(await cache.data(forKey: "second") == nil)
        #expect(await cache.data(forKey: "first", now: start.addingTimeInterval(4)) == Data([1]))

        let full = Data([4, 4, 4, 4])
        await cache.store(full, forKey: "full", now: start.addingTimeInterval(5))
        #expect(cachedFileCount(in: root) == 1)
        #expect(await cache.data(forKey: "full") == full)
    }

    @Test func avatarDiskCacheRejectsOversizedEntries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAvatarDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        let cache = RemoteAvatarDiskCache(
            directoryURL: root,
            maximumBytes: 1_024,
            maximumEntryBytes: 4,
            maximumAge: 60
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://example.com/oversized-avatar.png"))

        await cache.store(Data(repeating: 0x01, count: 5), for: url)

        // Count before reading: a read deletes an oversized file it finds.
        #expect(cachedFileCount(in: root) == 0)
        #expect(await cache.data(for: url) == nil)
    }

    @Test func avatarDiskCacheSupportsContentAddressedGroupKeys() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GroupAvatarDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        let cache = RemoteAvatarDiskCache(
            directoryURL: root,
            directoryName: "GroupAvatars",
            maximumBytes: 1_024,
            maximumEntryBytes: 128,
            maximumAge: 60
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let key = "account:group:image-hash"
        let data = Data([0x89, 0x50, 0x4E, 0x47])

        await cache.store(data, forKey: key)

        #expect(cachedFileCount(in: root) == 1)
        #expect(await cache.data(forKey: key) == data)
    }

    @Test(.sharedAvatarCacheAccess) func groupAvatarDiskCacheRetainsRecentlyUsedEntriesBeyondOneWeek() async {
        let key = "group-cache-retention-\(UUID().uuidString)"
        let data = Data([1, 2, 3, 4])
        let writtenAt = Date(timeIntervalSince1970: 10_000)

        await RemoteAvatarDiskCache.groupShared.store(data, forKey: key, now: writtenAt)

        #expect(await RemoteAvatarDiskCache.groupShared.data(
            forKey: key,
            now: writtenAt.addingTimeInterval(8 * 24 * 60 * 60)
        ) == data)
        #expect(await RemoteAvatarDiskCache.groupShared.data(
            forKey: key,
            now: writtenAt.addingTimeInterval(39 * 24 * 60 * 60)
        ) == nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func groupAvatarPersistentThumbnailBypassesTheFullImageDownload() async throws {
        let accountRef = "thumbnail-account-\(UUID().uuidString)"
        let imageHashHex = UUID().uuidString
        let request = GroupAvatarImageRequest(
            accountRef: accountRef,
            groupIdHex: "group",
            imageHashHex: imageHashHex,
            maxPixelSize: 56
        )
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 56, height: 56))
        let thumbnailData = try #require(renderer.image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 56, height: 56))
        }.pngData())
        let key = GroupAvatarCacheKey.thumbnail(
            accountRef: accountRef,
            imageHashHex: imageHashHex,
            maxPixelSize: request.maxPixelSize
        )
        GroupAvatarImageLoader.clearCaches()
        defer { GroupAvatarImageLoader.clearCaches() }

        await RemoteAvatarDiskCache.groupThumbnailShared.store(thumbnailData, forKey: key)
        let image = try await withTestClient { client in
            try await GroupAvatarImageLoader.image(request: request, scale: 1, priority: .chatList, client: client)
        }

        #expect(image.cgImage?.width == 56)
        #expect(image.cgImage?.height == 56)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func groupAvatarLoaderPromotesTheLegacyGroupScopedDiskEntry() async throws {
        let accountRef = "legacy-account-\(UUID().uuidString)"
        let groupIdHex = "legacy-group"
        let imageHashHex = UUID().uuidString
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80))
        let imageData = try #require(renderer.image { context in
            UIColor.cyan.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }.jpegData(compressionQuality: 0.8))
        let legacyKey = GroupAvatarCacheKey.legacyRawData(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            imageHashHex: imageHashHex
        )
        let contentKey = GroupAvatarCacheKey.rawData(
            accountRef: accountRef,
            imageHashHex: imageHashHex
        )
        GroupAvatarImageLoader.clearCaches()
        defer { GroupAvatarImageLoader.clearCaches() }
        await RemoteAvatarDiskCache.groupShared.store(imageData, forKey: legacyKey)

        _ = try await withTestClient { client in
            try await GroupAvatarImageLoader.image(
                request: GroupAvatarImageRequest(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    imageHashHex: imageHashHex,
                    maxPixelSize: 56
                ),
                scale: 1,
                priority: .chatList,
                client: client
            )
        }

        #expect(await RemoteAvatarDiskCache.groupShared.data(forKey: contentKey) == imageData)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func groupAvatarSeedWaitsForTheReplacementHashAndAvoidsNetwork() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80))
        let imageData = try #require(renderer.image { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }.jpegData(compressionQuality: 0.8))
        let accountRef = "seed-account-\(UUID().uuidString)"
        let groupIdHex = "seed-group"
        GroupAvatarImageLoader.clearCaches()
        defer { GroupAvatarImageLoader.clearCaches() }
        GroupAvatarImageLoader.seed(
            data: imageData,
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            replacingImageHashHex: "old-hash"
        )

        #expect(!GroupAvatarCacheKey.shouldUseSeed(
            replacingImageHashHex: "old-hash",
            requestedImageHashHex: "old-hash"
        ))

        try await withTestClient { client in
            func load(imageHashHex: String) async throws -> UIImage {
                try await GroupAvatarImageLoader.image(
                    request: GroupAvatarImageRequest(
                        accountRef: accountRef,
                        groupIdHex: groupIdHex,
                        imageHashHex: imageHashHex,
                        maxPixelSize: 56
                    ),
                    scale: 1,
                    priority: .foreground,
                    client: client
                )
            }

            // The test client has no such account or group, so a successful
            // load can only come from the seed.
            let loaded = try await load(imageHashHex: "new-hash")
            #expect(loaded.cgImage?.width == 56)

            // The seed was used up: the next replacement misses every cache and
            // reaches the client, which rejects the non-hex group id locally.
            await #expect(throws: MarmotKitError.self) {
                _ = try await load(imageHashHex: "newer-hash")
            }
        }
    }

    @Test func groupAvatarRawCacheKeyIsContentAddressedAndAccountScoped() {
        let first = GroupAvatarCacheKey.rawData(accountRef: "account", imageHashHex: "hash")
        let second = GroupAvatarCacheKey.rawData(accountRef: "account", imageHashHex: "hash")
        let otherAccount = GroupAvatarCacheKey.rawData(accountRef: "other", imageHashHex: "hash")

        #expect(first == second)
        #expect(first != otherAccount)
    }

    @Test func prioritizedLimiterAdmitsForegroundWorkBeforeQueuedListWork() async throws {
        let limiter = CancellableLoadLimiter(maximumConcurrentLoads: 1)
        let first = try #require(await limiter.acquire())
        let order = LoadOrderProbe()
        let listTask = Task {
            guard let reservation = await limiter.acquire(priority: GroupAvatarLoadPriority.chatList.rawValue) else {
                return
            }
            await order.append("list")
            await limiter.release(reservation)
        }
        try await eventually { await limiter.snapshot().waiting >= 1 }
        let foregroundTask = Task {
            guard let reservation = await limiter.acquire(priority: GroupAvatarLoadPriority.foreground.rawValue) else {
                return
            }
            await order.append("foreground")
            await limiter.release(reservation)
        }
        try await eventually { await limiter.snapshot().waiting >= 2 }

        await limiter.release(first)
        await listTask.value
        await foregroundTask.value

        #expect(await order.values() == ["foreground", "list"])
    }

    @Test func avatarLoaderCacheCostExceedsCompressedBytesForHighlyCompressibleImage() throws {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let compressedData = try #require(image.pngData())

        let cost = DecodedImageCost.decodedBitmapByteCost(for: image)

        #expect(cost == 64 * 64 * 4)
        #expect(cost > compressedData.count)
    }

    @Test func decoderDownsamplesLargeImages() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 80))
        let sourceImage = renderer.image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        }
        let data = try #require(sourceImage.pngData())

        let decoded = await RemoteImageDecoder.downsampledImage(from: data, maxPixelSize: 20, scale: 1)

        let image = try #require(decoded)
        #expect(max(image.size.width, image.size.height) <= 20)
    }

    @Test func avatarDiskCacheStoresBytesAndAppliesCompleteFileProtection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAvatarDiskCacheProtectionTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = RemoteAvatarDiskCache(
            directoryURL: root,
            directoryName: "GroupAvatars",
            maximumBytes: 1_024,
            maximumEntryBytes: 128,
            maximumAge: 60
        )

        let data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
        await cache.store(data, forKey: "account:group-avatar-hash")

        let directory = root.appendingPathComponent("GroupAvatars", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let storedFile = try #require(files.first)
        #expect(try Data(contentsOf: storedFile) == data)
#if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: storedFile.path)
        #expect(attributes[.protectionKey] as? FileProtectionType == .complete)
#endif
    }

    @Test func avatarDiskCacheRemoveAllDeletesFilesAndIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAvatarDiskCacheRemoveAllTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = RemoteAvatarDiskCache(
            directoryURL: root,
            maximumBytes: 1_024,
            maximumEntryBytes: 128,
            maximumAge: 3_600
        )

        #expect(await cache.removeAll())
        await cache.store(Data(repeating: 0xBB, count: 16), forKey: "entry-1")
        #expect(cachedFileCount(in: root) == 1)

        #expect(await cache.removeAll())
        #expect(cachedFileCount(in: root) == 0)
        #expect(await cache.removeAll())
    }

}

private actor LoadOrderProbe {
    private var entries: [String] = []

    func append(_ value: String) {
        entries.append(value)
    }

    func values() -> [String] {
        entries
    }
}

private actor RemoteImageFetchProbe {
    private let data: Data
    private var fetchCount = 0
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    init(data: Data) {
        self.data = data
    }

    func fetch() async -> Data {
        fetchCount += 1
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()

        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return data
    }

    func waitUntilStarted() async {
        guard fetchCount == 0 else { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        for waiter in releaseWaiters {
            waiter.resume()
        }
        releaseWaiters.removeAll()
    }

    func callCount() -> Int {
        fetchCount
    }
}

/// Regular files anywhere under a disk cache's `root`, read straight from disk,
/// so a test sees what was written rather than what the cache answers.
private func cachedFileCount(in root: URL) -> Int {
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
    return (files?.allObjects as? [URL] ?? []).filter {
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }.count
}
