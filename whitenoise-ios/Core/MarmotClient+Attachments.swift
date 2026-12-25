import Foundation
import MarmotKit

extension MarmotClient {
    /// The first page with gallery entries, reading past pages that hold only
    /// custom-emoji artwork. The returned version is the first page's, which
    /// anchors change detection for everything read here.
    func attachmentPreview(accountRef: String, groupID: String) async throws -> AttachmentPageFfi {
        let result = try await marmot.attachmentHistoryPage(accountRef: accountRef,
            groupIdHex: groupID, limit: 100, cursor: nil)
        guard case .page(let first) = result else { throw AttachmentReadError.stale }
        var page = first
        var hops = 0
        while GroupSharedMediaPresentation.shouldReadPastFilteredPage(
            galleryEntryCount: GroupSharedMediaPresentation.galleryEntries(page.entries).count,
            hasMore: page.hasMore
        ), hops < GroupSharedMediaPresentation.maxFilteredPageHops, let cursor = page.nextCursor {
            try Task.checkCancellation()
            let next = try await marmot.attachmentHistoryPage(accountRef: accountRef,
                groupIdHex: groupID, limit: 100, cursor: cursor)
            guard case .page(let nextPage) = next else { throw AttachmentReadError.stale }
            page = nextPage
            hops += 1
        }
        return AttachmentPageFfi(entries: page.entries, version: first.version,
                                 nextCursor: page.nextCursor, hasMore: page.hasMore)
    }

    /// Pages ascending message history backwards off the MainActor and extracts
    /// web links newest-first. Returns `nil` only when `shouldContinue`
    /// signals a superseded caller.
    @concurrent
    func scanSharedMediaLinks(
        accountRef: String,
        groupIdHex: String,
        messageLimit: Int = SharedMediaLibraryPresentation.linkScanMessageLimit,
        pageLimit: UInt32 = SharedMediaLibraryPresentation.linkScanPageLimit,
        stopAfterFirstLink: Bool = false,
        startingCursor: SharedMediaLibraryPresentation.LinkScanCursor? = nil,
        shouldContinue: @escaping @Sendable () async throws -> Bool = { true }
    ) async throws -> SharedMediaLibraryPresentation.LinkScanResult? {
        try await SharedMediaLibraryPresentation.scanLinks(
            messageLimit: messageLimit,
            stopAfterFirstLink: stopAfterFirstLink,
            startingCursor: startingCursor
        ) { [self] before, beforeMessageId in
            let page = try await timelineMessages(
                accountRef: accountRef,
                query: TimelineMessageQueryFfi(
                    groupIdHex: groupIdHex,
                    search: nil,
                    sender: nil,
                    since: nil,
                    until: nil,
                    cursorGroupId: nil,
                    before: before,
                    beforeMessageId: beforeMessageId,
                    after: nil,
                    afterMessageId: nil,
                    limit: pageLimit
                )
            )
            guard try await shouldContinue() else { return nil }
            return SharedMediaLibraryPresentation.LinkScanPage(
                messages: page.messages.map {
                    SharedMediaLibraryPresentation.LinkScanRecord(
                        messageIdHex: $0.messageIdHex,
                        kind: $0.kind,
                        content: $0.deleted ? "" : $0.plaintext,
                        timelineAt: $0.timelineAt,
                        isLinkEligible: SharedMediaLibraryPresentation.isLinkEligibleMessage(
                            kind: $0.kind,
                            tags: $0.tags
                        ),
                        markdown: $0.deleted ? nil : $0.contentTokens
                    )
                },
                hasMoreBefore: page.hasMoreBefore
            )
        }
    }

    /// Every chunk revalidates the opaque reference against current visibility.
    func attachmentData(accountRef: String, groupID: String,
                        target: AttachmentLocalTargetFfi, previewByteLimit: Int? = nil) async throws -> Data? {
        let assets = try await marmot.attachmentLocalAssets(accountRef: accountRef,
            groupIdHex: groupID, targets: [target])
        guard let asset = assets.first, let reference = asset.reference else { return nil }
        guard asset.byteCount <= 512 * 1024 * 1024 else { throw AttachmentReadError.tooLarge }
        if let previewByteLimit, asset.byteCount > previewByteLimit {
            throw AttachmentReadError.previewLimitExceeded(byteCount: Int(asset.byteCount))
        }
        return try await RetainedAttachmentReader.read(byteCount: asset.byteCount) { [marmot] offset, limit in
            try await marmot.readAttachmentAsset(accountRef: accountRef,
                reference: reference, offset: offset, limit: limit)
        }
    }
}

