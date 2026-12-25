import SwiftUI
import MarmotKit

extension EnvironmentValues {
    /// False where MDK holds a chat's avatars (an ended membership, a blocked
    /// peer): a request would have MDK fetch them, so show only stored bytes.
    @Entry var requestsAvatars = true

    /// Group ID of the surrounding chat surface when not passed explicitly.
    @Entry var avatarGroupIdHex: String? = nil
}

/// Pure decision helper for when `NativeAvatarBubble` should run the explicit
/// MDK profile/group download fallback (`downloadProfileImage` /
/// `downloadGroupBlossomImage`) because MDK's automatic fetch policy held the
/// asset while the host scope or an explicit tap permits loading it.
nonisolated enum AvatarExplicitFallbackPolicy {
    /// True only for mixed scopes that MDK's shared `senderAudience` cannot
    /// represent independently:
    /// - Avatars `.acceptedChats` + Attachments `.contacts` (MDK uses `.trustedOnly`,
    ///   so non-contact avatars are `.heldForPolicy`).
    /// - Avatars `.contacts` + Attachments `.acceptedChats` (MDK uses `remoteAvatars = .never`
    ///   to prevent non-contact avatar leaks, so contact avatars are `.heldForPolicy`).
    /// Default `(.acceptedChats, .acceptedChats)` returns `false` so MDK's
    /// `TrustedServersOnly` host policy is preserved unless the user taps.
    static func usesMixedAvatarFallback(
        avatarScope: MediaAutoLoadScope,
        attachmentScope: MediaAutoLoadScope
    ) -> Bool {
        (avatarScope == .acceptedChats && attachmentScope == .contacts)
            || (avatarScope == .contacts && attachmentScope == .acceptedChats)
    }

    /// Request-key slice for mixed-scope fallback. Non-mixed scopes zero out
    /// reconciliation, connectivity, and permission revision so default-scope
    /// avatar loads are never dropped or restarted by unrelated policy syncs.
    struct MixedFallbackTaskState: Hashable, Sendable {
        let usesMixedAvatarFallback: Bool
        let policyReconciled: Bool
        let isOnline: Bool
        let permissionRevision: UInt64

        init(
            usesMixedAvatarFallback: Bool,
            policyReconciled: Bool,
            isOnline: Bool,
            permissionRevision: UInt64
        ) {
            self.usesMixedAvatarFallback = usesMixedAvatarFallback
            self.policyReconciled = usesMixedAvatarFallback && policyReconciled
            self.isOnline = usesMixedAvatarFallback && isOnline
            self.permissionRevision = usesMixedAvatarFallback ? permissionRevision : 0
        }
    }

    static func shouldFetchExplicitly(
        allowsAvatar: Bool,
        requestsAssets: Bool,
        isManuallyRevealed: Bool,
        asset: AvatarAssetFfi?,
        hasFallbackSource: Bool,
        usesMixedAvatarFallback: Bool,
        policyReconciled: Bool,
        isOnline: Bool
    ) -> Bool {
        guard allowsAvatar, requestsAssets, hasFallbackSource else { return false }
        if asset?.acquisition == .heldForBlockedAccount || asset?.acquisition == .blocked {
            return false
        }
        if isManuallyRevealed {
            return true
        }
        return usesMixedAvatarFallback
            && policyReconciled
            && isOnline
            && asset?.acquisition == .heldForPolicy
    }

    /// True when MDK holds an uncached avatar under automatic fetch policy
    /// (`.heldForPolicy`), mixed-scope automatic fallback is not active, and a
    /// manual tap can load it via `shouldFetchExplicitly(isManuallyRevealed: true)`.
    static func needsManualReveal(
        allowsAvatar: Bool,
        requestsAssets: Bool,
        isManuallyRevealed: Bool,
        asset: AvatarAssetFfi?,
        hasFallbackSource: Bool,
        usesMixedAvatarFallback: Bool
    ) -> Bool {
        guard allowsAvatar,
              requestsAssets,
              !isManuallyRevealed,
              !usesMixedAvatarFallback,
              hasFallbackSource,
              let asset,
              asset.acquisition == .heldForPolicy,
              asset.availability != .ready,
              asset.availability != .stale
        else { return false }
        return true
    }
}

