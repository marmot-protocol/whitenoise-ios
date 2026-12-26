import SwiftUI
import MarmotKit

/// Screen store for the shared-media library: media records plus a bounded
/// link scan over message history. Both loads run off the MainActor through
/// the client wrappers.
@MainActor
@Observable
final class SharedMediaLibraryViewModel {
    nonisolated deinit {}

    typealias LinkScanner = @Sendable (
        _ client: MarmotClient,
        _ accountRef: String,
        _ groupIdHex: String,
        _ messageLimit: Int,
        _ pageLimit: UInt32,
        _ startingCursor: SharedMediaLibraryPresentation.LinkScanCursor?,
        _ shouldContinue: @escaping @Sendable () async throws -> Bool
    ) async throws -> SharedMediaLibraryPresentation.LinkScanResult?

    private(set) var items: [GroupSharedMediaItem] = []
    // Derived once per load: `body` re-runs on segment switches and gallery
    // presentation, and regrouping every item plus a fresh DateFormatter per
    // render is pure waste for a media-heavy group.
    private(set) var visualItems: [GroupSharedMediaItem] = []
    private(set) var voiceItems: [GroupSharedMediaItem] = []
    private(set) var fileItems: [GroupSharedMediaItem] = []
    private(set) var visualMonthSections: [SharedMediaLibraryPresentation.MonthSection] = []
    private(set) var links: [SharedMediaLibraryPresentation.LinkItem] = []
    private(set) var isLoading = false
    private var linkRequest: UUID?
    var isLoadingLinks: Bool { linkRequest != nil }
    private(set) var linksTruncated = false
    private(set) var linksCursor: SharedMediaLibraryPresentation.LinkScanCursor?
    private(set) var scannedLinksMessageCount = 0
    var loadError: String?
    var linksError: String?
    private var pager = AttachmentHistoryPager()
    var hasMore: Bool { didLoad && pager.canLoadMore }
    var hasMoreLinks: Bool { didLoadLinks && linksCursor != nil }
    var showsLoadMoreAttachments: Bool { hasMore && loadError == nil }
    var showsLoadMoreLinks: Bool { hasMoreLinks && linksError == nil }
    var showsDefinitiveEmptyLinks: Bool {
        didLoadLinks && links.isEmpty && !hasMoreLinks && !linksTruncated && linksError == nil
    }
    private(set) var hasNewAttachments = false
    private(set) var scope: AttachmentHistoryPager.Scope?
    private var generation = 0
    private var didLoad = false
    private var didLoadLinks = false
    private let linkScanner: LinkScanner

    init(
        linkScanner: @escaping LinkScanner = { client, accountRef, groupIdHex, messageLimit, pageLimit, startingCursor, shouldContinue in
            try await client.scanSharedMediaLinks(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                messageLimit: messageLimit,
                pageLimit: pageLimit,
                startingCursor: startingCursor,
                shouldContinue: shouldContinue
            )
        }
    ) {
        self.linkScanner = linkScanner
    }

    var waitingForFirstPage: Bool { items.isEmpty && (isLoading || (!didLoad && loadError == nil)) }
    var waitingForFirstLinkScan: Bool { links.isEmpty && (isLoadingLinks || (!didLoadLinks && linksError == nil)) }

    /// Month titles and buckets bake in the calendar and locale at build
    /// time; a language or time-zone change while the screen stays alive
    /// re-derives them (wired via notifications in the view).
    func rebuildMonthSections() {
        visualMonthSections = SharedMediaLibraryPresentation.monthSections(visualItems)
    }

    static let linkScanMessageLimit = SharedMediaLibraryPresentation.linkScanMessageLimit
    static let linkScanPageLimit = SharedMediaLibraryPresentation.linkScanPageLimit

