import SwiftUI
import MarmotKit
import UIKit

/// One row in the chats list. Renders 2-member groups in "DM" style (other
/// member's identity in place of group name) and N>2 groups by group name.
/// The subtitle previews the latest message; the trailing label is its
/// relative timestamp.
struct ChatRow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.appDensity) private var density
    let item: ChatsListViewModel.Item

    var body: some View {
        let metrics = density.metrics
        HStack(
            alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center,
            spacing: metrics.chatRowAvatarSpacing
        ) {
            GroupAvatarBubble(
                groupIdHex: item.id,
                imageHashHex: encryptedImageHashHex,
                seed: item.avatarSeed,
                title: title,
                pictureURL: avatarURLForDisplay,
                profileAccountIdHex: item.directPeerAccountIdHex,
                allowsGroupAvatarURL: item.isDirectMessage == false,
                loadPriority: .chatList,
                nativeAsset: showsAvatars ? item.avatarAsset : nil,
                usesNativeAsset: item.selectedAvatar != nil
            )
            .environment(\.requestsAvatars, !item.avatarsHeld)
            .frame(width: metrics.chatRowAvatarSize, height: metrics.chatRowAvatarSize)
            .overlay(alignment: .bottomTrailing) {
                if item.isPinned { PinnedChatAvatarBadge() }
            }

            VStack(alignment: .leading, spacing: metrics.chatRowLineSpacing) {
                if dynamicTypeSize.isAccessibilitySize {
                    // Side by side, the title and the timestamp each get half
                    // the row and both break mid-word; stacked, each gets all of it.
                    titleCluster
                    timestampText
                } else {
                    ChatRowLine {
                        titleCluster
                        Spacer(minLength: ChatRowLine.minimumGap)
                        timestampText
                    }
                }

                ChatRowLine(alignment: .top) {
                    previewText
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(
                            dynamicTypeSize.isAccessibilitySize ? nil : metrics.chatRowPreviewLineLimit
                        )
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: ChatRowLine.minimumGap)
                    switch status {
                    case .invitation:
                        ChatInviteBadge()
                    case .unread(let count):
                        UnreadCountBadge(count: count)
                    case .none:
                        EmptyView()
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.isPinned ? L10n.string("Pinned") : "")
    }

    @ViewBuilder
    private var titleCluster: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                titleText
                if item.isOfficialAccount || hasTitleStatusIcons {
                    HStack(spacing: 5) {
                        if item.isOfficialAccount {
                            OfficialAccountBadge(style: .compact)
                        }
                        titleStatusIcons
                    }
                }
            }
        } else {
            HStack(spacing: 5) {
                titleText
                if item.isOfficialAccount {
                    OfficialAccountBadge(style: .compact)
                }
                titleStatusIcons
            }
        }
    }

    private var titleText: some View {
        Text(title)
            .font(.headline)
            .redacted(reason: item.isTitlePending ? .placeholder : [])
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hasTitleStatusIcons: Bool {
        if item.isMuted || item.isDisbanding || item.isDisbanded { return true }
        switch item.departureStatus {
        case .leaving, .membershipEnded: return true
        case .pendingInvite, nil: return false
        }
    }

    @ViewBuilder
    private var titleStatusIcons: some View {
        if item.isMuted {
            Image(systemName: MuteBadgePresentation.systemImageName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(L10n.string("Muted")))
        }
        if item.isDisbanding {
            Image(systemName: "hourglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(L10n.string("Ending group…")))
        } else if item.isDisbanded {
            Image(systemName: "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(L10n.string("Group ended")))
        } else if item.departureStatus == .leaving {
            Image(systemName: "hourglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(L10n.string("Leaving…")))
        } else if case .membershipEnded(let membership) = item.departureStatus {
            Image(systemName: "rectangle.portrait.and.arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(
                    membership == .left
                        ? Text("Left chat")
                        : Text("Removed from chat")
                )
        }
    }

    @ViewBuilder
    private var timestampText: some View {
        if let timestamp {
            Text(timestamp)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: ChatRowStatusPresentation.Status {
        ChatRowStatusPresentation.status(
            isInvitationPending: item.row.pendingConfirmation,
            hasUnread: item.hasUnread,
            unreadCount: item.unreadCount
        )
    }

    private var title: String {
        item.title
    }

    /// An unaccepted invite keeps initials until the user taps to load its pictures in the chat.
    private var showsAvatars: Bool {
        !item.row.pendingConfirmation
            || appState.pendingInviteAvatarReveals.showsAvatars(
                pendingInvite: true, account: appState.activeAccountRef, groupIdHex: item.id
            )
    }

    /// Host image fetches (the rows MDK hasn't prepared) run only where MDK
    /// would fetch the avatar itself.
    private var fetchesAvatars: Bool { showsAvatars && !item.avatarsHeld }

    private var encryptedImageHashHex: String? {
        guard fetchesAvatars else { return nil }
        if let selected = item.selectedAvatar {
            if case .encryptedGroupImage(let image, _) = selected { return image.imageHashHex }
            return nil
        }
        return item.row.avatar?.imageHashHex
    }

    private var avatarURLForDisplay: URL? {
        if encryptedImageHashHex != nil, item.selectedAvatar != nil || ContentSanitizer.imageURL(item.row.avatarUrl) == nil {
            return nil
        }
        return fetchesAvatars ? item.avatarURL : nil
    }

    private var preview: ChatRowPreviewPresentation {
        Self.previewPresentation(
            for: item,
            activeAccountIdHex: appState.activeAccount?.accountIdHex,
            senderName: { appState.displayName(forAccountIdHex: $0) }
        )
    }

    private var previewText: Text {
        let preview = self.preview
        var body = Text(verbatim: preview.body)
        if let symbolName = preview.systemImageName {
            body = Text(Image(systemName: symbolName)) + Text(verbatim: " ") + body
        }
        if let prefix = preview.prefix {
            return Text(verbatim: prefix + ": ")
                .bold()
                + body
        }
        return body
    }

    static func previewPresentation(
        for item: ChatsListViewModel.Item,
        activeAccountIdHex: String?,
        senderName: (String) -> String
    ) -> ChatRowPreviewPresentation {
        if case .membershipEnded = item.departureStatus,
           let departure = departurePreview(for: item, activeAccountIdHex: activeAccountIdHex) {
            return ChatRowPreviewPresentation(prefix: nil, body: departure)
        }
        switch item.departureStatus {
        case .leaving:
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.string("Leaving…"))
        case .membershipEnded(.left):
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You left this chat."))
        case .membershipEnded:
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You were removed from this chat."))
        case .pendingInvite where item.selectedPreview == nil || item.selectedPreview == .invitation:
            return ChatRowPreviewPresentation(
                prefix: nil,
                body: ConversationInvitePresentation.invitationText(
                    inviterName: item.inviterAccountIdHex.map(senderName)
                )
            )
        case .pendingInvite, nil:
            break
        }
        if let pending = item.pendingSendPreview {
            return pending.isEmpty
                ? ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You sent a message"))
                : ChatRowPreviewPresentation(prefix: L10n.string("You"), body: pending)
        }
        if let draftPreview = item.draftPreview {
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.formatted("Draft: %@", draftPreview))
        }
        if item.previewExpired {
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.string("Message expired"))
        }
        guard item.selectedPreview != .empty, let latest = item.lastMessage else {
            return ChatRowPreviewPresentation(prefix: nil, body: L10n.string("No messages yet"))
        }
        let body = item.previewText ?? ""
        if latest.kind == MessageSemantics.kindGroupSystem {
            return ChatRowPreviewPresentation(
                prefix: nil,
                body: body.isEmpty ? L10n.string("Group membership updated") : body
            )
        }
        let symbolName = body.isEmpty ? nil : item.previewSymbolName
        if latest.sender == activeAccountIdHex {
            return body.isEmpty
                ? ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You sent a message"))
                : ChatRowPreviewPresentation(prefix: L10n.string("You"), body: body, systemImageName: symbolName)
        }
        if item.isDirectMessage == false, !body.isEmpty {
            if let name = ContentSanitizer.displayName(latest.senderDisplayName)
                ?? ContentSanitizer.displayName(senderName(latest.sender)) {
                return ChatRowPreviewPresentation(prefix: name, body: body, systemImageName: symbolName)
            }
        }
        return ChatRowPreviewPresentation(
            prefix: nil,
            body: body.isEmpty ? L10n.string("New message") : body,
            systemImageName: symbolName
        )
    }

    private static func departurePreview(
        for item: ChatsListViewModel.Item,
        activeAccountIdHex: String?
    ) -> String? {
        guard item.selectedPreview != .empty,
              let latest = item.lastMessage,
              latest.kind == MessageSemantics.kindGroupSystem,
              let event = latest.groupSystem,
              explainsDeparture(event, sender: latest.sender, activeAccountIdHex: activeAccountIdHex),
              let text = item.previewText, !text.isEmpty
        else { return nil }
        return text
    }

    private static func explainsDeparture(
        _ event: GroupSystemEventFfi,
        sender: String,
        activeAccountIdHex: String?
    ) -> Bool {
        let isMe = { (accountIdHex: String?) -> Bool in
            guard let me = normalizedAccountId(activeAccountIdHex),
                  let other = normalizedAccountId(accountIdHex)
            else { return false }
            return me == other
        }
        switch event.systemType.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "group_disbanded":
            return true
        case "member_removed":
            return isMe(event.subjectAccountIdHex)
        case "member_left":
            return isMe(event.actorAccountIdHex ?? (sender.isEmpty ? event.subjectAccountIdHex : sender))
        default:
            return false
        }
    }

    private static func normalizedAccountId(_ accountIdHex: String?) -> String? {
        let value = accountIdHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return value.isEmpty ? nil : value
    }

    private var timestamp: String? {
        guard let latest = item.lastMessage else { return nil }
        return RelativeTime.chatList(Date(timeIntervalSince1970: TimeInterval(latest.timelineAt)))
    }

}

/// A chat line has flexible text, a spacer and an optional trailing label.
/// When both labels have ample room, measure the text only at its final width.
private struct ChatRowLine: Layout {
    var alignment: VerticalAlignment = .center
    private let spacing: CGFloat = 5
    static let minimumGap: CGFloat = 8

    private var stack: AnyLayout { AnyLayout(HStackLayout(alignment: alignment, spacing: spacing)) }

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    func makeCache(subviews: Subviews) -> AnyLayout.Cache {
        stack.makeCache(subviews: subviews)
    }

    func updateCache(_ cache: inout AnyLayout.Cache, subviews: Subviews) {
        stack.updateCache(&cache, subviews: subviews)
    }

    private func measure(
        _ width: CGFloat?, subviews: Subviews
    ) -> (leading: CGFloat, height: CGFloat)? {
        guard (2...3).contains(subviews.count), let width, width.isFinite else { return nil }
        let hasLabel = subviews.count == 3
        let label = hasLabel ? subviews[2].sizeThatFits(.unspecified) : .zero
        let available = width - (hasLabel ? 2 : 1) * spacing - Self.minimumGap
        // Leave compression and truncation to HStack when labels compete for space.
        guard available >= 2 * label.width else { return nil }
        let leading = available - label.width
        let text = subviews[0].sizeThatFits(.init(width: leading, height: nil))
        guard text.width <= leading else { return nil }
        return (leading, max(text.height, label.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGSize {
        guard let width = proposal.width, let line = measure(width, subviews: subviews) else {
            return stack.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
        }
        return CGSize(width: width, height: line.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) {
        guard let line = measure(proposal.width, subviews: subviews) else {
            stack.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
            return
        }
        let center = alignment == .center
        let y = center ? bounds.midY : bounds.minY
        subviews[0].place(at: .init(x: bounds.minX, y: y), anchor: center ? .leading : .topLeading,
                          proposal: .init(width: line.leading, height: nil))
        subviews[1].place(at: .init(x: bounds.minX + line.leading + spacing, y: y),
                          anchor: .leading, proposal: .init(width: Self.minimumGap, height: 0))
        if subviews.count == 3 {
            subviews[2].place(at: .init(x: bounds.maxX, y: y), anchor: center ? .trailing : .topTrailing,
                              proposal: .unspecified)
        }
    }
}

nonisolated struct ChatRowPreviewPresentation: Equatable {
    let prefix: String?
    let body: String
    let systemImageName: String?

    init(prefix: String?, body: String, systemImageName: String? = nil) {
        self.prefix = prefix
        self.body = body
        self.systemImageName = systemImageName
    }
}

struct MentionBadge: View {
    var body: some View {
        Image(systemName: MentionBadgePresentation.systemImageName)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Circle().fill(Color.orange))
            .accessibilityLabel(Text(verbatim: "Unread mention"))
    }
}

nonisolated enum MentionBadgePresentation {
    static let systemImageName = "at"
}

nonisolated enum MuteBadgePresentation {
    static let systemImageName = "bell.slash.fill"
}

nonisolated enum PinBadgePresentation {
    static let systemImageName = "pin.fill"
}

private struct PinnedChatAvatarBadge: View {
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        Image(systemName: PinBadgePresentation.systemImageName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(4)
            .background(Color(uiColor: .systemBackground), in: Circle())
            .overlay {
                Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
            }
            .offset(x: layoutDirection == .rightToLeft ? -2 : 2, y: 2)
            .accessibilityHidden(true)
    }
}

/// Circular avatar. Renders the profile picture when a URL is provided,
/// otherwise falls back to an initial over a deterministic color derived from
/// the seed string (so a given group/person keeps the same color).
struct AvatarBubble: View {
    let seed: String
    let title: String
    var pictureURL: URL? = nil
    var profileAccountIdHex: String? = nil
    var groupAvatarIdHex: String? = nil
    var pictureImage: UIImage? = nil
    var placeholderSystemImage: String? = nil

    private var resolvedRemoteOwner: AvatarRemoteImageOwner? {
        if let ownerAccountId = Hex.normalized32Bytes(profileAccountIdHex)
            ?? Hex.normalized32Bytes(seed)
            ?? NostrProfileReference.pubkeyHex(fromBech32: seed) {
            return .profileAccount(ownerAccountId)
        }
        if let groupAvatarIdHex, !groupAvatarIdHex.isEmpty {
            return .groupAvatar(groupAvatarIdHex)
        }
        return nil
    }

    var body: some View {
        let remoteOwner = pictureURL == nil ? nil : resolvedRemoteOwner
        let localImage = remoteOwner == nil ? pictureImage : nil
        Circle()
            .fill(localImage == nil ? WNIdentityPalette.avatarBackground(for: seed) : .clear)
            .overlay {
                if localImage != nil || placeholderSystemImage != nil {
                    AvatarBubbleAlternateContent(
                        localImage: localImage,
                        placeholderSystemImage: placeholderSystemImage
                    )
                } else {
                    WNAvatarMonogramView(name: title)
                        .foregroundStyle(.white)
                }
                if let pictureURL, let owner = remoteOwner {
                    AvatarRemoteImage(url: pictureURL, owner: owner)
                }
            }
            .clipShape(Circle())
    }
}

private struct AvatarBubbleAlternateContent: View {
    let localImage: UIImage?
    let placeholderSystemImage: String?

    var body: some View {
        if let localImage {
            Color(uiColor: .systemBackground)
                .overlay {
                    Image(uiImage: localImage)
                        .resizable()
                        .scaledToFill()
                }
        } else if let placeholderSystemImage {
            GeometryReader { geometry in
                let diameter = min(geometry.size.width, geometry.size.height)
                Image(systemName: placeholderSystemImage)
                    .font(.system(size: WNAvatarMonogram.fontSize(for: diameter), weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }
}

/// Group avatar renderer. URL components retain precedence for backwards
/// compatibility; otherwise the content-addressed encrypted Blossom image is
/// fetched and decrypted through Marmot.
struct GroupAvatarBubble: View {
    @Environment(AppState.self) private var appState
    @Environment(\.displayScale) private var displayScale

    let groupIdHex: String
    let imageHashHex: String?
    let seed: String
    let title: String
    var pictureURL: URL? = nil
    var profileAccountIdHex: String? = nil
    var allowsGroupAvatarURL: Bool = true
    var loadPriority: GroupAvatarLoadPriority = .foreground
    var nativeAsset: AvatarAssetFfi?
    var usesNativeAsset = false
    var nativeMaxPixelSize = NativeAvatarImageCache.thumbnailPixelSize

    @State private var lockdownMode = LockdownModeStore.shared
    @State private var phase = Phase.idle

    var body: some View {
        if usesNativeAsset {
            NativeAvatarBubble(
                seed: seed,
                title: title,
                asset: nativeAsset,
                maxPixelSize: nativeMaxPixelSize,
                ownerAccountIdHex: profileAccountIdHex,
                groupIdHex: groupIdHex,
                fallbackRemoteURL: pictureURL,
                fallbackImageHashHex: imageHashHex
            )
        } else {
            legacyBody
        }
    }

    private var legacyBody: some View {
        GeometryReader { proxy in
            let request = request(
                size: proxy.size,
                scale: displayScale,
                accountRef: appState.activeAccountRef
            )
            AvatarBubble(
                seed: seed,
                title: title,
                pictureURL: pictureURL,
                profileAccountIdHex: profileAccountIdHex,
                groupAvatarIdHex: allowsGroupAvatarURL && profileAccountIdHex == nil ? groupIdHex : nil,
                pictureImage: image(for: request)
            )
            .task(id: request) {
                await load(request)
            }
        }
    }

    private func request(
        size: CGSize,
        scale: CGFloat,
        accountRef: String?
    ) -> GroupAvatarImageRequest? {
        let manuallyRevealed = appState.avatarManualReveals.isChatRevealed(
            account: accountRef,
            groupIdHex: groupIdHex
        ) || appState.avatarManualReveals.isProfileRevealed(
            account: accountRef,
            profileAccountIdHex: profileAccountIdHex
        )
        let allowed = lockdownMode.allowsAvatar(
            viewerAccountKey: accountRef,
            viewerAccountIdHex: appState.activeAccount?.accountIdHex,
            ownerAccountIdHex: profileAccountIdHex,
            isManuallyRevealed: manuallyRevealed
        )
        guard allowed,
              pictureURL == nil,
              let accountRef,
              let imageHashHex,
              !imageHashHex.isEmpty
        else { return nil }
        return GroupAvatarImageRequest(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            imageHashHex: imageHashHex,
            maxPixelSize: Int(ceil(max(size.width, size.height, 1) * max(scale, 1)))
        )
    }

    private func image(for request: GroupAvatarImageRequest?) -> UIImage? {
        if let request, let cached = GroupAvatarImageLoader.cachedImage(for: request) {
            return cached
        }
        guard case .success(let loadedRequest, let image) = phase,
              loadedRequest == request
        else { return nil }
        return image
    }

    private func load(_ request: GroupAvatarImageRequest?) async {
        guard let request else {
            phase = .idle
            return
        }
        phase = .loading(request)
        do {
            let client = try appState.currentMarmotClient()
            let image = try await GroupAvatarImageLoader.image(
                request: request,
                scale: displayScale,
                priority: loadPriority,
                client: client
            )
            guard !Task.isCancelled else { return }
            phase = .success(request, image)
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failure(request)
        }
    }

    private enum Phase {
        case idle
        case loading(GroupAvatarImageRequest)
        case success(GroupAvatarImageRequest, UIImage)
        case failure(GroupAvatarImageRequest)
    }
}

/// Identifies who owns a remote avatar URL so MDK's per-account block list
/// check (`HeldForBlockedAccount`) always evaluates the actual profile owner.
enum AvatarRemoteImageOwner: Hashable, Sendable {
    /// A 64-char lowercase hex account whose kind:0 `picture` URL is shown.
    /// Never falls back to the signed-in account or an unauthenticated host fetch.
    case profileAccount(String)
    /// A multi-member group's own legacy `avatarUrl` (not a peer kind:0 profile).
    case groupAvatar(String)
    /// The signed-in (or pre-account sign-up) user's own profile picture preview.
    case ownDraft
}

struct AvatarRemoteImage: View {
    let url: URL
    let owner: AvatarRemoteImageOwner

    @Environment(AppState.self) private var appState: AppState?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.avatarGroupIdHex) private var environmentGroupIdHex
    @State private var lockdownMode = LockdownModeStore.shared
    @State private var phase = Phase.loading

    private var resolvedCacheScope: (viewer: String?, profile: String?) {
        let activeAccount = appState?.activeAccountRef
        switch owner {
        case .profileAccount(let accountIdHex):
            return (activeAccount, accountIdHex)
        case .groupAvatar(let groupIdHex):
            return (activeAccount, "group:\(groupIdHex.lowercased())")
        case .ownDraft:
            return (activeAccount, activeAccount)
        }
    }

    private var allowsLoad: Bool {
        let activeAccountRef = appState?.activeAccountRef
        let activeAccountIdHex = appState?.activeAccount?.accountIdHex
        let ownerAccountIdHex: String?
        let isOwnAccount: Bool
        let groupId: String?
        switch owner {
        case .profileAccount(let hex):
            ownerAccountIdHex = hex
            isOwnAccount = false
            groupId = environmentGroupIdHex
        case .groupAvatar(let id):
            ownerAccountIdHex = nil
            isOwnAccount = false
            groupId = id
        case .ownDraft:
            ownerAccountIdHex = activeAccountIdHex
            isOwnAccount = true
            groupId = nil
        }
        let manuallyRevealed = (appState?.avatarManualReveals.isProfileRevealed(
            account: activeAccountRef,
            profileAccountIdHex: ownerAccountIdHex
        ) == true) || (appState?.avatarManualReveals.isChatRevealed(
            account: activeAccountRef,
            groupIdHex: groupId
        ) == true)
        return lockdownMode.allowsAvatar(
            viewerAccountKey: activeAccountRef,
            viewerAccountIdHex: activeAccountIdHex,
            ownerAccountIdHex: ownerAccountIdHex,
            isOwnAccount: isOwnAccount,
            isManuallyRevealed: manuallyRevealed
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let request = AvatarRemoteImageRequest(
                url: url,
                maxPixelSize: maxPixelSize(for: proxy.size, scale: displayScale)
            )
            let scope = resolvedCacheScope
            let allowed = allowsLoad

            content(for: request, scope: scope, allowed: allowed)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: "\(request.url.absoluteString):\(request.maxPixelSize):\(allowed):\(scope.viewer ?? ""):\(scope.profile ?? "")") {
                    guard allowed else {
                        phase = .loading
                        return
                    }
                    await load(request)
                }
        }
    }

    @ViewBuilder
    private func content(
        for request: AvatarRemoteImageRequest,
        scope: (viewer: String?, profile: String?),
        allowed: Bool
    ) -> some View {
        if !allowed {
            Color.clear
        } else if RemoteAvatarImageLoader.isBlocked(
            profileAccountIdHex: scope.profile,
            forAccount: scope.viewer
        ) {
            Color.clear
        } else if let cached = RemoteAvatarImageLoader.cachedImage(
            for: request.url,
            maxPixelSize: request.maxPixelSize,
            viewerAccountRef: scope.viewer,
            profileAccountIdHex: scope.profile
        ) {
            opaqueAvatarImage(cached)
        } else if case .success(let loadedRequest, let image) = phase,
                  loadedRequest == request {
            opaqueAvatarImage(image)
        } else {
            Color.clear
        }
    }

    private func opaqueAvatarImage(_ image: UIImage) -> some View {
        // The Color keeps the proposed size. A ZStack would grow to the image's
        // fill size, and the GeometryReader above would pin it to its top leading corner.
        Color(uiColor: .systemBackground)
            .overlay {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
    }

    private func load(_ request: AvatarRemoteImageRequest) async {
        phase = .loading
        do {
            let client = try? appState?.currentMarmotClient()
            let activeAccount = appState?.activeAccountRef
            let scope = resolvedCacheScope
            let fetch: @Sendable (URL) async throws -> Data
            switch owner {
            case .profileAccount(let ownerAccountIdHex):
                guard let client, let activeAccount else {
                    // Fail closed: never substitute the active account or fall
                    // back to a host URL fetch that skips MDK's block check.
                    phase = .failure(request)
                    return
                }
                fetch = { url in
                    try await client.downloadProfileImage(
                        accountRef: activeAccount,
                        profileAccountIdHex: ownerAccountIdHex,
                        url: url.absoluteString,
                        maxBytes: UInt64(RemoteImageFetch.maximumImageBytes)
                    )
                }
            case .groupAvatar:
                fetch = { url in
                    try await RemoteImageFetch.imageData(for: url)
                }
            case .ownDraft:
                fetch = { url in
                    if let client, let activeAccount {
                        return try await client.downloadProfileImage(
                            accountRef: activeAccount,
                            profileAccountIdHex: activeAccount,
                            url: url.absoluteString,
                            maxBytes: UInt64(RemoteImageFetch.maximumImageBytes)
                        )
                    }
                    return try await RemoteImageFetch.imageData(for: url)
                }
            }
            let image = try await RemoteAvatarImageLoader.image(
                for: request.url,
                maxPixelSize: request.maxPixelSize,
                scale: displayScale,
                viewerAccountRef: scope.viewer,
                profileAccountIdHex: scope.profile,
                fetch: fetch
            )
            guard !Task.isCancelled else { return }
            phase = .success(request, image)
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failure(request)
        }
    }

    private func maxPixelSize(for size: CGSize, scale: CGFloat) -> Int {
        Int(ceil(max(size.width, size.height, 1) * max(scale, 1)))
    }

    private enum Phase {
        case loading
        case success(AvatarRemoteImageRequest, UIImage)
        case failure(AvatarRemoteImageRequest)
    }
}

private struct AvatarRemoteImageRequest: Hashable {
    let url: URL
    let maxPixelSize: Int
}
