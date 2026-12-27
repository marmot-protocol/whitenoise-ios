import Foundation
import Synchronization
import CryptoKit
import MarmotKit

/// Dedup key for an in-flight media download: a content-addressed media
/// reference normalized to lowercase hex.
struct MediaDownloadInFlightKey: Hashable {
    let version: EncryptedMediaVersionFfi
    let plaintextSha256: String
    let ciphertextSha256: String
    let nonceHex: String
    let target: AttachmentLocalTargetFfi?
    let demand: AttachmentDemand
    let previewByteLimit: Int?
    let sourceHint: AttachmentSourceHint?
    let scope: String

    init(reference: MediaAttachmentReferenceFfi, target: AttachmentLocalTargetFfi? = nil, demand: AttachmentDemand = .automatic, sourceHint: AttachmentSourceHint? = nil, scope: String = "", previewByteLimit: Int? = nil) {
        self.previewByteLimit = previewByteLimit
        self.sourceHint = sourceHint
        self.scope = scope
        self.target = target
        self.demand = demand
        self.version = reference.version
        self.plaintextSha256 = reference.plaintextSha256.lowercased()
        self.ciphertextSha256 = reference.ciphertextSha256.lowercased()
        self.nonceHex = reference.nonceHex.lowercased()
    }
}

/// Coalesces concurrent downloads of the same media reference so duplicate
/// thumbnail/gallery requests share one decrypt/download task.
@MainActor
final class MediaDownloadInFlightStore<Value: Sendable> {
    private struct Entry {
        let id: UUID
        let task: Task<Value, Error>
    }

    private var tasks: [MediaDownloadInFlightKey: Entry] = [:]

    func value(
        for key: MediaDownloadInFlightKey,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        if let entry = tasks[key] {
            return try await entry.task.value
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.clearTask(for: key, id: id) }
            return try await operation()
        }
        tasks[key] = Entry(id: id, task: task)
        return try await task.value
    }

    func cancelAndDrain() async {
        let pending = Array(tasks.values)
        pending.forEach { $0.task.cancel() }
        for entry in pending { _ = try? await entry.task.value }
    }

    private func clearTask(for key: MediaDownloadInFlightKey, id: UUID) {
        guard tasks[key]?.id == id else {
            return
        }
        tasks[key] = nil
    }
}