nonisolated enum AttachmentReadError: Error, Equatable {
    case previewLimitExceeded(byteCount: Int?)
    case stale
    case tooLarge
    case unavailable
    /// MDK parked the download until the device has room; an explicit Retry readmits it.
    case storageBlocked
}

/// Why a host load asks MDK for an attachment that has no retained bytes yet.
nonisolated enum AttachmentDemand: Hashable, Sendable {
    /// Visibility or policy prefetch. Never escalates to explicit work.
    case automatic
    /// An ordinary tap. Joins or promotes the current source without resetting its
    /// retry budget, backoff or deadline, and never re-arms failed, cancelled or removed work.
    case explicit
    /// The deliberate Retry offered after a failure. Re-arms terminal work.
    case retry

    /// A tap on an attachment that is showing its failure/Retry state is the deliberate Retry.
    static func userTap(afterFailure: Bool) -> AttachmentDemand {
        afterFailure ? .retry : .explicit
    }

    var isUserInitiated: Bool { self != .automatic }

    /// Only a failed user-initiated load shows the Retry state. An automatic failure leaves the
    /// next tap an ordinary explicit request, so it can surface a terminal source without re-arming it.
    var failureOffersRetry: Bool { isUserInitiated }

    /// Records the demand with MDK and returns whether transfer state is worth awaiting.
    /// A returned reference is intent, not readiness.
    func record(accountRef: String, groupID: String, target: AttachmentLocalTargetFfi,
                with requester: some AttachmentDemandRequesting) async throws -> Bool {
        switch self {
        case .automatic:
            let request = try await requester.requestAutomaticAttachment(accountRef: accountRef,
                groupIdHex: groupID, target: target)
            return AttachmentAcquisitionPresentation.canAwait(request.status.state)
        case .explicit:
            return try await requester.requestExplicitAttachment(accountRef: accountRef,
                groupIdHex: groupID, target: target) != nil
        case .retry:
            return try await requester.downloadAttachmentAgain(accountRef: accountRef,
                groupIdHex: groupID, target: target) != nil
        }
    }
}

/// The MDK attachment-demand calls, narrowed so demand routing can be tested without a runtime.
nonisolated protocol AttachmentDemandRequesting: Sendable {
    func requestAutomaticAttachment(accountRef: String, groupIdHex: String,
                                    target: AttachmentLocalTargetFfi) async throws -> AutomaticAttachmentRequestFfi
    func requestExplicitAttachment(accountRef: String, groupIdHex: String,
                                   target: AttachmentLocalTargetFfi) async throws -> String?
    func downloadAttachmentAgain(accountRef: String, groupIdHex: String,
                                 target: AttachmentLocalTargetFfi) async throws -> String?
}

extension Marmot: AttachmentDemandRequesting {}

extension MarmotClient {
    /// Checks MDK's opaque original-slot authorization, fetching the attachment
    /// if MDK does not currently retain it locally. Both byte reads and
    /// streaming playback go through this single authorization step so revoked
    /// or removed slots can never read cached plaintext.
    private func resolveLocalOrFetchedAsset(
        accountRef: String,
        groupID: String,
        target: AttachmentLocalTargetFfi,
        demand: AttachmentDemand
    ) async throws -> (asset: AttachmentLocalAssetFfi, reference: String, wasLocalHit: Bool) {
        func localAsset() async throws -> (AttachmentLocalAssetFfi, String)? {
            let assets = try await marmot.attachmentLocalAssets(
                accountRef: accountRef,
                groupIdHex: groupID,
                targets: [target]
            )
            guard let asset = assets.first, let ref = asset.reference else { return nil }
            return (asset, ref)
        }
        if let (asset, ref) = try await localAsset() {
            return (asset, ref, true)
        }
        try await fetchAttachment(accountRef: accountRef, groupID: groupID, target: target, demand: demand)
        guard let (asset, ref) = try await localAsset() else { throw AttachmentReadError.stale }
        return (asset, ref, false)
    }

