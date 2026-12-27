import SwiftUI
import MarmotKit

nonisolated struct GroupSharedMediaItem: Identifiable, Equatable {
    let id: String
    let attachment: MessageMediaAttachment
    let timestamp: UInt64
    /// Owning message, when the record carries one — powers jump-to-message.
    let messageIdHex: String?
    /// Author pubkey hex, when available, for per-sender auto-download scopes.
    var senderAccountIdHex: String? = nil

    var isVisual: Bool {
        attachment.isVisualGalleryMedia
    }
}

nonisolated struct GroupSharedMediaPreview {
    let items: [GroupSharedMediaItem]
    let version: AttachmentHistoryVersion?
    let hasMoreAttachments: Bool
    /// `nil` when links weren't scanned or the bounded scan couldn't rule out
    /// older links (truncated or failed).
    let authoritativeLinkCount: Int?
}

nonisolated enum GroupSharedMediaPresentation {
    /// Pages to read past while every entry is custom-emoji artwork, so a long
    /// run of emoji can't leave the gallery empty while more history exists.
    static let maxFilteredPageHops = 20

    /// Custom-emoji artwork (`InlineEmoji`) belongs inline in its message, not
    /// in the shared-media gallery. Slots and acquisition references stay as MDK
    /// returned them.
    static func galleryEntries(_ entries: [AttachmentEntryFfi]) -> [AttachmentEntryFfi] {
        entries.filter { $0.role == .shared }
    }

    /// MDK can return a page with no gallery entries while `hasMore` is true;
    /// paging must continue rather than stop on a filtered page.
    static func shouldReadPastFilteredPage(galleryEntryCount: Int, hasMore: Bool) -> Bool {
        galleryEntryCount == 0 && hasMore
    }

    static func items(entries: [AttachmentEntryFfi]) -> [GroupSharedMediaItem] {
        galleryEntries(entries).flatMap { entry in
            MessageMediaAttachment.displayItems(fromOutcomes: [entry.attachment],
                ownerId: "shared-media:\(entry.messageIdHex)", messageId: entry.messageIdHex,
                sourceMessageId: entry.sourceMessageIdHex).map { attachment in
                let index: UInt32
                switch entry.attachment {
                case .accepted(let slot, _), .rejected(let slot, _): index = slot
                }
                return GroupSharedMediaItem(id: "\(entry.messageIdHex):\(index)", attachment: attachment,
                    timestamp: entry.timelineAt, messageIdHex: entry.messageIdHex,
                    senderAccountIdHex: entry.sender)
            }
        }
    }

    static func items(from records: [MediaRecordFfi]) -> [GroupSharedMediaItem] {
        var duplicateCountByOwnerID: [String: Int] = [:]
        return records.map { record in
            // Records without a message id fall back to content identity;
            // identical plaintext re-sent as separate records must still get
            // distinct ForEach ids, so the fallback folds in the ciphertext
            // hash and record timestamps too.
            let stableRecordID = record.messageIdHex.isEmpty
                ? "\(record.reference.plaintextSha256.lowercased()):\(record.reference.ciphertextSha256.lowercased()):\(record.recordedAt):\(record.receivedAt)"
                : record.messageIdHex
            let baseOwnerID = "shared-media:\(stableRecordID):\(record.attachmentIndex)"
            let duplicateIndex = duplicateCountByOwnerID[baseOwnerID, default: 0]
            duplicateCountByOwnerID[baseOwnerID] = duplicateIndex + 1
            // MediaRecordFfi exposes no timeline-row identity when messageIdHex
            // is empty. Preserve a deterministic occurrence ordinal so even
            // byte-for-byte duplicate projection rows remain distinct in SwiftUI.
            let ownerID = duplicateIndex == 0
                ? baseOwnerID
                : "\(baseOwnerID):duplicate-\(duplicateIndex)"
            let attachment = MessageMediaAttachment.displayItems(
                from: [record.reference],
                ownerId: ownerID
            )[0]
            return GroupSharedMediaItem(
                id: ownerID,
                attachment: attachment,
                timestamp: max(record.recordedAt, record.receivedAt),
                messageIdHex: record.messageIdHex.isEmpty ? nil : record.messageIdHex,
                senderAccountIdHex: record.sender
            )
        }
        .sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id > rhs.id
        }
    }

    static func visualItems(from items: [GroupSharedMediaItem]) -> [GroupSharedMediaItem] {
        items.filter(\.isVisual)
    }

    enum FallbackRow: Equatable, Sendable {
        case voice(count: Int)
        case files(count: Int)
        case links(count: Int)
        case generic

        var category: SharedMediaLibraryPresentation.Category {
            switch self {
            case .voice: .voice
            case .files: .files
            case .links: .links
            case .generic: .media
            }
        }

        var systemImage: String {
            switch self {
            case .voice: "waveform"
            case .files: "doc"
            case .links: "link"
            case .generic: "photo.on.rectangle.angled"
            }
        }

        @MainActor
        var title: String {
            switch self {
            case .voice(let count): L10n.plural("%lld voice messages", Int64(count))
            case .files(let count): L10n.plural("%lld files", Int64(count))
            case .links(let count): L10n.plural("%lld links", Int64(count))
            case .generic: L10n.string("View Shared Media")
            }
        }
    }

    enum SectionContent: Equatable {
        case hidden
        case previewStrip([GroupSharedMediaItem])
        case fallback(FallbackRow)
    }

    /// Link scanning is needed only when attachment history is complete with no
    /// visual media and isn't already mixed between voice and files.
    static func needsLinkScan(
        items: [GroupSharedMediaItem],
        hasMoreAttachments: Bool
    ) -> Bool {
        guard !hasMoreAttachments, visualItems(from: items).isEmpty else { return false }
        let hasVoice = !SharedMediaLibraryPresentation.voiceItems(from: items).isEmpty
        let hasFiles = !SharedMediaLibraryPresentation.fileItems(from: items).isEmpty
        return !(hasVoice && hasFiles)
    }

    /// True when a runtime timeline projection update for this account and
    /// group could have added, edited, deleted, or removed a link in chat
    /// history. Skips reactions, receipts, delivery updates, system events, and
    /// new messages that contain no HTTP(S) links so Group Info never runs
    /// unnecessary rescans.
    static func invalidatesLinkSummary(
        _ update: RuntimeProjectionUpdateFfi,
        accountIdHex: String?,
        accountRef: String? = nil,
        groupIdHex: String
    ) -> Bool {
        guard update.update.groupIdHex == groupIdHex else { return false }
        if let accountIdHex {
            guard update.accountIdHex.lowercased() == accountIdHex.lowercased() else { return false }
        } else if let accountRef {
            guard update.accountLabel == accountRef else { return false }
        } else {
            return false
        }

        if !update.update.changes.isEmpty {
            return update.update.changes.contains { change in
                switch change {
                case .remove:
                    return true
                case .upsert(let trigger, let message):
                    switch trigger {
                    case .newMessage:
                        guard SharedMediaLibraryPresentation.isLinkEligibleMessage(
                            kind: message.kind,
                            tags: message.tags
                        ), !message.deleted else { return false }
                        let record = SharedMediaLibraryPresentation.LinkScanRecord(
                            messageIdHex: message.messageIdHex,
                            kind: message.kind,
                            content: message.plaintext,
                            timelineAt: message.timelineAt,
                            isLinkEligible: true,
                            markdown: message.contentTokens
                        )
                        return !SharedMediaLibraryPresentation.linkItems(from: [record]).isEmpty
                    case .messageEditedOrReprojected, .messageDeleted:
                        return SharedMediaLibraryPresentation.isLinkEligibleMessage(
                            kind: message.kind,
                            tags: message.tags
                        )
                    case .snapshotRefresh:
                        return true
                    case .reactionAdded, .reactionRemoved, .replyPreviewChanged,
                         .agentItem, .groupSystem, .customEvent,
                         .deliveryOrSendStateChanged, .receiptChanged:
                        return false
                    }
                }
            }
        }

        if update.update.messages.contains(where: {
            SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: $0.kind, tags: $0.tags)
        }) {
            return true
        }
        switch update.update.chatListTrigger {
        case .newLastMessage, .lastMessageDeleted, .lastMessageContentChanged, .snapshotRefresh:
            return true
        default:
            return false
        }
    }

    static func sectionContent(
        items: [GroupSharedMediaItem],
        hasMoreAttachments: Bool,
        authoritativeLinkCount: Int?
    ) -> SectionContent {
        let visual = visualItems(from: items)
        if !visual.isEmpty {
            return .previewStrip(visual)
        }
        guard !hasMoreAttachments else {
            return .fallback(.generic)
        }
        let voiceCount = SharedMediaLibraryPresentation.voiceItems(from: items).count
        let fileCount = SharedMediaLibraryPresentation.fileItems(from: items).count
        if voiceCount > 0 && fileCount > 0 {
            return .fallback(.generic)
        }
        guard let linkCount = authoritativeLinkCount else {
            return .fallback(.generic)
        }
        switch (voiceCount > 0, fileCount > 0, linkCount > 0) {
        case (false, false, false):
            return .hidden
        case (true, false, false):
            return .fallback(.voice(count: voiceCount))
        case (false, true, false):
            return .fallback(.files(count: fileCount))
        case (false, false, true):
            return .fallback(.links(count: linkCount))
        default:
            return .fallback(.generic)
        }
    }

    @MainActor
    static func subtitle(for item: GroupSharedMediaItem) -> String {
        let mediaType = ContentSanitizer.compactSingleLine(item.attachment.mediaType, maxLength: 100)
            ?? L10n.string("Attachment")
        guard item.timestamp > 0 else { return mediaType }
        let date = Date(timeIntervalSince1970: TimeInterval(item.timestamp))
        return L10n.formatted(
            "%@ · %@",
            arguments: [mediaType, RelativeTime.short(date)],
            locale: AppLanguage.currentLocale
        )
    }
}

