import SwiftUI
import MarmotKit

extension EnvironmentValues {
    /// False where MDK holds a chat's avatars (an ended membership, a blocked
    /// peer): a request would have MDK fetch them, so show only stored bytes.
    @Entry var requestsAvatars = true

    /// Group ID of the surrounding chat surface when not passed explicitly.
    @Entry var avatarGroupIdHex: String? = nil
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
        if current.isManuallyRevealed {
            if let url = current.fallbackRemoteURL, let owner = current.ownerAccountIdHex,
               let cached = RemoteAvatarImageLoader.cachedImage(
                   for: url,
                   maxPixelSize: current.maxPixelSize,
                   viewerAccountRef: account,
                   profileAccountIdHex: owner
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
        readAssets: (String, [String], UInt64) async throws -> [AvatarBytesFfi],
        decodeImage: (Data, Int) async -> UIImage? = { data, maxPixelSize in
            await RemoteImageDecoder.downsampledImage(from: data, maxPixelSize: maxPixelSize, scale: 1)
        },
        isCurrent: () -> Bool = { true }
    ) async throws -> LoadResult? {
        let cache = cache ?? .shared
        if asset.availability == .ready,
           let reference = asset.reference,
           let image = cache.image(
               account: account,
               generation: generation,
               reference: reference,
               revision: asset.contentRevision,
               maxPixelSize: maxPixelSize
           ) {
            return LoadResult(reference: reference, revision: asset.contentRevision, image: image)
        }
        var available = asset
        if requestsAssets {
            // Register visible demand only. Acquisition completes through projection updates.
            let assets = try await requestAssets(account, [asset.target])
            try Task.checkCancellation()
            guard isCurrent(), let first = assets.first else { return nil }
            available = first
        }
        guard available.availability == .ready || available.availability == .stale,
              let reference = available.reference
        else { return nil }
        if let image = cache.image(
            account: account,
            generation: generation,
            reference: reference,
            revision: available.contentRevision,
            maxPixelSize: maxPixelSize
        ) {
            return LoadResult(reference: reference, revision: available.contentRevision, image: image)
        }
        let bytes = try await readAssets(account, [reference], 16 * 1024 * 1024)
        try Task.checkCancellation()
        guard let result = bytes.first, !result.deferred, !result.bytes.isEmpty else { return nil }
        let image = await decodeImage(result.bytes, maxPixelSize)
        try Task.checkCancellation()
        guard isCurrent(), let image else { return nil }
        cache.insert(
            image,
            account: account,
            generation: generation,
            reference: result.reference,
            revision: result.contentRevision,
            maxPixelSize: maxPixelSize
        )
        return LoadResult(reference: result.reference, revision: result.contentRevision, image: image)
    }

    private func load(_ current: Request) async {
        if image(for: current) == nil { rendered = nil }
        guard current.allowsAvatar,
              current.runtimeReady, !current.erasing, let account = current.account else {
            return
        }
        do {
            if let asset = current.asset,
               let resolved = try await Self.resolveImage(
                   asset: asset,
                   account: account,
                   generation: current.generation,
                   maxPixelSize: current.maxPixelSize,
                   requestsAssets: current.requestsAssets,
                   requestAssets: { accountRef, targets in
                       let client = try appState.currentMarmotClient()
                       return try await client.marmot.requestAvatarAssets(accountRef: accountRef, targets: targets)
                   },
                   readAssets: { accountRef, references, maxBytes in
                       let client = try appState.currentMarmotClient()
                       return try await client.marmot.readAvatarAssets(accountRef: accountRef, references: references, maxBytes: maxBytes)
                   },
                   isCurrent: { request == current && !AvatarCacheErasure.isInProgress }
               ) {
                rendered = Rendered(
                    request: current,
                    reference: resolved.reference,
                    revision: resolved.revision,
                    image: resolved.image
                )
                return
            }

            // Explicit tap-to-load fallback when MDK holds automatic avatar fetches
            // (for example under Lockdown Mode with `.restricted` network class).
            guard current.isManuallyRevealed, current.requestsAssets else { return }
            let client = try appState.currentMarmotClient()
            if let url = current.fallbackRemoteURL, let owner = current.ownerAccountIdHex {
                let image = try await RemoteAvatarImageLoader.image(
                    for: url,
                    maxPixelSize: current.maxPixelSize,
                    scale: 1,
                    viewerAccountRef: account,
                    profileAccountIdHex: owner,
                    fetch: { url in
                        try await client.downloadProfileImage(
                            accountRef: account,
                            profileAccountIdHex: owner,
                            url: url.absoluteString,
                            maxBytes: UInt64(RemoteImageFetch.maximumImageBytes)
                        )
                    }
                )
                guard !Task.isCancelled, request == current, !AvatarCacheErasure.isInProgress else { return }
                rendered = Rendered(
                    request: current,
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
                guard !Task.isCancelled, request == current, !AvatarCacheErasure.isInProgress else { return }
                rendered = Rendered(
                    request: current,
                    reference: "group:\(hash)",
                    revision: 0,
                    image: image
                )
            }
        } catch {
            // A current placeholder is preferable to a stale source or a second HTTP path.
        }
    }
}