    func load(groupIdHex: String, using appState: AppState, force: Bool = false, nextPage: Bool = false) async {
        guard let newScope = AttachmentHistoryPager.Scope(appState: appState, group: groupIdHex) else {
            if let owner = AttachmentHistoryPager.Scope(ownerOf: appState, group: groupIdHex), scope == owner {
                if isLoading {
                    generation &+= 1
                    isLoading = false
                }
                return
            }
            generation += 1
            scope = nil
            resetPages()
            loadError = nil
            resetLinks()
            if appState.activeAccountRef == nil {
                loadError = L10n.string("Couldn't load shared media.")
                linksError = L10n.string("Couldn't load links.")
            }
            isLoading = appState.activeAccountRef != nil
            return
        }

        if scope != newScope {
            generation += 1
            scope = newScope
            isLoading = false
            resetPages()
            resetLinks()
        }
        guard !isLoading || force, force || nextPage || !didLoad else { return }
        guard !nextPage || hasMore else { return }
        if force { generation += 1; resetPages() }
        let requestGeneration = generation
        isLoading = true
        loadError = nil
        defer { if generation == requestGeneration { isLoading = false } }
        do {
            var hops = 0
            while true {
                let (page, next) = try await pager.readNext(in: newScope, using: appState,
                    isCurrent: { self.generation == requestGeneration }, onRestart: { self.resetPages() })
                guard generation == requestGeneration, (try? newScope.currentClient(in: appState)) != nil else { return }
                pager = next
                if GroupSharedMediaPresentation.shouldReadPastFilteredPage(
                    galleryEntryCount: GroupSharedMediaPresentation.galleryEntries(page.entries).count,
                    hasMore: next.canLoadMore
                ), hops < GroupSharedMediaPresentation.maxFilteredPageHops {
                    hops += 1
                    continue
                }
                var ids = Set(items.map(\.id))
                items.append(contentsOf: GroupSharedMediaPresentation.items(entries: page.entries)
                    .filter { ids.insert($0.id).inserted })
                visualItems = GroupSharedMediaPresentation.visualItems(from: items)
                voiceItems = SharedMediaLibraryPresentation.voiceItems(from: items)
                fileItems = SharedMediaLibraryPresentation.fileItems(from: items)
                rebuildMonthSections()
                didLoad = true
                break
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            loadError = L10n.string("Couldn't load shared media.")
        }
    }

    func refreshVersion(groupIdHex: String, using appState: AppState) async {
        guard !isLoading, let previous = pager.baseline, let scope, scope.group == groupIdHex else { return }
        let ticket = generation
        do {
            let current = try await scope.version(in: appState)
            guard ticket == generation, self.scope == scope else { return }
            switch current.changeSince(previous: previous) {
            case .unchanged: break
            case .restartRequired:
                await load(groupIdHex: groupIdHex, using: appState, force: true)
            case .additions:
                hasNewAttachments = true
            }
        } catch { /* The explicit refresh action surfaces read failures. */ }
    }

    private func resetPages() {
        pager = .init()
        items = []
        visualItems = []
        voiceItems = []
        fileItems = []
        visualMonthSections = []
        hasNewAttachments = false
        didLoad = false
    }

    private func resetLinks() {
        linkRequest = nil
        links = []
        linksError = nil
        linksTruncated = false
        linksCursor = nil
        scannedLinksMessageCount = 0
        didLoadLinks = false
    }

    /// Pages message history newest-first in bounded batches and extracts web
    /// links. Continuation resumes from `linksCursor` so links older than
    /// `linkScanMessageLimit` remain discoverable without unbounded reads, and
    /// an interrupted/failed batch keeps partial progress retryable.
    func loadLinks(
        groupIdHex: String,
        using appState: AppState,
        force: Bool = false,
        nextPage: Bool = false,
        enteringTab: Bool = false
    ) async {
        guard let currentScope = AttachmentHistoryPager.Scope(appState: appState, group: groupIdHex) else {
            if let owner = AttachmentHistoryPager.Scope(ownerOf: appState, group: groupIdHex), scope == owner {
                linkRequest = nil
                return
            }
            scope = nil
            resetLinks()
            if appState.activeAccountRef == nil {
                linksError = L10n.string("Couldn't load links.")
            }
            return
        }
        if scope != currentScope {
            generation += 1
            scope = currentScope
            isLoading = false
            resetPages()
            resetLinks()
        }
        guard let scope else { return }
        guard enteringTab || force || !isLoadingLinks else { return }
        if nextPage {
            guard linksCursor != nil else { return }
        } else {
            guard force || !didLoadLinks else { return }
        }
        if force {
            resetLinks()
        }
        let startingCursor = nextPage ? linksCursor : nil
        let request = UUID()
        linkRequest = request
        linksError = nil
        defer { if linkRequest == request { linkRequest = nil } }
        do {
            let client = try scope.currentClient(in: appState)
            guard let scan = try await linkScanner(
                client,
                scope.account,
                groupIdHex,
                Self.linkScanMessageLimit,
                Self.linkScanPageLimit,
                startingCursor,
                { @MainActor [weak self] in
                    _ = try scope.currentClient(in: appState)
                    return self?.linkRequest == request && self?.scope == scope
                }
            ) else { return }
            guard linkRequest == request,
                  self.scope == scope,
                  (try? scope.currentClient(in: appState)) != nil
            else { return }
            applyLinkScanResult(scan, appending: nextPage)
        } catch is CancellationError {
            return
        } catch let partial as SharedMediaLibraryPresentation.LinkScanPartialError {
            guard linkRequest == request,
                  self.scope == scope,
                  scope == AttachmentHistoryPager.Scope(appState: appState, group: groupIdHex)
            else { return }
            applyLinkScanResult(partial.partialResult, appending: nextPage)
            linksError = L10n.string("Couldn't load links.")
        } catch {
            guard linkRequest == request,
                  self.scope == scope,
                  scope == AttachmentHistoryPager.Scope(appState: appState, group: groupIdHex)
            else { return }
            linksError = L10n.string("Couldn't load links.")
        }
    }

    private func applyLinkScanResult(
        _ scan: SharedMediaLibraryPresentation.LinkScanResult,
        appending: Bool
    ) {
        if appending {
            var seenIDs = Set(links.map(\.id))
            links.append(contentsOf: scan.links.filter { seenIDs.insert($0.id).inserted })
            scannedLinksMessageCount += scan.scannedMessageCount
        } else {
            links = scan.links
            scannedLinksMessageCount = scan.scannedMessageCount
        }
        linksCursor = scan.nextCursor
        linksTruncated = scan.isTruncated
        didLoadLinks = true
    }

    func observeProjectionUpdate(
        _ update: RuntimeProjectionUpdateFfi,
        groupIdHex: String,
        using appState: AppState,
        isLinksTabVisible: Bool
    ) async {
        guard GroupSharedMediaPresentation.invalidatesLinkSummary(
            update,
            accountIdHex: appState.activeAccount?.accountIdHex,
            accountRef: appState.activeAccountRef,
            groupIdHex: groupIdHex
        ) else { return }
        await invalidateLinks(
            groupIdHex: groupIdHex,
            using: appState,
            isLinksTabVisible: isLinksTabVisible
        )
    }

    func invalidateLinks(
        groupIdHex: String,
        using appState: AppState,
        isLinksTabVisible: Bool
    ) async {
        guard didLoadLinks || isLoadingLinks else { return }
        if isLinksTabVisible {
            await loadLinks(groupIdHex: groupIdHex, using: appState, force: true)
        } else {
            resetLinks()
        }
    }
}

/// Full shared-media library: media grid grouped by month, voice notes,
/// files, and links extracted from message history. Voice and link rows jump
/// to their message; files open into the share sheet.
struct SharedMediaLibraryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    var conversation: ConversationViewModel

