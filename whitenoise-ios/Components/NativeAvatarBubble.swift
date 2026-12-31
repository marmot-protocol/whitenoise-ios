import SwiftUI
import MarmotKit

extension EnvironmentValues {
    /// False where MDK holds a chat's avatars (an ended membership, a blocked
    /// peer): a request would have MDK fetch them, so show only stored bytes.
    @Entry var requestsAvatars = true

    /// Group ID of the surrounding chat surface when not passed explicitly.
    @Entry var avatarGroupIdHex: String? = nil
}

extension AvatarAssetFfi {
    nonisolated var hasStoredImage: Bool {
        reference != nil && (availability == .ready || availability == .stale)
    }

    nonisolated var isBlockedForLoading: Bool {
        acquisition == .heldForBlockedAccount || acquisition == .blocked
    }

    /// The app also holds back demand for pending invites and restricted display scopes.
    /// Only a tap on the specific missing picture may turn that hold into approval.
    nonisolated func needsExplicitLoad(heldByHost: Bool) -> Bool {
        guard !target.isEmpty, availability == .missing, !isBlockedForLoading else { return false }
        return acquisition == .heldForPolicy || (heldByHost && (acquisition == .idle || acquisition == nil))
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
        let revealed = appState.avatarManualReveals.isChatRevealed(account: viewerRef, groupIdHex: resolvedGroup)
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
            ownerAccountIdHex: resolvedOwner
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
        return nil
    }

    struct LoadResult {
        let reference: String
        let revision: UInt64
        let image: UIImage
    }

    // Prevent Swift 6.4.2 (Xcode 27.2) from inlining the full async avatar
    // pipeline into `load(_:)`, which crashes `SimplifyCFG::tryJumpThreading`
    // (`SIL/BorrowUtils.swift:551`) when archiving `Release-Staging`.
    @inline(never)
    static func resolveImage(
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
    ) async throws -> LoadResult? {
        let cache = cache ?? .shared
        guard !Task.isCancelled, cache.allowsLoading(), isCurrent() else { return nil }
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
        if requestsAssets, !asset.isBlockedForLoading {
            // Register visible demand only. Acquisition completes through projection updates.
            let assets = try await requestAssets(account, [asset.target])
            try Task.checkCancellation()
            guard cache.allowsLoading(), isCurrent(), let first = assets.first, first.target == asset.target else { return nil }
            available = first
        }
        guard available.hasStoredImage,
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
            guard cache.allowsLoading(), let result = bytes.first, result.reference == reference,
                  !result.deferred, !result.bytes.isEmpty else { return nil }
            let image = await decodeImage(result.bytes, maxPixelSize)
            try Task.checkCancellation()
            guard let image else { return nil }
            return LoadResult(reference: result.reference, revision: result.contentRevision, image: image)
        }
        try Task.checkCancellation()
        return isCurrent() ? resolved : nil
    }

    private func load(_ current: Request) async {
        if image(for: current) == nil { rendered = nil }
        guard current.allowsAvatar,
              current.runtimeReady, !current.erasing, let account = current.account else {
            return
        }
        guard let asset = current.asset else { return }
        do {
            let resolved = try await Self.resolveImage(
                asset: asset,
                account: account,
                generation: current.generation,
                maxPixelSize: current.maxPixelSize,
                ownerAccountIdHex: current.ownerAccountIdHex,
                isManuallyRevealed: current.isManuallyRevealed,
                requestsAssets: current.requestsAssets,
                requestAssets: { accountRef, targets in
                    let client = try appState.currentMarmotClient()
                    return try await client.requestAvatarAssets(accountRef: accountRef, targets: targets)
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
                isCurrent: { request == current && !AvatarCacheErasure.isInProgress }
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
}

extension NativeAvatarBubble {
    init(_ avatar: ChatAvatar, title: String) {
        self.init(
            seed: avatar.seed,
            title: title,
            asset: avatar.asset,
            ownerAccountIdHex: avatar.ownerAccountIdHex,
            groupIdHex: avatar.groupIdHex
        )
    }
}

/// An identity in the current window always uses its opaque asset, including
/// a prepared placeholder. Only people outside the window use the directory.
struct ConversationMemberAvatar: View {
    let conversation: ConversationViewModel?
    let memberID: String
    let title: String
    let pictureURL: () -> URL?

    var body: some View {
        if let conversation, conversation.hasProfileAvatarProjection(for: memberID) {
            NativeAvatarBubble(seed: memberID, title: title, asset: conversation.profileAvatarAsset(for: memberID),
                               ownerAccountIdHex: memberID, groupIdHex: conversation.group.groupIdHex)
                .environment(\.requestsAvatars, conversation.fetchesAvatar(for: memberID))
        } else {
            AvatarBubble(seed: memberID, title: title, pictureURL: pictureURL())
        }
    }
}