    /// `onLocalHit` receives the elapsed milliseconds of a successful retained-byte read.
    func acquireAttachmentData(accountRef: String, groupID: String, target: AttachmentLocalTargetFfi,
                               demand: AttachmentDemand, previewByteLimit: Int? = nil,
                               onLocalHit: (@Sendable (UInt64) -> Void)? = nil,
                               onVerification: (@Sendable (AttachmentVerificationFfi?) -> Void)? = nil) async throws -> Data {
        let localReadStartedAt = ContinuousClock.now
        let (asset, assetRef, wasLocalHit) = try await resolveLocalOrFetchedAsset(
            accountRef: accountRef,
            groupID: groupID,
            target: target,
            demand: demand
        )
        onVerification?(asset.verification)
        guard asset.byteCount <= 512 * 1024 * 1024 else { throw AttachmentReadError.tooLarge }
        if let previewByteLimit, asset.byteCount > previewByteLimit {
            throw AttachmentReadError.previewLimitExceeded(byteCount: Int(asset.byteCount))
        }
        let data = try await RetainedAttachmentReader.read(byteCount: asset.byteCount) { [marmot] offset, limit in
            try await marmot.readAttachmentAsset(
                accountRef: accountRef,
                reference: assetRef,
                offset: offset,
                limit: limit
            )
        }
        if wasLocalHit {
            onLocalHit?(ProductAnalyticsRecorder.elapsedMilliseconds(from: localReadStartedAt, to: .now))
        }
        return data
    }

    /// Streams a retained attachment directly into its `.complete`-protected
    /// playback cache file (one copy on disk, constant RAM) without creating an
    /// intermediate mapped file copy. Always verifies MDK's opaque original-slot
    /// authorization before consulting or writing the playback cache.
    func acquireAttachmentPlaybackFile(
        accountRef: String,
        groupID: String,
        target: AttachmentLocalTargetFfi,
        demand: AttachmentDemand,
        reference: MediaAttachmentReferenceFfi,
        producerGeneration: Int,
        cachesDirectory: URL? = nil,
        onLocalHit: (@Sendable (UInt64) -> Void)? = nil,
        onVerification: (@Sendable (AttachmentVerificationFfi?) -> Void)? = nil
    ) async throws -> URL {
        let localReadStartedAt = ContinuousClock.now
        let (asset, assetRef, wasLocalHit) = try await resolveLocalOrFetchedAsset(
            accountRef: accountRef,
            groupID: groupID,
            target: target,
            demand: demand
        )
        onVerification?(asset.verification)
        if let cached = await MessageMediaCache.validCachedFileURL(
            for: reference,
            cachesDirectory: cachesDirectory
        ) {
            if wasLocalHit {
                onLocalHit?(ProductAnalyticsRecorder.elapsedMilliseconds(from: localReadStartedAt, to: .now))
            }
            return cached
        }
        let url = try await MessageMediaCache.streamAndStore(
            for: reference,
            byteCount: asset.byteCount,
            cachesDirectory: cachesDirectory,
            producerGeneration: producerGeneration
        ) { [marmot] offset, limit in
            try await marmot.readAttachmentAsset(
                accountRef: accountRef,
                reference: assetRef,
                offset: offset,
                limit: limit
            )
        }
        if wasLocalHit {
            onLocalHit?(ProductAnalyticsRecorder.elapsedMilliseconds(from: localReadStartedAt, to: .now))
        }
        return url
    }

    /// Asks MDK for an attachment and returns once it holds the bytes, without reading them.
    func fetchAttachment(accountRef: String, groupID: String, target: AttachmentLocalTargetFfi,
                         demand: AttachmentDemand) async throws {
        guard try await demand.record(accountRef: accountRef, groupID: groupID, target: target, with: marmot) else {
            throw AttachmentReadError.unavailable
        }
        let subscription = try await marmot.subscribeAttachmentTransfers(accountRef: accountRef,
            groupIdHex: groupID, targets: [target])
        try await withTaskCancellationHandler {
            defer { subscription.cancel() }
            while let snapshot = try await subscription.next() {
                try Task.checkCancellation()
                guard let current = snapshot.items.first else { throw AttachmentReadError.unavailable }
                switch current.state {
                case .ready:
                    return
                case .unavailable, .cancelled, .removed, .cleanedBySetting, .failed, .policyBlocked, .paused,
                     .previouslyAcquiredUnavailable, .completedUnretained, .retryExhausted, .notRequested:
                    throw AttachmentReadError.unavailable
                case .storageBlocked:
                    throw AttachmentReadError.storageBlocked
                default: break
                }
            }
            throw AttachmentReadError.unavailable
        } onCancel: {
            subscription.cancel()
        }
    }
}