    @State private var model = SharedMediaLibraryViewModel()
    @State private var category = SharedMediaLibraryPresentation.Category.media
    @State private var gallery: MessageMediaGallery?
    @State private var loadingFileID: String?
    @State private var fileShareControl: MediaFileTransferControlFfi?
    @State private var fileShare: AttachmentShareFile?
    @State private var fileOpenError: String?
    @State private var linkToOpen: SharedMediaLibraryPresentation.LinkItem?
    @Environment(\.openURL) private var openURL

    private static let gridGap: CGFloat = 3
    // The grid contributes one gap at each section boundary and along both edges.
    private static let headerInset: CGFloat = 16 - gridGap
    private static let headerGap: CGFloat = 18 - gridGap
    private static let columns = Array(
        repeating: GridItem(.flexible(minimum: 64), spacing: gridGap),
        count: 3
    )

    init(
        conversation: ConversationViewModel,
        initialCategory: SharedMediaLibraryPresentation.Category = .media
    ) {
        self.conversation = conversation
        _category = State(initialValue: initialCategory)
    }

    var body: some View {
        let availability = AttachmentHistoryPager.Availability(appState, group: conversation.group.groupIdHex)
        let scope = availability.readable
        VStack(spacing: 0) {
            Picker("Shared media type", selection: $category) {
                Text("Media").tag(SharedMediaLibraryPresentation.Category.media)
                Text("Voice").tag(SharedMediaLibraryPresentation.Category.voice)
                Text("Files").tag(SharedMediaLibraryPresentation.Category.files)
                Text("Links").tag(SharedMediaLibraryPresentation.Category.links)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()
            categoryContent
                .id(AttachmentPresentationState.shared.revision)
            if category != .links, model.hasNewAttachments {
                Button("Refresh") { Task { await refresh() } }
                    .disabled(model.isLoading)
            }
            if category != .links, let error = model.loadError, !model.items.isEmpty {
                HStack(spacing: 12) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Retry") {
                        Task {
                            await model.load(
                                groupIdHex: conversation.group.groupIdHex,
                                using: appState,
                                nextPage: model.hasMore
                            )
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .disabled(model.isLoading)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            if category != .links, model.showsLoadMoreAttachments {
                Button("Load more") {
                    Task { await model.load(groupIdHex: conversation.group.groupIdHex,
                        using: appState, nextPage: model.hasMore) }
                }
                .disabled(model.isLoading)
                .padding(12)
            }
            if category == .links, model.showsLoadMoreLinks {
                Button {
                    Task {
                        await model.loadLinks(
                            groupIdHex: conversation.group.groupIdHex,
                            using: appState,
                            nextPage: true
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if model.isLoadingLinks {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text("Load more")
                    }
                }
                .disabled(model.isLoadingLinks)
                .padding(12)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Shared Media")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .task(id: availability) {
            await model.load(groupIdHex: conversation.group.groupIdHex, using: appState)
            guard scope != nil else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refreshVersion(groupIdHex: conversation.group.groupIdHex, using: appState)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLanguage.didChangeNotification)) { _ in
            model.rebuildMonthSections()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            model.rebuildMonthSections()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            // With "System" language selected the app-language notification
            // never fires for a region/calendar change; this one does.
            model.rebuildMonthSections()
        }
        .task(id: category == .links && model.scope == scope ? scope : nil) {
            guard category == .links, model.scope == scope, scope != nil else { return }
            await model.loadLinks(groupIdHex: conversation.group.groupIdHex, using: appState, enteringTab: true)
        }
        .onReceive(appState.attachmentProjectionUpdates) { update in
            Task {
                await model.observeProjectionUpdate(
                    update,
                    groupIdHex: conversation.group.groupIdHex,
                    using: appState,
                    isLinksTabVisible: category == .links
                )
            }
        }
        .onChange(of: appState.retentionSweepGeneration) { _, _ in
            guard appState.retentionSweepPrunedGroupIds.contains(conversation.group.groupIdHex) else { return }
            Task {
                await model.invalidateLinks(
                    groupIdHex: conversation.group.groupIdHex,
                    using: appState,
                    isLinksTabVisible: category == .links
                )
            }
        }
        .fullScreenCover(item: $gallery) { gallery in
            MessageMediaFullscreenGalleryView(
                gallery: gallery,
                onLoadMedia: mediaLoader,
                forwardingContext: MediaForwardingContext(
                    viewModel: conversation,
                    destinationProvider: { try await conversation.forwarding.destinations() }
                ),
                onGoToMessage: { jumpToMessage($0) },
                onDismiss: { self.gallery = nil }
            )
        }
        .sheet(item: $fileShare) { share in
            AttachmentShareSheet(file: share)
        }
        .onDisappear {
            cancelPendingFileShare()
        }
        .confirmationDialog(
            "Open this link?",
            isPresented: Binding(
                get: { linkToOpen != nil },
                set: { if !$0 { linkToOpen = nil } }
            ),
            titleVisibility: .visible,
            presenting: linkToOpen
        ) { link in
            Button("Open Link") {
                if let url = URL(string: link.urlString) {
                    openURL(url)
                }
                linkToOpen = nil
            }
            Button("Cancel", role: .cancel) { linkToOpen = nil }
        } message: { link in
            if link.hasInternationalizedHost {
                Text("\(link.display)\n\(L10n.string("This address uses international characters and may be misleading."))")
            } else {
                Text(link.display)
            }
        }
        .alert(
            "Couldn't open file",
            isPresented: Binding(
                get: { fileOpenError != nil },
                set: { if !$0 { fileOpenError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { fileOpenError = nil }
        } message: {
            Text(fileOpenError ?? "")
        }
    }

    private var mediaLoader: ConversationMediaLoader {
        ConversationMediaLoader { media in
            try await conversation.data(for: media)
        } playbackFileURL: { media in
            try await conversation.playbackFileURL(for: media)
        } openHandoff: { media, control in
            try await conversation.openHandoff(for: media, control: control)
        } admitAutomaticAttachment: { media in
            await conversation.admitAutomaticAttachment(for: media)
        } verifiedKind: { media in
            conversation.verifiedKind(for: media)
        }
    }

    // MARK: - Media

    @ViewBuilder
    private var categoryContent: some View {
        switch category {
        case .media:
            mediaContent
        case .voice:
            List { voiceSection }
                .listStyle(.insetGrouped)
                .refreshable { await refresh() }
        case .files:
            List { filesSection }
                .listStyle(.insetGrouped)
                .refreshable { await refresh() }
        case .links:
            List { linksSection }
                .listStyle(.insetGrouped)
                .refreshable { await refresh() }
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        let visual = model.visualItems
        if model.waitingForFirstPage {
            centeredStatus {
                ProgressView()
            }
        } else if let error = model.loadError, model.items.isEmpty {
            ContentUnavailableView {
                Label("Shared media unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") { Task { await refresh() } }
            }
        } else if visual.isEmpty {
            ContentUnavailableView {
                Label(model.hasMore ? L10n.string("No photos or videos in loaded messages") : L10n.string("No photos or videos"),
                      systemImage: "photo.on.rectangle.angled")
            }
        } else {
            ScrollView {
                LazyVGrid(columns: Self.columns, spacing: Self.gridGap) {
                    ForEach(model.visualMonthSections) { section in
                        Section {
                            ForEach(section.items) { item in
                                GroupSharedMediaThumbnail(
                                    item: item.attachment,
                                    senderAccountIdHex: item.senderAccountIdHex,
                                    onLoadMedia: mediaLoader
                                ) { initialData in
                                    let attachments = visual.map(\.attachment)
                                    guard let gallery = MessageMediaGallery(
                                        items: attachments,
                                        initialItem: item.attachment,
                                        initialMediaData: initialData,
                                        messageIdByItemID: Dictionary(
                                            uniqueKeysWithValues: visual.compactMap { media in
                                                media.messageIdHex.map { (media.attachment.id, $0) }
                                            }
                                        )
                                    ) else { return }
                                    self.gallery = gallery
                                }
                            }
                        } header: {
                            Text(section.title)
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Self.headerInset)
                                .padding(.top, section.id == model.visualMonthSections.first?.id ? 0 : Self.headerGap)
                                .padding(.bottom, Self.headerGap)
                        }
                    }
                }
                .padding(.horizontal, Self.gridGap)
                .padding(.vertical, 16)
            }
            .scrollIndicators(.hidden)
            .refreshable { await refresh() }
        }
    }

    private func centeredStatus<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func refresh() async {
        await model.load(groupIdHex: conversation.group.groupIdHex, using: appState, force: true)
        if category == .links {
            await model.loadLinks(groupIdHex: conversation.group.groupIdHex, using: appState, force: true)
        }
    }

    // MARK: - Voice

    @ViewBuilder
    private var voiceSection: some View {
        let voice = model.voiceItems
        if model.waitingForFirstPage {
            loadingRow
        } else if let error = model.loadError, model.items.isEmpty {
            errorRow(error) {
                Task { await model.load(groupIdHex: conversation.group.groupIdHex, using: appState, force: true) }
            }
        } else if voice.isEmpty {
            emptyRow(title: model.hasMore ? "No audio in loaded messages" : "No voice messages", systemImage: "waveform")
        } else {
            Section {
                ForEach(voice) { item in
                    mediaRow(
                        item: item,
                        systemImage: "waveform",
                        title: L10n.string("Voice message")
                    )
                }
            }
        }
    }

    // MARK: - Files

    @ViewBuilder
    private var filesSection: some View {
        let files = model.fileItems
        if model.waitingForFirstPage {
            loadingRow
        } else if let error = model.loadError, model.items.isEmpty {
            errorRow(error) {
                Task { await model.load(groupIdHex: conversation.group.groupIdHex, using: appState, force: true) }
            }
        } else if files.isEmpty {
            emptyRow(title: model.hasMore ? "No files in loaded messages" : "No files", systemImage: "doc")
        } else {
            Section {
                ForEach(files) { item in
                    mediaRow(
                        item: item,
                        systemImage: item.attachment.kind.systemImageName,
                        title: item.attachment.fileName
                    )
                }
            }
        }
    }

    /// Voice and file row: tap jumps to the message in the conversation; the
    /// trailing button downloads and shares the file.
    private func mediaRow(item: GroupSharedMediaItem, systemImage: String, title: String) -> some View {
        HStack(spacing: 12) {
            Button {
                jumpToMessage(item.messageIdHex)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(GroupSharedMediaPresentation.subtitle(for: item))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(item.messageIdHex == nil)

            Button {
                Task { await openFile(item) }
            } label: {
                if loadingFileID == item.id {
                    ProgressView()
                        .frame(width: 44, height: 44)
                } else {
                    Image(systemName: "square.and.arrow.up")
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(loadingFileID != nil)
            .accessibilityLabel(L10n.formatted("Share %@", title))
        }
    }

    // MARK: - Links

    @ViewBuilder
    private var linksSection: some View {
        if model.waitingForFirstLinkScan {
            loadingRow
        } else if let error = model.linksError, model.links.isEmpty {
            errorRow(error) {
                Task {
                    await model.loadLinks(
                        groupIdHex: conversation.group.groupIdHex,
                        using: appState,
                        force: model.linksCursor == nil,
                        nextPage: model.linksCursor != nil
                    )
                }
            }
        } else if model.links.isEmpty {
            emptyRow(
                title: model.showsDefinitiveEmptyLinks ? "No links yet" : "No links in loaded messages",
                systemImage: "link"
            )
        } else {
            Section {
                ForEach(model.links) { link in
                    HStack(spacing: 12) {
                        Button {
                            jumpToMessage(link.messageIdHex)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "link")
                                    .font(.callout)
                                    .foregroundStyle(.tint)
                                    .frame(width: 30, height: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(link.display)
                                            .font(.callout)
                                            .lineLimit(2)
                                        if link.hasInternationalizedHost {
                                            Image(systemName: "exclamationmark.triangle")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                                .accessibilityLabel(L10n.string("This address uses international characters and may be misleading."))
                                        }
                                    }
                                    if link.timelineAt > 0 {
                                        Text(RelativeTime.short(
                                            Date(timeIntervalSince1970: TimeInterval(link.timelineAt))
                                        ))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)

                        Button {
                            linkToOpen = link
                        } label: {
                            Image(systemName: "safari")
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open Link")

                        ShareLink(item: link.urlString) {
                            Image(systemName: "square.and.arrow.up")
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.formatted("Share %@", link.display))
                    }
                }
            } footer: {
                if model.hasMoreLinks || model.linksTruncated {
                    Text(L10n.formatted(
                        "Links come from the most recent %lld messages.",
                        Int64(model.scannedLinksMessageCount > 0
                            ? model.scannedLinksMessageCount
                            : SharedMediaLibraryViewModel.linkScanMessageLimit)
                    ))
                }
            }
            if let error = model.linksError {
                errorRow(error) {
                    Task {
                        await model.loadLinks(
                            groupIdHex: conversation.group.groupIdHex,
                            using: appState,
                            force: model.linksCursor == nil,
                            nextPage: model.linksCursor != nil
                        )
                    }
                }
            }
        }
    }

    // MARK: - Shared rows

    private var loadingRow: some View {
        Section {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .padding(.vertical, 20)
        }
    }

    private func errorRow(_ message: String, retry: @escaping () -> Void) -> some View {
        Section {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.secondary)
            Button("Retry", action: retry)
        }
    }

    private func emptyRow(title: LocalizedStringKey, systemImage: String) -> some View {
        Section {
            HStack(spacing: 8) {
                Spacer()
                Label(title, systemImage: systemImage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 18)
                Spacer()
            }
        }
    }

    // MARK: - Actions

    /// Reopens the conversation targeted at the message; the pending-chat
    /// route resets the navigation path, so the library pops with it.
    private func jumpToMessage(_ messageIdHex: String?) {
        guard let messageIdHex, !messageIdHex.isEmpty else { return }
        appState.presentChat(
            groupIdHex: conversation.group.groupIdHex,
            messageIdHex: messageIdHex
        )
    }

    @MainActor
    private func openFile(_ item: GroupSharedMediaItem) async {
        guard loadingFileID == nil else { return }
        let control = MediaFileTransferControlFfi()
        fileShareControl = control
        loadingFileID = item.id
        defer {
            if fileShareControl === control {
                fileShareControl = nil
                loadingFileID = nil
            }
        }
        do {
            let share = try await mediaLoader.shareFile(for: item.attachment, control: control)
            guard !control.isCancelled(), fileShareControl === control else {
                share.finish()
                return
            }
            fileShare = share.applyingLockdownModePolicy(
                isLockdownModeEnabled: LockdownModeStore.shared.isEnabled,
                additionalHintIsPDF: DocumentPreviewFormat(for: item.attachment) == .pdf
            )
        } catch is CancellationError {
            return
        } catch AttachmentHandoffFailure.storageFull {
            return
        } catch {
            if !control.isCancelled() {
                fileOpenError = UserFacingError.message(for: error)
            }
        }
    }

    @MainActor
    private func cancelPendingFileShare() {
        fileShareControl?.cancel()
        fileShareControl = nil
        loadingFileID = nil
    }
}