/// Pixels are transient UI state; MDK owns source selection, acquisition and storage.
struct NativeAvatarBubble: View {
    @Environment(AppState.self) private var appState
    @Environment(\.requestsAvatars) private var requestsAvatars
    @Environment(\.avatarGroupIdHex) private var environmentGroupIdHex
    let seed: String
    let title: String
    let asset: AvatarAssetFfi?
    var maxPixelSize = NativeAvatarImageCache.thumbnailPixelSize
    var ownerAccountIdHex: String? = nil
    var groupIdHex: String? = nil
    var isManuallyRevealed = false
    var fallbackRemoteURL: URL? = nil
    var fallbackImageHashHex: String? = nil
    @State private var lockdownMode = LockdownModeStore.shared
    @State private var mediaAutoDownload = MediaAutoDownloadStore.shared
    @State private var rendered: Rendered?

    private struct Request: Hashable {
        let account: String?
        let generation: Int
        let asset: AvatarAssetFfi?
        let erasing: Bool
        let runtimeReady: Bool
        let erasureGeneration: Int
        let maxPixelSize: Int
        let requestsAssets: Bool
        let allowsAvatar: Bool
        let isManuallyRevealed: Bool
        let mixedFallback: AvatarExplicitFallbackPolicy.MixedFallbackTaskState
        let ownerAccountIdHex: String?
        let groupIdHex: String?
        let fallbackRemoteURL: URL?
        let fallbackImageHashHex: String?
    }

    private struct Rendered {
        let request: Request
        let reference: String
        let revision: UInt64
        let image: UIImage
    }

    private var resolvedOwnerAccountIdHex: String? {
        Hex.normalized32Bytes(ownerAccountIdHex)
            ?? Hex.normalized32Bytes(seed)
            ?? NostrProfileReference.pubkeyHex(fromBech32: seed)
    }

    private var resolvedGroupIdHex: String? {
        groupIdHex ?? environmentGroupIdHex
    }

    private var request: Request {
        let viewerRef = appState.activeAccountRef
        let viewerIdHex = appState.activeAccount?.accountIdHex
        let resolvedOwner = resolvedOwnerAccountIdHex
        let resolvedGroup = resolvedGroupIdHex
        let revealed = isManuallyRevealed
            || appState.avatarManualReveals.isChatRevealed(account: viewerRef, groupIdHex: resolvedGroup)
            || appState.avatarManualReveals.isProfileRevealed(account: viewerRef, profileAccountIdHex: resolvedOwner)
        let allowsAvatar = lockdownMode.allowsAvatar(
            viewerAccountKey: viewerRef,
            viewerAccountIdHex: viewerIdHex,
            ownerAccountIdHex: resolvedOwner,
            isManuallyRevealed: revealed
        )
        let usesMixedFallback = AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(
            avatarScope: lockdownMode.avatarScope,
            attachmentScope: lockdownMode.attachmentScope
        )
        let mixedFallback = AvatarExplicitFallbackPolicy.MixedFallbackTaskState(
            usesMixedAvatarFallback: usesMixedFallback,
            policyReconciled: usesMixedFallback ? appState.isAttachmentPolicyReconciled : false,
            isOnline: usesMixedFallback ? mediaAutoDownload.isOnline : false,
            permissionRevision: usesMixedFallback ? mediaAutoDownload.permissionRevision : 0
        )
        return Request(
            account: viewerRef,
            generation: appState.runtimeGeneration,
            asset: asset,
            erasing: appState.isErasingAppData || AvatarCacheErasure.isInProgress,
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork,
            erasureGeneration: AvatarCacheErasure.generation,
            maxPixelSize: maxPixelSize,
            requestsAssets: requestsAvatars,
            allowsAvatar: allowsAvatar,
            isManuallyRevealed: revealed,
            mixedFallback: mixedFallback,
            ownerAccountIdHex: resolvedOwner,
            groupIdHex: resolvedGroup,
            fallbackRemoteURL: fallbackRemoteURL,
            fallbackImageHashHex: fallbackImageHashHex
        )
    }