nonisolated enum RetainedAttachmentReader {
    static let chunkSizeBytes: UInt32 = 1024 * 1024
    static let mappedReadThresholdBytes: UInt64 = 4 * 1024 * 1024

    @concurrent
    static func read(byteCount: UInt64,
                     mappedThreshold: UInt64 = mappedReadThresholdBytes,
                     mappedDirectory: URL = PickedMediaFile.defaultDirectory,
                     chunk: @Sendable (UInt64, UInt32) async throws -> AttachmentLocalBytesFfi) async throws -> Data {
        guard byteCount <= 512 * 1024 * 1024 else { throw AttachmentReadError.tooLarge }
        if byteCount > mappedThreshold {
            do {
                return try await PickedMediaFile.mappedData(
                    expectedSize: byteCount,
                    in: mappedDirectory
                ) { offset in
                    let next = try await chunk(offset, chunkSizeBytes)
                    guard next.available else { throw AttachmentReadError.stale }
                    return next.bytes
                }
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                throw AttachmentReadError.stale
            } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                throw AttachmentReadError.storageBlocked
            }
        }
        var data = Data()
        data.reserveCapacity(Int(byteCount))
        while true {
            try Task.checkCancellation()
            let next = try await chunk(UInt64(data.count), chunkSizeBytes)
            guard next.available else { throw AttachmentReadError.stale }
            if next.bytes.isEmpty {
                guard UInt64(data.count) == byteCount else { throw AttachmentReadError.stale }
                return data
            }
            guard UInt64(data.count) + UInt64(next.bytes.count) <= byteCount else { throw AttachmentReadError.stale }
            data.append(next.bytes)
        }
    }
}

extension MarmotClient {
    /// Reply previews omit the original source event ID. Resolve their original slot locally.
    func resolveAttachmentTarget(accountRef: String, groupID: String,
                                 hint: AttachmentSourceHint) async throws -> AttachmentLocalTargetFfi {
        guard let target = try await findAttachmentTarget(accountRef: accountRef, groupID: groupID, hint: hint) else {
            throw AttachmentReadError.unavailable
        }
        return target
    }

    /// A completed history scan can establish absence. An interrupted lookup cannot.
    func findAttachmentTarget(accountRef: String, groupID: String,
                              hint: AttachmentSourceHint) async throws -> AttachmentLocalTargetFfi? {
        var cursor: AttachmentHistoryCursor?
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        repeat {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AttachmentReadError.unavailable }
            let result = try await marmot.attachmentHistoryPage(accountRef: accountRef,
                groupIdHex: groupID, limit: 100, cursor: cursor)
            guard case .page(let page) = result else { throw AttachmentReadError.stale }
            for entry in page.entries where entry.messageIdHex == hint.messageID {
                if case .accepted(let index, _) = entry.attachment, index == hint.slot {
                    return AttachmentLocalTargetFfi(messageIdHex: entry.messageIdHex,
                        sourceMessageIdHex: entry.sourceMessageIdHex, attachmentIndex: index)
                }
            }
            guard page.hasMore else { return nil }
            guard let next = page.nextCursor else { throw AttachmentReadError.unavailable }
            cursor = next
        } while true
    }
}

nonisolated enum AttachmentAcquisitionPresentation {
    static func canAwait(_ state: AttachmentTransferStateFfi) -> Bool {
        switch state {
        case .queued, .downloading, .verifyingCiphertext, .decrypting, .verifyingPlaintext,
             .ready, .retryScheduled: true
        case .unavailable, .notRequested, .paused, .failed, .policyBlocked, .cancelled, .removed,
             .previouslyAcquiredUnavailable, .completedUnretained, .retryExhausted, .storageBlocked,
             .cleanedBySetting: false
        }
    }
}