nonisolated enum MediaPlaintextHash {
    static func matches(_ data: Data, expectedSha256: String) async -> Bool {
        await digest(data) == expectedSha256.lowercased()
    }

    static func digest(_ data: Data) async -> String {
        // Runs on the path of a visible attachment load, so it must not queue at utility.
        await Task.detached(priority: .userInitiated) { sha256Hex(of: data) }.value
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

@MainActor
protocol ConversationMediaCacheAccessing {
    var producerGeneration: Int { get }
    func isCurrent(_ producerGeneration: Int) -> Bool
    func cachedData(for reference: MediaAttachmentReferenceFfi) async -> Data?
    func store(_ data: Data, for reference: MediaAttachmentReferenceFfi, producerGeneration: Int?) async
}

struct DefaultConversationMediaCache: ConversationMediaCacheAccessing {
    var producerGeneration: Int { MessageMediaCache.currentProducerEpoch() }

    func isCurrent(_ producerGeneration: Int) -> Bool {
        MessageMediaCache.isCurrent(producerGeneration)
    }

    func cachedData(for reference: MediaAttachmentReferenceFfi) async -> Data? {
        await MessageMediaCache.cachedData(for: reference)
    }

    func store(_ data: Data, for reference: MediaAttachmentReferenceFfi, producerGeneration: Int?) async {
        await MessageMediaCache.store(data, for: reference, producerGeneration: producerGeneration)
    }
}

/// Owns the conversation media download path: local-bytes/cache short-circuits,
/// then a deduplicated decrypt+download through Marmot with a write-back into the
/// decrypted-media cache. Extracted from `ConversationViewModel`; the group id and
/// active `AppState` are passed per call so this stays free of conversation state.
@MainActor
final class ConversationMediaDownloader {
    typealias DownloadMedia = @MainActor (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ messageIdHex: String,
        _ reference: MediaAttachmentReferenceFfi
    ) async throws -> MediaDownloadResultFfi

    typealias FetchAttachment = @MainActor (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ target: AttachmentLocalTargetFfi,
        _ demand: AttachmentDemand
    ) async throws -> Void

    typealias OpenAttachmentHandoff = @Sendable (
        _ marmot: Marmot,
        _ accountRef: String,
        _ groupIdHex: String,
        _ target: AttachmentLocalTargetFfi,
        _ control: MediaFileTransferControlFfi
    ) async throws -> AttachmentHandoffFfi?

    typealias AcquireAttachmentPlaybackFile = @MainActor (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ target: AttachmentLocalTargetFfi,
        _ demand: AttachmentDemand,
        _ reference: MediaAttachmentReferenceFfi,
        _ producerGeneration: Int,
        _ onLocalHit: (@Sendable (UInt64) -> Void)?,
        _ onVerification: (@Sendable (AttachmentVerificationFfi?) -> Void)?
    ) async throws -> URL

    private let inFlight = MediaDownloadInFlightStore<Data>()
    private let inFlightFetches = MediaDownloadInFlightStore<Void>()
    private let inFlightPlaybackFiles = MediaDownloadInFlightStore<URL>()
    private let attachmentSizes = MediaDownloadInFlightStore<Int?>()
    private let cache: ConversationMediaCacheAccessing
    private let downloadMedia: DownloadMedia
    private let fetchAttachment: FetchAttachment
    private let openAttachmentHandoff: OpenAttachmentHandoff
    private let acquireAttachmentPlaybackFile: AcquireAttachmentPlaybackFile
    private let locatorResolver: HostResolutionGuard.Resolver
    private let namesResolveThroughTor: @Sendable () -> Bool
    private(set) var verifiedKindByPlaintextHash: [String: AttachmentKindFfi] = [:]
    var onVerifiedKind: (@MainActor (String, AttachmentKindFfi) -> Void)?

    func verifiedKind(for media: MessageMediaAttachment) -> AttachmentKindFfi? {
        guard let hash = media.reference?.plaintextSha256.lowercased() else { return media.verifiedKind }
        return verifiedKindByPlaintextHash[hash] ?? media.verifiedKind
    }

    func recordVerifiedKind(_ kind: AttachmentKindFfi?, forPlaintextHash hash: String) {
        // Every read reports it, and each report redraws the conversation.
        guard let kind, kind != .unknown, verifiedKindByPlaintextHash[hash] != kind else { return }
        verifiedKindByPlaintextHash[hash] = kind
        onVerifiedKind?(hash, kind)
    }

    private func verificationRecorder(
        for reference: MediaAttachmentReferenceFfi
    ) -> @Sendable (AttachmentVerificationFfi?) -> Void {
        { [weak self, hash = reference.plaintextSha256.lowercased()] verification in
            guard let kind = verification?.kind, kind != .unknown else { return }
            Task { @MainActor [weak self] in
                self?.recordVerifiedKind(kind, forPlaintextHash: hash)
            }
        }
    }

    init(
        cache: ConversationMediaCacheAccessing? = nil,
        locatorResolver: @escaping HostResolutionGuard.Resolver = HostResolutionGuard.systemResolver,
        namesResolveThroughTor: @escaping @Sendable () -> Bool = { HostNetworkRoute.resolvesNamesThroughTor() },
        downloadMedia: @escaping DownloadMedia = { client, accountRef, groupIdHex, messageIdHex, reference in
            try await client.downloadMedia(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                messageIdHex: messageIdHex,
                reference: reference
            )
        },
        fetchAttachment: @escaping FetchAttachment = { client, accountRef, groupIdHex, target, demand in
            try await client.fetchAttachment(
                accountRef: accountRef,
                groupID: groupIdHex,
                target: target,
                demand: demand
            )
        },
        openAttachmentHandoff: @escaping OpenAttachmentHandoff = { marmot, accountRef, groupIdHex, target, control in
            try await marmot.openAttachmentHandoff(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                target: target,
                control: control
            )
        },
        acquireAttachmentPlaybackFile: @escaping AcquireAttachmentPlaybackFile = { client, accountRef, groupIdHex, target, demand, reference, producerGeneration, onLocalHit, onVerification in
            try await client.acquireAttachmentPlaybackFile(
                accountRef: accountRef,
                groupID: groupIdHex,
                target: target,
                demand: demand,
                reference: reference,
                producerGeneration: producerGeneration,
                onLocalHit: onLocalHit,
                onVerification: onVerification
            )
        }
    ) {
        self.cache = cache ?? DefaultConversationMediaCache()
        self.locatorResolver = locatorResolver
        self.namesResolveThroughTor = namesResolveThroughTor
        self.downloadMedia = downloadMedia
        self.fetchAttachment = fetchAttachment
        self.openAttachmentHandoff = openAttachmentHandoff
        self.acquireAttachmentPlaybackFile = acquireAttachmentPlaybackFile
    }

    private var isStopped = false
    private var handoffControls: [ObjectIdentifier: MediaFileTransferControlFfi] = [:]

    func stopAndDrain() async {
        isStopped = true
        handoffControls.values.forEach { $0.cancel() }
        async let sizes: Void = attachmentSizes.cancelAndDrain()
        async let fetches: Void = inFlightFetches.cancelAndDrain()
        async let playbackFiles: Void = inFlightPlaybackFiles.cancelAndDrain()
        await inFlight.cancelAndDrain()
        await sizes
        await fetches
        await playbackFiles
    }

    func resume() { isStopped = false }

    /// Admits a missing original slot under its automatic download policy. Returns the retained size without reading the file.
    @discardableResult
    func admitAutomaticAttachment(for media: MessageMediaAttachment, groupIdHex: String, appState: AppState?) async -> Int? {
        guard !isStopped, !Task.isCancelled else { return nil }
        if let data = media.localData { return data.count }
        guard let reference = media.reference, EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators),
              let appState, let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else { return nil }
        let generation = appState.runtimeGeneration
        let key = MediaDownloadInFlightKey(reference: reference, target: media.localTarget, sourceHint: media.sourceHint,
                                          scope: "\(account)/\(generation)/\(groupIdHex)")
        @MainActor func isCurrent() -> Bool {
            !Task.isCancelled && !self.isStopped && appState.activeAccountRef == account
                && appState.client === client && appState.runtimeGeneration == generation
        }
        let size = try? await attachmentSizes.value(for: key) {
            guard isCurrent() else { return nil }
            let target: AttachmentLocalTargetFfi
            if let original = media.localTarget { target = original }
            else if let hint = media.sourceHint {
                target = try await client.resolveAttachmentTarget(accountRef: account, groupID: groupIdHex, hint: hint)
            } else { return nil }
            @MainActor func retainedSize() async throws -> Int? {
                guard isCurrent() else { throw CancellationError() }
                let assets = try await client.marmot.attachmentLocalAssets(accountRef: account,
                    groupIdHex: groupIdHex, targets: [target])
                guard let asset = assets.first, asset.reference != nil else { return nil }
                self.recordVerifiedKind(asset.verification?.kind, forPlaintextHash: reference.plaintextSha256.lowercased())
                return Int(exactly: asset.byteCount)
            }
            if let size = try await retainedSize() { return size }
            guard isCurrent() else { return nil }
            try await client.fetchAttachment(accountRef: account, groupID: groupIdHex, target: target, demand: .automatic)
            return try await retainedSize()
        }
        return isCurrent() ? size : nil
    }

    /// Has MDK fetch an attachment ahead of its row. The bytes are not read
    /// here: the row's own load reads and verifies them. Returns false when
    /// MDK could not be asked yet.
    func fetchAhead(_ media: MessageMediaAttachment, groupIdHex: String, appState: AppState?) async -> Bool {
        guard media.localData == nil, let reference = media.reference,
              EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators),
              let target = media.localTarget else { return true }
        guard !isStopped, let appState, let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else { return false }
        try? await client.fetchAttachment(accountRef: account, groupID: groupIdHex, target: target, demand: .automatic)
        return true
    }

    func data(for media: MessageMediaAttachment, groupIdHex: String, appState: AppState?) async throws -> Data {
        guard !isStopped else { throw CancellationError() }
        if let localData = media.localData {
            if let limit = media.previewByteLimit, localData.count > limit {
                throw AttachmentReadError.previewLimitExceeded(byteCount: localData.count)
            }
            return localData
        }
        guard let reference = media.reference else {
            throw MediaDataError.missingReference
        }
        guard EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators) else {
            throw MediaDataError.unsafeLocator
        }
        return try await inFlight.value(
            for: MediaDownloadInFlightKey(reference: reference, target: media.localTarget, demand: media.demand,
                sourceHint: media.sourceHint, scope: "\(appState?.activeAccountRef ?? "")/\(appState?.runtimeGeneration ?? 0)/\(groupIdHex)",
                previewByteLimit: media.previewByteLimit)
        ) {
            // host_media_load: plaintext bytes from MDK, the host cache, or download.
            let recorder = appState?.productAnalytics
            let loadTiming = recorder?.beginTiming()
            let cacheTicket = recorder?.ticket()
            func recordCacheRead(_ milliseconds: UInt64) {
                recorder?.recordPerformance(.mediaCacheRead, milliseconds: milliseconds, ticket: cacheTicket)
            }
            var loadOutcome = HostPerformanceOutcomeFfi.failure
            defer { recorder?.recordStage(.mediaLoad, since: loadTiming, outcome: loadOutcome) }
            do {
                let target = try await self.resolveTarget(
                    for: media,
                    groupIdHex: groupIdHex,
                    appState: appState
                )
                if let target {
                    guard let appState, let account = appState.activeAccountRef else { throw MediaDataError.missingAccount }
                    let client = try appState.currentMarmotClient()
                    let data = try await client.acquireAttachmentData(
                        accountRef: account,
                        groupID: groupIdHex,
                        target: target,
                        demand: media.demand,
                        previewByteLimit: media.previewByteLimit,
                        onLocalHit: { [recorder, cacheTicket] milliseconds in
                            recorder?.recordPerformance(.mediaCacheRead, milliseconds: milliseconds, ticket: cacheTicket)
                        },
                        onVerification: self.verificationRecorder(for: reference)
                    )
                    try Task.checkCancellation()
                    guard !self.isStopped, appState.activeAccountRef == account, appState.client === client else {
                        throw CancellationError()
                    }
                    guard await MediaPlaintextHash.matches(data, expectedSha256: reference.plaintextSha256) else {
                        throw MediaDataError.plaintextHashMismatch
                    }
                    loadOutcome = .success
                    return data
                }
                // Without a retained slot there is no trusted length to bound a preview read.
                if media.previewByteLimit != nil { throw AttachmentReadError.previewLimitExceeded(byteCount: nil) }
                // A cache miss never grants new automatic network work. Source-scoped
                // MDK reads above own expiry, removal and acquisition history.
                guard media.demand.isUserInitiated else { throw AttachmentReadError.unavailable }
                let producerEpoch = self.cache.producerGeneration
                let cacheReadStartedAt = ContinuousClock.now
                if let cached = await self.cache.cachedData(for: reference),
                   await MediaPlaintextHash.matches(cached, expectedSha256: reference.plaintextSha256) {
                    recordCacheRead(ProductAnalyticsRecorder.elapsedMilliseconds(from: cacheReadStartedAt, to: .now))
                    try Task.checkCancellation()
                    guard !self.isStopped, self.cache.isCurrent(producerEpoch) else { throw CancellationError() }
                    loadOutcome = .success
                    return cached
                }
                guard let appState, let accountRef = appState.activeAccountRef else {
                    throw MediaDataError.missingAccount
                }
                let locatorResolver = self.locatorResolver
                let throughTor = self.namesResolveThroughTor()
                let locatorResolutionIsSafe = await Task.detached(priority: .utility) {
                    EncryptedMediaLocatorValidation.isSafeToDownload(
                        reference.locators,
                        namesResolveThroughTor: throughTor,
                        resolver: locatorResolver
                    )
                }.value
                guard locatorResolutionIsSafe else {
                    throw MediaDataError.unsafeLocator
                }
                let client = try appState.currentMarmotClient()
                // Row references already carry the real source_epoch, so the reference
                // is directly downloadable — no listMedia round-trip to recover it.
                guard let messageIdHex = media.localTarget?.messageIdHex
                    ?? media.sourceHint?.messageID
                    ?? media.ownerMessageIdHex,
                      !messageIdHex.isEmpty
                else {
                    throw AttachmentReadError.unavailable
                }
                let result = try await self.downloadMedia(
                    client,
                    accountRef,
                    groupIdHex,
                    messageIdHex,
                    reference
                )
                guard await MediaPlaintextHash.matches(
                    result.plaintext,
                    expectedSha256: reference.plaintextSha256
                ) else {
                    throw MediaDataError.plaintextHashMismatch
                }
                try Task.checkCancellation()
                guard !self.isStopped else { throw CancellationError() }
                guard appState.activeAccountRef == accountRef, appState.client === client else { throw CancellationError() }
                await self.cache.store(result.plaintext, for: reference, producerGeneration: producerEpoch)
                guard self.cache.isCurrent(producerEpoch) else { throw CancellationError() }
                loadOutcome = .success
                return result.plaintext
            } catch {
                throw self.handleMediaLoadError(
                    error,
                    media: media,
                    appState: appState,
                    loadOutcome: &loadOutcome
                )
            }
        }
    }

    /// Streams a retained attachment directly into its `.complete`-protected
    /// playback cache file so video playback requires only one copy on disk.
    func playbackFileURL(
        for media: MessageMediaAttachment,
        groupIdHex: String,
        appState: AppState?
    ) async throws -> URL {
        guard !isStopped else { throw CancellationError() }
        if let localData = media.localData {
            let producerEpoch = cache.producerGeneration
            guard let url = await MediaPlaybackFileStore.fileURL(
                for: media,
                data: localData,
                producerEpoch: producerEpoch
            ) else { throw AttachmentReadError.unavailable }
            return url
        }
        guard let reference = media.reference else { throw MediaDataError.missingReference }
        guard EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators) else {
            throw MediaDataError.unsafeLocator
        }
        let key = MediaDownloadInFlightKey(
            reference: reference,
            target: media.localTarget,
            demand: media.demand,
            sourceHint: media.sourceHint,
            scope: "\(appState?.activeAccountRef ?? "")/\(appState?.runtimeGeneration ?? 0)/\(groupIdHex)"
        )
        return try await inFlightPlaybackFiles.value(for: key) {
            let recorder = appState?.productAnalytics
            let loadTiming = recorder?.beginTiming()
            let cacheTicket = recorder?.ticket()
            var loadOutcome = HostPerformanceOutcomeFfi.failure
            defer { recorder?.recordStage(.mediaLoad, since: loadTiming, outcome: loadOutcome) }
            do {
                if let target = try await self.resolveTarget(
                    for: media,
                    groupIdHex: groupIdHex,
                    appState: appState
                ) {
                    guard let appState, let account = appState.activeAccountRef else {
                        throw MediaDataError.missingAccount
                    }
                    let client = try appState.currentMarmotClient()
                    let isCurrent: @MainActor () -> Bool = {
                        !self.isStopped && appState.activeAccountRef == account && appState.client === client
                    }
                    let url = try await self.writtenPlaybackFile(demand: media.demand, isCurrent: isCurrent) {
                        demand, producerEpoch in
                        try await self.acquireAttachmentPlaybackFile(
                            client,
                            account,
                            groupIdHex,
                            target,
                            demand,
                            reference,
                            producerEpoch,
                            { [recorder, cacheTicket] milliseconds in
                                recorder?.recordPerformance(.mediaCacheRead, milliseconds: milliseconds, ticket: cacheTicket)
                            },
                            self.verificationRecorder(for: reference)
                        )
                    }
                    try Task.checkCancellation()
                    guard isCurrent() else { throw CancellationError() }
                    loadOutcome = .success
                    return url
                }
                let producerEpoch = self.cache.producerGeneration
                let data = try await self.data(for: media, groupIdHex: groupIdHex, appState: appState)
                try Task.checkCancellation()
                guard let url = await MediaPlaybackFileStore.fileURL(
                    for: media,
                    data: data,
                    producerEpoch: producerEpoch
                ) else { throw AttachmentReadError.unavailable }
                loadOutcome = .success
                return url
            } catch {
                throw self.handleMediaLoadError(
                    error,
                    media: media,
                    appState: appState,
                    loadOutcome: &loadOutcome
                )
            }
        }
    }

    /// Clearing the cache outdates a file that is being written to it. That is
    /// usually about another message, so write it again. MDK checks each time
    /// whether this attachment may still be read.
    private func writtenPlaybackFile(
        demand: AttachmentDemand,
        isCurrent: @MainActor () -> Bool,
        write: (_ demand: AttachmentDemand, _ producerEpoch: Int) async throws -> URL
    ) async throws -> URL {
        var demand = demand
        for _ in 0..<3 {
            let producerEpoch = cache.producerGeneration
            do {
                let url = try await write(demand, producerEpoch)
                if cache.isCurrent(producerEpoch) { return url }
            } catch is MessageMediaCache.Cleared {}
            guard isCurrent(), !Task.isCancelled else { break }
            // The bytes are on the device by now. A second Retry could restart
            // a download the user has cancelled since.
            if demand == .retry { demand = .explicit }
        }
        throw CancellationError()
    }

    private func resolveTarget(
        for media: MessageMediaAttachment,
        groupIdHex: String,
        appState: AppState?
    ) async throws -> AttachmentLocalTargetFfi? {
        if let target = media.localTarget {
            return target
        }
        guard let hint = media.sourceHint,
              let appState,
              let account = appState.activeAccountRef
        else { return nil }
        let client = try appState.currentMarmotClient()
        return try await client.resolveAttachmentTarget(
            accountRef: account,
            groupID: groupIdHex,
            hint: hint
        )
    }

    private func handleMediaLoadError(
        _ error: Error,
        media: MessageMediaAttachment,
        appState: AppState?,
        loadOutcome: inout HostPerformanceOutcomeFfi
    ) -> Error {
        switch error {
        case is CancellationError:
            loadOutcome = .cancelled
        case AttachmentReadError.unavailable, AttachmentReadError.previewLimitExceeded,
             MarmotKitError.HeldForBlockedAccount:
            loadOutcome = .unavailable
        case AttachmentReadError.storageBlocked:
            loadOutcome = .unavailable
            // Automatic loads stay quiet; a tap explains why its Retry needs free space.
            if media.demand.isUserInitiated {
                appState?.present(.warning(
                    L10n.string("Not enough storage"),
                    message: L10n.string("Free up space on this device, then tap the attachment to try again.")
                ))
            }
        default:
            break
        }
        return error
    }

    /// MDK's leased plaintext copy of the item's original source slot, for the share
    /// sheet. Nil when MDK has no slot for it (an unsent draft) or does not hold this
    /// device's own send yet, so the caller exports the host's bytes. A slot MDK does
    /// not hold yet is otherwise acquired with the item's demand first; cancel only
    /// through `control`.
    func openHandoff(for media: MessageMediaAttachment, groupIdHex: String, appState: AppState?,
                     control: MediaFileTransferControlFfi) async throws -> AttachmentHandoffLease? {
        guard !isStopped else { throw CancellationError() }
        let source = AttachmentHandoffSource(media)
        guard source != .none else { return nil }
        let hostHasBytes = media.localData != nil
        guard let appState, let account = appState.activeAccountRef else { throw MediaDataError.missingAccount }
        let client = try appState.currentMarmotClient()
        let generation = appState.runtimeGeneration
        let marmot = client.marmot
        let openNativeHandoff = openAttachmentHandoff
        let releaser = LiveRuntimeHandoffReleaser { @MainActor [weak appState] in
            guard let live = appState?.client?.marmot, !live.storageIsClosed() else { return nil }
            return live
        }
        let isCurrent: @MainActor () -> Bool = {
            !self.isStopped
                && appState.activeAccountRef == account
                && appState.client === client
                && appState.runtimeGeneration == generation
        }
        let controlID = ObjectIdentifier(control)
        handoffControls[controlID] = control
        defer { handoffControls[controlID] = nil }
        do {
            let target: AttachmentLocalTargetFfi
            switch source {
            case .target(let slot):
                target = slot
            case .hint(let hint):
                do {
                    target = try await client.resolveAttachmentTarget(accountRef: account, groupID: groupIdHex, hint: hint)
                } catch AttachmentReadError.unavailable where hostHasBytes {
                    return nil
                }
            case .none:
                return nil
            }
            guard let lease = try await AttachmentHandoffOpening.open(
                handoff: {
                    try await AttachmentHandoffOpening.shielded(cancel: { control.cancel() }) {
                        () async throws -> AttachmentHandoffLease? in
                        guard let handoff = try await openNativeHandoff(
                            marmot, account, groupIdHex, target, control
                        ) else { return nil }
                        let lease = AttachmentHandoffLease(handoff, target: target, releaser: releaser)
                        try lease.protect()
                        return lease
                    }
                },
                hostHasBytes: hostHasBytes,
                acquire: {
                    guard !self.isStopped, !control.isCancelled() else { throw CancellationError() }
                    guard let reference = media.reference else { throw MediaDataError.missingReference }
                    guard EncryptedMediaLocatorValidation.isStaticallySafe(reference.locators) else {
                        throw MediaDataError.unsafeLocator
                    }
                    let key = MediaDownloadInFlightKey(
                        reference: reference,
                        target: target,
                        demand: media.demand,
                        sourceHint: media.sourceHint,
                        scope: "\(account)/\(generation)/\(groupIdHex)"
                    )
                    try await self.inFlightFetches.value(for: key) {
                        try Task.checkCancellation()
                        guard isCurrent() else { throw CancellationError() }
                        try await self.fetchAttachment(client, account, groupIdHex, target, media.demand)
                    }
                    guard !Task.isCancelled, !control.isCancelled(), isCurrent() else {
                        throw CancellationError()
                    }
                }
            ) else { return nil }
            guard !Task.isCancelled, !control.isCancelled(), isCurrent() else {
                lease.release()
                throw CancellationError()
            }
            return lease
        } catch {
            let failure = AttachmentHandoffOpening.failure(for: error, controlCancelled: control.isCancelled())
            if failure as? AttachmentHandoffFailure == .storageFull
                || (failure as? AttachmentReadError == .storageBlocked && media.demand.isUserInitiated)
            {
                appState.present(.warning(
                    L10n.string("Not enough storage"),
                    message: L10n.string("Free up space on this device, then tap the attachment to try again.")
                ))
            }
            throw failure
        }
    }

    enum MediaDataError: LocalizedError, Equatable {
        case missingReference
        case missingAccount
        case unsafeLocator
        case plaintextHashMismatch

        var errorDescription: String? {
            switch self {
            case .missingReference:
                return L10n.string("This attachment is not ready yet.")
            case .missingAccount:
                return L10n.string("No active account.")
            case .unsafeLocator:
                return L10n.string("This attachment uses an unsafe download location.")
            case .plaintextHashMismatch:
                return L10n.string("Attachment verification failed.")
            }
        }
    }
}