/// Details-page preview: a horizontal strip of the most recent photos and
/// videos plus the entry point into the full library (voice, files, links).
struct GroupSharedMediaSection: View {
    let items: [GroupSharedMediaItem]
    let didLoad: Bool
    let hasMoreAttachments: Bool
    let authoritativeLinkCount: Int?
    let isLoading: Bool
    let error: String?
    let onRetry: () -> Void
    let onLoadMedia: ConversationMediaLoader
    let onOpenGallery: (MessageMediaGallery) -> Void
    let onSeeAll: (SharedMediaLibraryPresentation.Category) -> Void

    static let previewCount = 12
    private static let thumbnailSize: CGFloat = 92

    var body: some View {
        let content: GroupSharedMediaPresentation.SectionContent = didLoad
            ? GroupSharedMediaPresentation.sectionContent(
                items: items,
                hasMoreAttachments: hasMoreAttachments,
                authoritativeLinkCount: authoritativeLinkCount
            )
            : .fallback(.generic)

        if isLoading && items.isEmpty {
            section {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.vertical, 20)
            }
        } else if let error, items.isEmpty {
            section {
                ContentUnavailableView {
                    Label("Shared media unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry", action: onRetry)
                }
            }
        } else {
            switch content {
            case .hidden:
                EmptyView()
            case .previewStrip(let visualItems):
                section {
                    previewStrip(visualItems: visualItems)
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                        .listRowBackground(Color.clear)
                    fallbackButton(.generic)
                }
            case .fallback(let row):
                section {
                    fallbackButton(row)
                }
            }
        }
    }

    private func section<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Section {
            content()
        } header: {
            Text("Shared Media")
        }
        .id(AttachmentPresentationState.shared.revision)
    }

    private func fallbackButton(_ row: GroupSharedMediaPresentation.FallbackRow) -> some View {
        Button {
            onSeeAll(row.category)
        } label: {
            HStack {
                Label(row.title, systemImage: row.systemImage)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func previewStrip(visualItems: [GroupSharedMediaItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(visualItems.prefix(Self.previewCount)) { item in
                    GroupSharedMediaThumbnail(
                        item: item.attachment,
                        senderAccountIdHex: item.senderAccountIdHex,
                        onLoadMedia: onLoadMedia
                    ) { initialData in
                        let attachments = visualItems.map(\.attachment)
                        guard let gallery = MessageMediaGallery(
                            items: attachments,
                            initialItem: item.attachment,
                            initialMediaData: initialData,
                            messageIdByItemID: Dictionary(
                                uniqueKeysWithValues: visualItems.compactMap { media in
                                    media.messageIdHex.map { (media.attachment.id, $0) }
                                }
                            )
                        ) else { return }
                        onOpenGallery(gallery)
                    }
                    .frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
                    .clipShape(.rect(cornerRadius: 10))
                }
            }
        }
    }
}

/// The attachment demand a shared-media tile sends to MDK.
nonisolated enum GroupSharedMediaThumbnailDemand {
    /// Appearing never escalates past automatic; a policy-blocked tile waits for a tap.
    static func onAppear(autoDownloadAllowed: Bool) -> AttachmentDemand? {
        autoDownloadAllowed ? .automatic : nil
    }

    /// Only a tap on a tile showing its failure state is the deliberate Retry.
    static func onTap(didFail: Bool) -> AttachmentDemand {
        .userTap(afterFailure: didFail)
    }
}

/// Lets a tap or a re-run appear task supersede an in-flight load. Only the newest
/// load may clear the spinner or record its outcome.
nonisolated struct GroupSharedMediaThumbnailLoadGate: Equatable {
    private var generation = 0
    private(set) var isLoading = false

    mutating func begin() -> Int {
        generation &+= 1
        isLoading = true
        return generation
    }

    func owns(_ load: Int) -> Bool { load == generation }

    mutating func finish(_ load: Int) {
        if owns(load) { isLoading = false }
    }
}

struct GroupSharedMediaThumbnail: View {
    private static let loadLimiter = CancellableLoadLimiter(maximumConcurrentLoads: 4)

    let item: MessageMediaAttachment
    var senderAccountIdHex: String? = nil
    let onLoadMedia: ConversationMediaLoader
    let onOpen: (Data?) -> Void

    @Environment(AppState.self) private var appState: AppState?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.allowsAutomaticMediaLoads) private var allowsAutomaticMediaLoads
    @State private var thumbnail: UIImage?
    @State private var loads = GroupSharedMediaThumbnailLoadGate()
    @State private var didFail = false
    @State private var awaitingManualDownload = false

    private var maxThumbnailPixelSize: Int {
        MessageMediaThumbnailPresentation.sharedMediaPixelSize(scale: displayScale)
    }

    private var cachedThumbnailImage: UIImage? {
        let maxPixelSize = maxThumbnailPixelSize
        let cacheKey = MessageMediaThumbnailPresentation.cacheKey(for: item)
        if item.isImage {
            return MessageMediaThumbnailDecoder.cachedThumbnail(
                for: cacheKey,
                maxPixelSize: maxPixelSize
            )?.image
        }
        if item.isVideo {
            return item.thumbnail ?? MessageVideoThumbnailDecoder.cachedThumbnail(
                for: MessageVideoThumbnailPresentation.cacheKey(for: item),
                maxPixelSize: MessageVideoThumbnailDecoder.playedPosterPixelSize
            )
        }
        return nil
    }

    private var displayedThumbnail: UIImage? {
        thumbnail ?? cachedThumbnailImage
    }

    private var canOpenGallery: Bool {
        item.isVideo || displayedThumbnail != nil
    }

    var body: some View {
        let visibleThumbnail = displayedThumbnail
        Button {
            Task {
                if !canOpenGallery {
                    await load(demand: GroupSharedMediaThumbnailDemand.onTap(didFail: didFail))
                }
                guard canOpenGallery else { return }
                let initialData = item.isImage
                    ? MessageMediaThumbnailDecoder.cachedThumbnail(
                        for: MessageMediaThumbnailPresentation.cacheKey(for: item),
                        maxPixelSize: maxThumbnailPixelSize
                    )?.sourceData
                    : nil
                onOpen(initialData)
            }
        } label: {
            Color(.tertiarySystemFill)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let visibleThumbnail {
                        Image(uiImage: visibleThumbnail)
                            .resizable()
                            .scaledToFill()
                    } else if item.isVideo {
                        GeometryReader { geometry in
                            MessageMediaPlaceholderBackground(
                                thumbhash: item.reference?.thumbhash ?? item.thumbhash,
                                fallbackSystemName: "play.rectangle",
                                width: geometry.size.width,
                                height: geometry.size.height
                            )
                        }
                    } else if loads.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: didFail ? "arrow.clockwise"
                            : awaitingManualDownload ? "arrow.down.circle" : item.kind.systemImageName)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
                .overlay {
                    if item.isVideo {
                        Image(systemName: "play.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.fileName)
        .onReceive(NotificationCenter.default.publisher(for: MessageVideoThumbnailDecoder.playedPreviewDidChange)) { update in
            guard item.isVideo, thumbnail == nil,
                  let key = update.object as? String, key == MessageVideoThumbnailPresentation.cacheKey(for: item),
                  let poster = MessageVideoThumbnailDecoder.cachedThumbnail(
                    for: key,
                    maxPixelSize: MessageVideoThumbnailDecoder.playedPosterPixelSize
                  ) else { return }
            thumbnail = poster
        }
        .task(id: [item.id, MediaAutoDownloadStore.shared.attachmentPolicyRevision(allowingAutomaticLoads: allowsAutomaticMediaLoads)]) {
            let hasCached = restoreCachedThumbnail()
            let senderIsMe = senderAccountIdHex.map { sender in
                guard let myId = appState?.activeAccount?.accountIdHex else { return false }
                return sender.caseInsensitiveCompare(myId) == .orderedSame
            } ?? false
            if item.isVideo {
                _ = await onLoadMedia.prefetchVideo(
                    item,
                    isVisible: true,
                    allowed: allowsAutomaticMediaLoads && MediaAutoDownloadStore.shared.shouldAutoDownload(
                        .video,
                        senderAccountIdHex: senderAccountIdHex,
                        isFromMe: senderIsMe
                    )
                )
                return
            }
            guard !hasCached else { return }
            let autoDownloadAllowed = allowsAutomaticMediaLoads
                && MediaAutoDownloadStore.shared.shouldAutoDownload(
                    .image,
                    senderAccountIdHex: senderAccountIdHex,
                    isFromMe: senderIsMe
                )
            guard let demand = GroupSharedMediaThumbnailDemand.onAppear(autoDownloadAllowed: autoDownloadAllowed) else {
                awaitingManualDownload = !didFail
                return
            }
            await load(demand: demand)
        }
    }

    @MainActor
    private func restoreCachedThumbnail() -> Bool {
        guard let cachedThumbnailImage else { return false }
        thumbnail = cachedThumbnailImage
        didFail = false
        awaitingManualDownload = false
        return true
    }

    @MainActor
    private func load(demand: AttachmentDemand) async {
        guard item.isImage, item.allowsAutomaticImageDecoding else { return }
        if demand != .retry, restoreCachedThumbnail() { return }
        let maxPixelSize = maxThumbnailPixelSize
        let cacheKey = MessageMediaThumbnailPresentation.cacheKey(for: item)

        // A newer load supersedes this one; the downloader lets an explicit tap join the
        // automatic transfer instead of being dropped behind it.
        let load = loads.begin()
        didFail = false
        awaitingManualDownload = false
        defer { loads.finish(load) }
        // A tap must be able to join an automatic transfer immediately.
        let reservation = demand.isUserInitiated ? nil : await Self.loadLimiter.acquire()
        guard demand.isUserInitiated || reservation != nil else { return }
        defer {
            if let reservation { Task { await Self.loadLimiter.release(reservation) } }
        }
        guard !Task.isCancelled, loads.owns(load) else { return }
        do {
            let data = try await onLoadMedia.data(for: item, demand: demand)
            guard !Task.isCancelled, loads.owns(load) else { return }
            guard let decoded = await MessageMediaThumbnailDecoder.image(
                data: data,
                maxPixelSize: maxPixelSize,
                scale: displayScale,
                verifiedKind: onLoadMedia.verifiedKind(for: item)
            ) else {
                if loads.owns(load) { didFail = demand.failureOffersRetry }
                return
            }
            guard loads.owns(load) else { return }
            MessageMediaThumbnailDecoder.store(
                decoded,
                sourceData: data,
                for: cacheKey,
                maxPixelSize: maxPixelSize
            )
            thumbnail = decoded
        } catch is CancellationError {
            return
        } catch {
            if loads.owns(load) { didFail = demand.failureOffersRetry }
        }
    }
}