    var body: some View {
        let current = request
        AvatarBubble(seed: seed, title: title,
                     pictureImage: image(for: current))
            .task(id: current) { await load(current) }
    }

    private func image(for current: Request) -> UIImage? {
        guard !current.erasing, current.allowsAvatar else { return nil }
        if let rendered,
           rendered.request.account == current.account,
           rendered.request.generation == current.generation,
           rendered.request.erasureGeneration == current.erasureGeneration {
            if rendered.request == current { return rendered.image }
            if current.asset?.availability == .ready || current.asset?.availability == .stale,
               current.asset?.reference == rendered.reference,
               current.asset?.contentRevision == rendered.revision { return rendered.image }
        }
        guard let account = current.account else { return nil }
        if let asset = current.asset,
           asset.availability == .ready || asset.availability == .stale,
           let reference = asset.reference {
            let cache = NativeAvatarImageCache.shared
            if let cached = cache.image(account: account, generation: current.generation, reference: reference,
                                        revision: asset.contentRevision, maxPixelSize: current.maxPixelSize)
                ?? cache.image(account: account, generation: current.generation, reference: reference,
                               revision: asset.contentRevision) {
                return cached
            }
        }
        let fallbackCacheProfile = current.ownerAccountIdHex ?? current.groupIdHex.map { "group:\($0)" }
        let hasFallbackSource = (current.fallbackRemoteURL != nil && fallbackCacheProfile != nil)
            || (current.groupIdHex != nil && current.fallbackImageHashHex?.isEmpty == false)
        let allowsFallbackCache = AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: current.allowsAvatar,
            requestsAssets: current.requestsAssets,
            isManuallyRevealed: current.isManuallyRevealed,
            asset: current.asset,
            hasFallbackSource: hasFallbackSource,
            usesMixedAvatarFallback: current.mixedFallback.usesMixedAvatarFallback,
            policyReconciled: current.mixedFallback.policyReconciled,
            isOnline: current.mixedFallback.isOnline
        )
        if allowsFallbackCache {
            if let url = current.fallbackRemoteURL, let cacheProfile = fallbackCacheProfile,
               let cached = RemoteAvatarImageLoader.cachedImage(
                   for: url,
                   maxPixelSize: current.maxPixelSize,
                   viewerAccountRef: account,
                   profileAccountIdHex: cacheProfile
               ) {
                return cached
            }
            if let groupId = current.groupIdHex,
               let hash = current.fallbackImageHashHex, !hash.isEmpty,
               let cached = GroupAvatarImageLoader.cachedImage(
                   for: GroupAvatarImageRequest(
                       accountRef: account,
                       groupIdHex: groupId,
                       imageHashHex: hash,
                       maxPixelSize: current.maxPixelSize
                   )
               ) {
                return cached
            }
        }
        return nil
    }

    struct LoadResult {
        let reference: String
        let revision: UInt64
        let image: UIImage
    }

    static func resolveImage(
        asset: AvatarAssetFfi,
        account: String,
        generation: Int,
        maxPixelSize: Int,
        cache: NativeAvatarImageCache? = nil,
        requestsAssets: Bool = true,
        requestAssets: (String, [String]) async throws -> [AvatarAssetFfi],
        readAssets: @escaping @MainActor (String, [String], UInt64) async throws -> [AvatarBytesFfi],
        decodeImage: @escaping @MainActor (Data, Int) async -> UIImage? = { data, maxPixelSize in
            await RemoteImageDecoder.downsampledImage(from: data, maxPixelSize: maxPixelSize, scale: 1)
        },
        isCurrent: () -> Bool = { true }
    ) async throws -> LoadResult? {
        try await resolveAsset(
            asset: asset,
            account: account,
            generation: generation,
            maxPixelSize: maxPixelSize,
            cache: cache,
            requestsAssets: requestsAssets,
            requestAssets: requestAssets,
            readAssets: readAssets,
            decodeImage: decodeImage,
            isCurrent: isCurrent
        ).result
    }

    // Prevent Swift 6.4.2 (Xcode 27.2) from inlining the full async avatar
    // pipeline into `load(_:)`, which crashes `SimplifyCFG::tryJumpThreading`
    // (`SIL/BorrowUtils.swift:551`) when archiving `Release-Staging`.
    @inline(never)
    static func resolveAsset(
        asset: AvatarAssetFfi,
        account: String,
        generation: Int,
        maxPixelSize: Int,
        cache: NativeAvatarImageCache? = nil,
        ownerAccountIdHex: String? = nil,
        isManuallyRevealed: Bool = false,
        requestsAssets: Bool = true,
        requestAssets: (String, [String]) async throws -> [AvatarAssetFfi],
        readAssets: @escaping @MainActor (String, [String], UInt64) async throws -> [AvatarBytesFfi],
        decodeImage: @escaping @MainActor (Data, Int) async -> UIImage? = { data, maxPixelSize in
            await RemoteImageDecoder.downsampledImage(from: data, maxPixelSize: maxPixelSize, scale: 1)
        },
        isCurrent: () -> Bool = { true }
    ) async throws -> (result: LoadResult?, latestAsset: AvatarAssetFfi) {
        let cache = cache ?? .shared
        guard !Task.isCancelled, cache.allowsLoading(), isCurrent() else { return (nil, asset) }
        if asset.availability == .ready,
           let reference = asset.reference,
           let image = cache.image(
               account: account,
               generation: generation,
               reference: reference,
               revision: asset.contentRevision,
               maxPixelSize: maxPixelSize
           ) {
            return (LoadResult(reference: reference, revision: asset.contentRevision, image: image), asset)
        }
        var available = asset
        if requestsAssets {
            // Register visible demand only. Acquisition completes through projection updates.
            let assets = try await requestAssets(account, [asset.target])
            try Task.checkCancellation()
            guard cache.allowsLoading(), isCurrent(), let first = assets.first else { return (nil, available) }
            available = first
        }
        guard available.availability == .ready || available.availability == .stale,
              let reference = available.reference
        else { return (nil, available) }
        if let image = cache.image(
            account: account,
            generation: generation,
            reference: reference,
            revision: available.contentRevision,
            maxPixelSize: maxPixelSize
        ) {
            return (LoadResult(reference: reference, revision: available.contentRevision, image: image), available)
        }
        let resolved = try await cache.load(
            account: account,
            generation: generation,
            reference: reference,
            revision: available.contentRevision,
            maxPixelSize: maxPixelSize,
            ownerAccountIdHex: ownerAccountIdHex,
            isManuallyRevealed: isManuallyRevealed,
            isCurrent: isCurrent
        ) {
            let bytes = try await readAssets(account, [reference], 16 * 1024 * 1024)
            try Task.checkCancellation()
            guard cache.allowsLoading(), let result = bytes.first, !result.deferred, !result.bytes.isEmpty else { return nil }
            let image = await decodeImage(result.bytes, maxPixelSize)
            try Task.checkCancellation()
            guard let image else { return nil }
            return LoadResult(reference: result.reference, revision: result.contentRevision, image: image)
        }
        try Task.checkCancellation()
        return (isCurrent() ? resolved : nil, available)
    }

    @inline(never)
    static func resolveOrFallback(
        asset: AvatarAssetFfi?,
        account: String,
        generation: Int,
        maxPixelSize: Int,
        cache: NativeAvatarImageCache? = nil,
        ownerAccountIdHex: String? = nil,
        allowsAvatar: Bool,
        requestsAssets: Bool,
        isManuallyRevealed: Bool,
        hasFallbackSource: Bool,
        usesMixedAvatarFallback: Bool,
        isCurrent: () -> Bool,
        isPolicyReconciled: () -> Bool,
        isOnline: () -> Bool,
        requestAssets: (String, [String]) async throws -> [AvatarAssetFfi],
        readAssets: @escaping @MainActor (String, [String], UInt64) async throws -> [AvatarBytesFfi],
        decodeImage: @escaping @MainActor (Data, Int) async -> UIImage? = { data, maxPixelSize in
            await RemoteImageDecoder.downsampledImage(from: data, maxPixelSize: maxPixelSize, scale: 1)
        },
        fetchFallback: () async throws -> LoadResult?
    ) async throws -> LoadResult? {
        var latestAsset = asset
        if let asset {
            let outcome = try await resolveAsset(
                asset: asset,
                account: account,
                generation: generation,
                maxPixelSize: maxPixelSize,
                cache: cache,
                ownerAccountIdHex: ownerAccountIdHex,
                isManuallyRevealed: isManuallyRevealed,
                requestsAssets: requestsAssets,
                requestAssets: requestAssets,
                readAssets: readAssets,
                decodeImage: decodeImage,
                isCurrent: isCurrent
            )
            latestAsset = outcome.latestAsset
            if let resolved = outcome.result {
                return resolved
            }
        }
        try Task.checkCancellation()
        guard isCurrent() else { return nil }
        guard AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: allowsAvatar,
            requestsAssets: requestsAssets,
            isManuallyRevealed: isManuallyRevealed,
            asset: latestAsset,
            hasFallbackSource: hasFallbackSource,
            usesMixedAvatarFallback: usesMixedAvatarFallback,
            policyReconciled: isPolicyReconciled(),
            isOnline: isOnline()
        ) else { return nil }
        let fallbackResult = try await fetchFallback()
        try Task.checkCancellation()
        guard isCurrent() else { return nil }
        return fallbackResult
    }

    private func load(_ current: Request) async {
        if image(for: current) == nil { rendered = nil }
        guard current.allowsAvatar,
              current.runtimeReady, !current.erasing, let account = current.account else {
            return
        }
        let fallbackCacheProfile = current.ownerAccountIdHex ?? current.groupIdHex.map { "group:\($0)" }
        let hasFallbackSource = (current.fallbackRemoteURL != nil && fallbackCacheProfile != nil)
            || (current.groupIdHex != nil && current.fallbackImageHashHex?.isEmpty == false)
        do {
            let resolved = try await Self.resolveOrFallback(
                asset: current.asset,
                account: account,
                generation: current.generation,
                maxPixelSize: current.maxPixelSize,
                ownerAccountIdHex: current.ownerAccountIdHex,
                allowsAvatar: current.allowsAvatar,
                requestsAssets: current.requestsAssets,
                isManuallyRevealed: current.isManuallyRevealed,
                hasFallbackSource: hasFallbackSource,
                usesMixedAvatarFallback: current.mixedFallback.usesMixedAvatarFallback,
                isCurrent: { request == current && !AvatarCacheErasure.isInProgress },
                isPolicyReconciled: { appState.isAttachmentPolicyReconciled },
                isOnline: { mediaAutoDownload.isOnline },
                requestAssets: { accountRef, targets in
                    let client = try appState.currentMarmotClient()
                    return try await client.marmot.requestAvatarAssets(accountRef: accountRef, targets: targets)
                },
                readAssets: { [appState, lockdownMode] accountRef, references, maxBytes in
                    // The first row can disappear while another waiter still needs these bytes.
                    // Check the shared scope and permission independently of that row's lifetime.
                    @MainActor func canRead() -> Bool {
                        !Task.isCancelled && appState.activeAccountRef == accountRef &&
                            appState.runtimeGeneration == current.generation &&
                            appState.canUseRuntimeForLocalForegroundWork &&
                            !appState.isErasingAppData && !AvatarCacheErasure.isInProgress &&
                            AvatarCacheErasure.generation == current.erasureGeneration &&
                            lockdownMode.allowsAvatar(
                                viewerAccountKey: accountRef,
                                viewerAccountIdHex: appState.activeAccount?.accountIdHex,
                                ownerAccountIdHex: current.ownerAccountIdHex,
                                isManuallyRevealed: current.isManuallyRevealed
                            )
                    }
                    guard canRead() else { throw CancellationError() }
                    let client = try appState.currentMarmotClient()
                    let bytes = try await client.marmot.readAvatarAssets(accountRef: accountRef, references: references, maxBytes: maxBytes)
                    guard canRead() else { throw CancellationError() }
                    return bytes
                },
                fetchFallback: {
                    try await fetchFallbackAvatar(
                        for: current,
                        account: account,
                        fallbackCacheProfile: fallbackCacheProfile
                    )
                }
            )
            if let resolved, !Task.isCancelled, request == current,
               rendered?.request != current || rendered?.reference != resolved.reference
                || rendered?.revision != resolved.revision || rendered?.image !== resolved.image {
                rendered = Rendered(
                    request: current,
                    reference: resolved.reference,
                    revision: resolved.revision,
                    image: resolved.image
                )
            }
        } catch {
            // A current placeholder is preferable to a stale source or a second HTTP path.
        }
    }

    @inline(never)
    private func fetchFallbackAvatar(
        for current: Request,
        account: String,
        fallbackCacheProfile: String?
    ) async throws -> LoadResult? {
        let client = try appState.currentMarmotClient()
        if let url = current.fallbackRemoteURL, let cacheProfile = fallbackCacheProfile {
            // Profile avatars pass the profile's pubkey so MDK enforces block checks;
            // multi-member group URL avatars have no single owner pubkey and route
            // through MDK's dial-safe downloader under the active account.
            let downloadProfileRef = current.ownerAccountIdHex
                ?? appState.activeAccount?.accountIdHex
                ?? account
            let image = try await RemoteAvatarImageLoader.image(
                for: url,
                maxPixelSize: current.maxPixelSize,
                scale: 1,
                viewerAccountRef: account,
                profileAccountIdHex: cacheProfile,
                fetch: { url in
                    try await client.downloadProfileImage(
                        accountRef: account,
                        profileAccountIdHex: downloadProfileRef,
                        url: url.absoluteString,
                        maxBytes: UInt64(RemoteImageFetch.maximumImageBytes)
                    )
                }
            )
            return LoadResult(
                reference: "remote:\(url.absoluteString)",
                revision: 0,
                image: image
            )
        } else if let groupId = current.groupIdHex,
                  let hash = current.fallbackImageHashHex, !hash.isEmpty {
            let image = try await GroupAvatarImageLoader.image(
                request: GroupAvatarImageRequest(
                    accountRef: account,
                    groupIdHex: groupId,
                    imageHashHex: hash,
                    maxPixelSize: current.maxPixelSize
                ),
                scale: 1,
                priority: .foreground,
                client: client
            )
            return LoadResult(
                reference: "group:\(hash)",
                revision: 0,
                image: image
            )
        }
        return nil
    }
}

extension NativeAvatarBubble {
    init(_ avatar: ChatAvatar, title: String) {
        self.init(
            seed: avatar.seed,
            title: title,
            asset: avatar.asset,
            ownerAccountIdHex: avatar.ownerAccountIdHex,
            groupIdHex: avatar.groupIdHex,
            fallbackRemoteURL: avatar.remoteURL,
            fallbackImageHashHex: avatar.imageHashHex
        )
    }
}
