import SwiftUI
import MarmotKit

/// Account-wide Media & Files browser powered by MDK's cross-chat attachment
/// history. Pushing a source conversation keeps this view underneath on the
/// navigation stack so Back returns with loaded pages and filters intact.
struct AccountMediaLibraryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.allowsAutomaticMediaLoads) private var allowsAutomaticMediaLoads
    var chatsViewModel: ChatsListViewModel?
    @Binding var selectedMessageTarget: ChatsListView.ChatNavigationTarget?

    @State private var model = AccountAttachmentLibraryModel()
    @State private var downloader = ConversationMediaDownloader()
    @State private var activeDownloaderScope: AccountAttachmentScope?
    @State private var filterChats: [ChatsListViewModel.Item] = []
    @State private var gallery: MessageMediaGallery?
    @State private var loadingFileID: String?
    @State private var fileShareControl: MediaFileTransferControlFfi?
    @State private var fileShare: AttachmentShareFile?
    @State private var fileOpenError: String?

    private let columns = Array(
        repeating: GridItem(.flexible(minimum: 64), spacing: 3),
        count: 3
    )

    private struct FilterChatsTaskID: Equatable {
        let scope: AccountAttachmentScope?
        let itemsSignature: [String]
    }

    private func filterChatsTaskID(scope: AccountAttachmentScope?) -> FilterChatsTaskID {
        FilterChatsTaskID(
            scope: scope,
            itemsSignature: chatsViewModel?.items.map { "\($0.id)|\($0.title)|\($0.isArchived)" } ?? []
        )
    }

    var body: some View {
        let availability = AccountAttachmentScope.Availability(appState)
        let scope = availability.readable
        VStack(spacing: 0) {
            Picker("Media and files type", selection: $model.category) {
                Text("All").tag(AccountAttachmentCategory.all)
                Text("Media").tag(AccountAttachmentCategory.media)
                Text("Files").tag(AccountAttachmentCategory.files)
                Text("Audio").tag(AccountAttachmentCategory.audio)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if model.hasNewAttachments {
                Button {
                    Task { await refresh() }
                } label: {
                    Label("New items available · Refresh", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .disabled(model.isLoading)
                Divider()
            }

            categoryContent
                .id(AttachmentPresentationState.shared.revision)

            if model.hasMore {
                Button("Load more") {
                    Task { await model.load(using: appState, nextPage: true) }
                }
                .disabled(model.isLoading)
                .padding(12)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Media & Files")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $model.searchText, prompt: "Search files")
        .toolbar {
            let chats = effectiveFilterChats
            if !chats.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    chatFilterMenu(chats: chats)
                }
            }
        }
        .navigationDestination(item: $selectedMessageTarget) { target in
            if let chatsViewModel {
                ChatDestination(
                    target: target,
                    viewModel: chatsViewModel,
                    appState: appState,
                    onGroupLeft: { groupIdHex in
                        chatsViewModel.markGroupLeft(groupIdHex: groupIdHex)
                        if selectedMessageTarget?.groupIdHex == groupIdHex {
                            selectedMessageTarget = nil
                        }
                    },
                    onGroupDeleted: { groupIdHex in
                        chatsViewModel.removeChatListRow(groupIdHex: groupIdHex)
                        if selectedMessageTarget?.groupIdHex == groupIdHex {
                            selectedMessageTarget = nil
                        }
                    }
                )
            }
        }
        .task(id: availability) {
            if activeDownloaderScope != scope {
                activeDownloaderScope = nil
                await downloader.stopAndDrain()
            }
            guard !Task.isCancelled else { return }
            if let scope {
                activeDownloaderScope = scope
                downloader.resume()
            }
            await model.load(using: appState)
            guard scope != nil else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refreshVersion(using: appState)
            }
        }
        .task(id: filterChatsTaskID(scope: scope)) {
            guard let scope, let chatsViewModel else { return }
            let loaded = await chatsViewModel.allChatFilterItems()
            guard !Task.isCancelled, AccountAttachmentScope(appState: appState) == scope else { return }
            filterChats = loaded
        }
        .onChange(of: appState.activeAccountRef) { _, _ in
            selectedMessageTarget = nil
            filterChats = []
            gallery = nil
            fileShare = nil
            cancelPendingFileShare()
        }
        .onChange(of: model.visualItems.map(\.attachment.id)) { _, validAttachmentIDs in
            guard let current = gallery else { return }
            let validSet = Set(validAttachmentIDs)
            if current.items.contains(where: { !validSet.contains($0.id) }) {
                gallery = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLanguage.didChangeNotification)) { _ in
            model.rebuildMonthSections()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            model.rebuildMonthSections()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            model.rebuildMonthSections()
        }
        .fullScreenCover(item: $gallery) { gallery in
            MessageMediaFullscreenGalleryView(
                gallery: gallery,
                onLoadMedia: mediaLoader,
                onGoToMessage: { itemToken in
                    guard let item = model.itemByID[itemToken] else { return }
                    openSourceMessage(groupIdHex: item.groupIdHex, messageIdHex: item.messageIdHex)
                },
                onDismiss: { self.gallery = nil }
            )
        }
        .sheet(item: $fileShare) { share in
            AttachmentShareSheet(file: share)
        }
        .onDisappear {
            cancelPendingFileShare()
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

    private func allowsAttachmentScope(for item: AccountAttachmentItem) -> Bool {
        let viewerAccountIdHex = appState.activeAccount?.accountIdHex
        let isFromMe = viewerAccountIdHex.map {
            item.senderPubkeyHex.caseInsensitiveCompare($0) == .orderedSame
        } ?? false
        return LockdownModeStore.shared.allowsSender(
            scope: LockdownModeStore.shared.attachmentScope,
            senderAccountIdHex: item.senderPubkeyHex,
            isFromMe: isFromMe,
            viewerAccountKey: viewerAccountIdHex
        )
    }

    private var mediaLoader: ConversationMediaLoader {
        let allowsAuto = allowsAutomaticMediaLoads
        return ConversationMediaLoader { media in
            guard let item = model.itemByAttachmentID[media.id] else {
                throw AttachmentReadError.stale
            }
            if !media.demand.isUserInitiated,
               !AccountAttachmentLibraryPresentation.allowsAutomaticRead(
                   for: item,
                   allowsAutomaticMediaLoads: allowsAuto,
                   allowsAttachmentScope: allowsAttachmentScope(for: item)
               ) {
                throw AttachmentReadError.unavailable
            }
            let request = AccountAttachmentLibraryPresentation.boundedRequest(for: media)
            return try await downloader.data(for: request, groupIdHex: item.groupIdHex, appState: appState)
        } playbackFileURL: { media in
            guard let item = model.itemByAttachmentID[media.id] else {
                throw AttachmentReadError.stale
            }
            if !media.demand.isUserInitiated,
               !AccountAttachmentLibraryPresentation.allowsAutomaticRead(
                   for: item,
                   allowsAutomaticMediaLoads: allowsAuto,
                   allowsAttachmentScope: allowsAttachmentScope(for: item)
               ) {
                throw AttachmentReadError.unavailable
            }
            return try await downloader.playbackFileURL(for: media, groupIdHex: item.groupIdHex, appState: appState)
        } openHandoff: { media, control in
            guard let item = model.itemByAttachmentID[media.id] else {
                throw AttachmentReadError.stale
            }
            return try await downloader.openHandoff(
                for: media,
                groupIdHex: item.groupIdHex,
                appState: appState,
                control: control
            )
        } admitAutomaticAttachment: { media in
            guard let item = model.itemByAttachmentID[media.id],
                  AccountAttachmentLibraryPresentation.allowsAutomaticRead(
                      for: item,
                      allowsAutomaticMediaLoads: allowsAuto,
                      allowsAttachmentScope: allowsAttachmentScope(for: item)
                  ) else {
                return nil
            }
            return await downloader.admitAutomaticAttachment(
                for: media,
                groupIdHex: item.groupIdHex,
                appState: appState
            )
        } verifiedKind: { media in
            downloader.verifiedKind(for: media)
        }
    }

    // MARK: - Chat filter

    private var effectiveFilterChats: [ChatsListViewModel.Item] {
        filterChats.isEmpty ? (chatsViewModel?.items ?? []) : filterChats
    }

    private func chatTitle(for groupIdHex: String) -> String? {
        filterChats.first(where: { $0.id == groupIdHex })?.title
            ?? chatsViewModel?.item(groupIdHex: groupIdHex)?.title
    }

    private func chatFilterMenu(chats: [ChatsListViewModel.Item]) -> some View {
        let selectedTitle = model.selectedGroupIdHex.flatMap { chatTitle(for: $0) }
        return Menu {
            Button {
                Task { await model.selectGroupFilter(nil, using: appState) }
            } label: {
                if model.selectedGroupIdHex == nil {
                    Label("All Chats", systemImage: "checkmark")
                } else {
                    Text("All Chats")
                }
            }
            Divider()
            ForEach(chats) { chat in
                Button {
                    Task { await model.selectGroupFilter(chat.id, using: appState) }
                } label: {
                    if model.selectedGroupIdHex == chat.id {
                        Label(chat.title, systemImage: "checkmark")
                    } else {
                        Text(chat.title)
                    }
                }
            }
        } label: {
            Image(
                systemName: model.selectedGroupIdHex == nil
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .accessibilityLabel("Filter by chat")
        .accessibilityValue(selectedTitle ?? L10n.string("All Chats"))
    }

    // MARK: - Content

    @ViewBuilder
    private var categoryContent: some View {
        switch model.category {
        case .media:
            mediaGridContent
        case .all, .files, .audio:
            listContent
        }
    }

    @ViewBuilder
    private var mediaGridContent: some View {
        let visual = model.visualItems
        if model.waitingForFirstPage {
            centeredStatus { ProgressView() }
        } else if let error = model.loadError, model.items.isEmpty {
            ContentUnavailableView {
                Label("Media and files unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry") { Task { await refresh() } }
            }
        } else if visual.isEmpty {
            ContentUnavailableView {
                Label(
                    emptyTitle(for: .media),
                    systemImage: "photo.on.rectangle.angled"
                )
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(model.visualMonthSections) { section in
                        Text(section.title)
                            .font(.headline)
                            .padding(.horizontal, 16)

                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(section.items) { sectionItem in
                                let accountItem = model.itemByID[sectionItem.id]
                                let autoAllowed = allowsAutomaticMediaLoads
                                    && (accountItem?.metadataLimited == false)
                                GroupSharedMediaThumbnail(
                                    item: sectionItem.attachment,
                                    senderAccountIdHex: sectionItem.senderAccountIdHex,
                                    onLoadMedia: mediaLoader
                                ) { initialData in
                                    openGallery(initialItem: sectionItem.attachment, initialData: initialData)
                                }
                                .environment(\.allowsAutomaticMediaLoads, autoAllowed)
                                .contextMenu {
                                    if let accountItem {
                                        Button("Go to Message", systemImage: "arrow.up.forward.square") {
                                            openSourceMessage(
                                                groupIdHex: accountItem.groupIdHex,
                                                messageIdHex: accountItem.messageIdHex
                                            )
                                        }
                                        Button("Share", systemImage: "square.and.arrow.up") {
                                            Task { await openFile(accountItem) }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 3)
                    }
                }
                .padding(.vertical, 16)
            }
            .scrollIndicators(.hidden)
            .refreshable { await refresh() }
        }
    }

    private var listContent: some View {
        List {
            if model.waitingForFirstPage {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.vertical, 20)
                }
            } else if let error = model.loadError, model.items.isEmpty {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.secondary)
                    Button("Retry") { Task { await refresh() } }
                }
            } else if model.filteredItems.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        Spacer()
                        Label(emptyTitle(for: model.category), systemImage: emptySymbol(for: model.category))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 18)
                        Spacer()
                    }
                }
            } else {
                Section {
                    ForEach(model.filteredItems) { item in
                        attachmentRow(item)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await refresh() }
    }

    private func attachmentRow(_ item: AccountAttachmentItem) -> some View {
        let title = AccountAttachmentLibraryPresentation.rowTitle(for: item)
        let chatTitle = chatTitle(for: item.groupIdHex)
        let subtitle = AccountAttachmentLibraryPresentation.subtitle(for: item, chatTitle: chatTitle)
        return HStack(spacing: 12) {
            Button {
                if item.isVisual {
                    openGallery(initialItem: item.attachment, initialData: nil)
                } else {
                    openSourceMessage(groupIdHex: item.groupIdHex, messageIdHex: item.messageIdHex)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: item.isAudio ? "waveform" : item.attachment.kind.systemImageName)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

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
        .contextMenu {
            Button("Go to Message", systemImage: "arrow.up.forward.square") {
                openSourceMessage(groupIdHex: item.groupIdHex, messageIdHex: item.messageIdHex)
            }
            Button("Share", systemImage: "square.and.arrow.up") {
                Task { await openFile(item) }
            }
        }
    }

    // MARK: - Helpers

    private func emptyTitle(for category: AccountAttachmentCategory) -> String {
        let isFiltered = !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.selectedGroupIdHex != nil
        if model.hasMore {
            switch category {
            case .all:
                return isFiltered
                    ? L10n.string("No matching items in loaded history")
                    : L10n.string("No media or files in loaded history")
            case .media:
                return L10n.string("No photos or videos in loaded messages")
            case .files:
                return L10n.string("No files in loaded messages")
            case .audio:
                return L10n.string("No audio in loaded messages")
            }
        }
        if isFiltered {
            return L10n.string("No matching items")
        }
        switch category {
        case .all:
            return L10n.string("No media or files")
        case .media:
            return L10n.string("No photos or videos")
        case .files:
            return L10n.string("No files")
        case .audio:
            return L10n.string("No voice messages")
        }
    }

    private func emptySymbol(for category: AccountAttachmentCategory) -> String {
        switch category {
        case .all: "tray"
        case .media: "photo.on.rectangle.angled"
        case .files: "doc"
        case .audio: "waveform"
        }
    }

    private func centeredStatus<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openGallery(initialItem: MessageMediaAttachment, initialData: Data?) {
        let visual = AccountAttachmentLibraryPresentation.galleryItems(
            from: model.visualItems,
            openingAttachmentID: initialItem.id
        )
        let attachments = visual.map(\.attachment)
        guard let gallery = MessageMediaGallery(
            items: attachments,
            initialItem: initialItem,
            initialMediaData: initialData,
            messageIdByItemID: Dictionary(
                uniqueKeysWithValues: visual.map { ($0.attachment.id, $0.id) }
            )
        ) else { return }
        self.gallery = gallery
    }

    private func openSourceMessage(groupIdHex: String, messageIdHex: String) {
        guard !groupIdHex.isEmpty, !messageIdHex.isEmpty else { return }
        if let chatsViewModel {
            chatsViewModel.retainDestination(groupIdHex: groupIdHex)
            selectedMessageTarget = ChatsListView.ChatNavigationTarget(
                groupIdHex: groupIdHex,
                messageIdHex: messageIdHex
            )
        } else {
            appState.presentChat(groupIdHex: groupIdHex, messageIdHex: messageIdHex)
        }
    }

    private func refresh() async {
        await model.load(using: appState, force: true)
    }

    @MainActor
    private func openFile(_ item: AccountAttachmentItem) async {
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
