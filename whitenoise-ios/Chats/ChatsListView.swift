import SwiftUI
import UIKit
import MarmotKit

struct ChatsListView: View {
    private struct ConsentRuntimeState: Equatable {
        let generation: Int
        let isReady: Bool
    }

    @State private var conversationSpeech = ConversationSpeech()

    struct SpeechRoute: Equatable {
        let chat: ChatNavigationTarget?
        let settings: Bool
        let account: String?
        let generation: Int
    }

    @State private var showDiagnosticsPrompt = false
    @State private var chatsVisible = false
    @State private var secondarySheetVisible = false

    private var canPresentDiagnostics: Bool {
        appState.diagnosticsConsent.canPresent(
            chatsVisible: chatsVisible && path.isEmpty && !showSettings,
            anotherSheetVisible: showNewChat || secondarySheetVisible || showBulkLeaveConfirmation
                || appState.erasureState.shouldPresentRecovery(
                    runtimeReady: appState.canUseRuntimeForLocalForegroundWork
                )
                || appState.pendingWipeReport != nil || appState.restoreSignUpPresentation,
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork && appState.activeAccountRef != nil,
            chatNavigationPending: appState.pendingChatId != nil
        )
    }

    private var newDeviceOfferPresented: Bool {
        let offered: Bool = appState.deviceLinks.offersNewDeviceLink
        let visible: Bool = chatsVisible && !showDiagnosticsPrompt && !secondarySheetVisible
        return offered && visible
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appDensity) private var density
    @ScaledMetric(relativeTo: .title3) private var selectionIndicatorWidth = 24.0
    @ScaledMetric(relativeTo: .body) private var selectionActionDiameter = 44.0
    @Environment(AppState.self) private var appState
    @State private var viewModel: ChatsListViewModel?
    @State private var showNewChat = false
    @State private var showSettings = false
    @State private var showDevices = false
    /// Regular width: Settings' Share and Connect, shown in the detail column.
    @State private var showShareInDetail = false
    @State private var showChatSyncInfo = false
    @State private var showAddProfile = false
    @State private var dismissAddProfileAfterSettingsRemoval = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The selected chat's identifiers, restored into the split detail column. No message content.
    @SceneStorage("chats.selectedGroupIdHex") private var storedSelectedGroupIdHex: String?
    @SceneStorage("chats.selectedAccountRef") private var storedSelectedAccountRef: String?
    @State private var selectionRestored = false
    @State private var storedSelectionLoadingGroupIdHex: String?
    /// The reader's place in the open chat. Held here, outside the layout that a width change replaces.
    @State private var readerPlace: ReaderPlace?
    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    /// The selection is the navigation path: the detail column (regular width) or the pushed chat (compact).
    @State private var path: [ChatNavigationTarget] = []
    @State private var search = ChatListSearchPresentation()
    @State private var bodySearch = ChatListMessageSearchController()
    @State private var identifierQuery = RecipientQueryModel()
    @State private var scope: ChatScope = .active
    @State private var listViewport = ChatListViewport()
    @State private var selectedChatIds = Set<String>()
    @State private var chatListEditMode: EditMode = .inactive
    @State private var showBulkDeleteConfirmation = false
    @State private var pendingSingleDelete: LocalDeleteTarget?
    @State private var deletingChatIds = Set<String>()
    @State private var updatingChatIds = Set<String>()
    @State private var leaveActionState = ChatListLeaveActionState()
    @State private var leaveConfirmationContext: ChatLeaveOperation.Context?
    /// An admin's step-down before leaving is a group change MDK can refuse.
    @State private var leaveAdvisoryPrompter = GroupChangeAdvisoryPrompter()
    @State private var bulkDeleteInProgress = false
    @State private var bulkLeave = ChatListBulkLeaveState()
    @State private var showBulkLeaveConfirmation = false
    @State private var bulkLeaveRequest: BulkLeaveRequest?
    @State private var pendingMute: MuteTarget?
    @State private var isUpdatingPinnedOrder = false
    @State private var isPinMutationInProgress = false
    @State private var blockedUsers = BlockedUsersModel()
    @State private var isMarkingAllRead = false

    private struct BulkLeaveRequest {
        let context: ChatLeaveOperation.Context
        let targets: [ChatListLeavePresentation.Target]
    }

    private struct LocalDeleteTarget: Equatable {
        let id: String
        let title: String
    }

    private struct MuteTarget {
        let id = UUID()
        let accountIdHex: String
        let accountRef: String
        let groupIds: [String]
        let fromSelection: Bool
    }

    private struct VisibleRowsKey: Equatable {
        let scope: ChatScope
        let searchText: String
        let revision: Int
        let visibleRowIds: Set<String>
    }

    private struct BodySearchKey: Equatable {
        let accountRef: String?
        let runtimeGeneration: Int
        let erasureGeneration: Int
        let isRuntimeAvailable: Bool
        let isActive: Bool
        let query: String
        let scope: ChatScope
        let candidateGroupIds: Set<String>
        let blockedAccountIds: Set<String>?
    }

    enum ChatScope: CaseIterable, Hashable {
        case active, unread, archived, left

        var chatListView: ChatListViewFfi {
            switch self {
            case .active: .chats
            case .unread: .unread
            case .archived: .archived
            case .left: .left
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .active: "Chats"
            case .unread: "Unread"
            case .archived: "Archived"
            case .left: "Left"
            }
        }

        var systemImage: String {
            switch self {
            case .active: "bubble.left.and.bubble.right"
            case .unread: "message.badge"
            case .archived: "archivebox"
            case .left: "rectangle.portrait.and.arrow.right"
            }
        }
    }

    struct ReaderPlace: Equatable {
        /// The selected navigation the place was read under; a fresh open has a new one.
        let navigationId: UUID
        let groupIdHex: String
        /// Nil at the live tail.
        let messageIdHex: String?
        let layout: ChatSplitLayout
    }

    struct ChatNavigationTarget: Hashable {
        /// Identifies one selected navigation, so a fresh open never inherits a reader place.
        let navigationId: UUID
        let groupIdHex: String
        let messageIdHex: String?
        let unreadMessageIdHex: String?
        let searchHighlightQuery: String?
        let performance: ConversationOpenPerformance?

        init(
            groupIdHex: String,
            messageIdHex: String? = nil,
            unreadMessageIdHex: String? = nil,
            searchHighlightQuery: String? = nil,
            performance: ConversationOpenPerformance? = nil,
            navigationId: UUID = UUID()
        ) {
            self.navigationId = navigationId
            self.performance = performance
            self.groupIdHex = groupIdHex
            let messageId = messageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.messageIdHex = messageId?.isEmpty == false ? messageId : nil
            let unreadMessageId = unreadMessageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.unreadMessageIdHex = unreadMessageId?.isEmpty == false ? unreadMessageId : nil
            let highlight = searchHighlightQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.searchHighlightQuery = highlight?.isEmpty == false ? highlight : nil
        }

        // Retries of the same navigation attempt construct a new ChatNavigationTarget with
        // the same destination and performance token, so `navigationId` stays outside value equality.
        static func == (lhs: ChatNavigationTarget, rhs: ChatNavigationTarget) -> Bool {
            lhs.groupIdHex == rhs.groupIdHex
                && lhs.messageIdHex == rhs.messageIdHex
                && lhs.unreadMessageIdHex == rhs.unreadMessageIdHex
                && lhs.searchHighlightQuery == rhs.searchHighlightQuery
                && lhs.performance == rhs.performance
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(groupIdHex)
            hasher.combine(messageIdHex)
            hasher.combine(unreadMessageIdHex)
            hasher.combine(searchHighlightQuery)
            hasher.combine(performance)
        }
    }


    var body: some View {
        liveList.modifier(ConversationSpeechSession(speech: conversationSpeech,
            route: SpeechRoute(chat: path.last, settings: showSettings, account: appState.activeAccountRef,
                               generation: appState.runtimeGeneration)))
    }

    @ViewBuilder private var liveList: some View {
        let visibleRows = viewModel.map(currentRows) ?? []
        let visibleRowIds = Set(visibleRows.map(\.id))
        let visibleRowsKey = VisibleRowsKey(
            scope: scope,
            searchText: search.query,
            revision: viewModel?.visibleRowsRevision ?? 0,
            visibleRowIds: visibleRowIds
        )
        Group {
            if ChatSplitSelection.layout(for: sizeClass) == .split {
                NavigationSplitView(columnVisibility: $splitVisibility) {
                    splitSidebar(visibleRows: visibleRows, visibleRowIds: visibleRowIds, visibleRowsKey: visibleRowsKey)
                } detail: {
                    splitDetail
                }
                // The column keeps its own pushed pages (e.g. Settings sub-pages), which
                // an identity on its content does not clear. Rebuilding the split on a
                // mode change discards them when Settings opens or closes.
                .id(splitMode)
            } else {
                NavigationStack(path: $path) {
                    chatListColumn(visibleRows: visibleRows, visibleRowIds: visibleRowIds, visibleRowsKey: visibleRowsKey)
                        .navigationDestination(for: ChatNavigationTarget.self) { target in
                            chatDestination(for: target)
                        }
                        .navigationDestination(isPresented: $showDevices) {
                            LinkedDevicesView()
                        }
                        .navigationDestination(isPresented: $showSettings) {
                            settingsScreen
                        }
                }
            }
        }
        // Kept outside the sidebar so they stay live while Settings replaces the list.
        .onChange(of: appState.activeAccountRef) { oldAccount, newAccount in
            // A query typed against the previous profile's chats must not
            // survive into the next one's list.
            exitSearch()
            pendingMute = nil
            endSelectionMode()
            // A conversation from the previous account must not stay in the detail column.
            path = ChatSplitSelection.pathAfterAccountChange(path, from: oldAccount, to: newAccount)
            readerPlace = nil
        }
        .onChange(of: appState.appDataErasureGeneration) { _, _ in
            exitSearch()
        }
        .onChange(of: bodySearchKey) { _, _ in
            syncBodySearch()
        }
        .onReceive(appState.chatListSearchInvalidations) { invalidation in
            guard search.isActive,
                  search.isFiltering,
                  invalidation.matches(
                      accountRef: appState.activeAccountRef,
                      accountIdHex: appState.activeAccount?.accountIdHex
                  )
            else { return }
            bodySearch.invalidateGroup(
                invalidation.groupIdHex,
                includeTextMatch: invalidation.kind == .groupStateChanged
            )
        }
        .onChange(of: sizeClass) { _, _ in
            // Width changes can make the stored chat restorable (e.g. after a compact start).
            restoreSelectionIfNeeded()
        }
        .onChange(of: showSettings) { _, isOpen in
            // Closing Settings returns the selected chat to the detail column.
            if !isOpen {
                showDevices = false
                showShareInDetail = false
            }
        }
        // The stored chat's row may arrive after the first bind; retry as rows change.
        .onChange(of: viewModel?.visibleRowsRevision) { _, _ in
            restoreSelectionIfNeeded()
        }
        .sheet(isPresented: $showAddProfile, onDismiss: {
            secondarySheetVisible = false
            dismissAddProfileAfterSettingsRemoval = false
        }) {
            AddProfileSheet(onCompletion: completeAddedProfile)
        }
        .task(id: dismissAddProfileAfterSettingsRemoval && !showSettings) {
            guard dismissAddProfileAfterSettingsRemoval, !showSettings else { return }
            // Let Settings leave the navigation stack beneath the opaque sheet first.
            await Task.yield()
            guard !Task.isCancelled, dismissAddProfileAfterSettingsRemoval, !showSettings else { return }
            showAddProfile = false
        }
        // Warm path: a chat created / deep-linked while the list is on screen.
        .onChange(of: appState.navigation.pendingChatPerformance?.id) { _, _ in
            if appState.pendingChatId != nil { consumePendingChat() }
        }
        // Cold path: a deep link that set pendingChatId before this appeared.
        .task { consumePendingChat() }
        // Account-keyed bindings live here, not in the sidebar column, so they
        // follow the active account while Settings replaces the list at regular width.
        .task(id: subscriptionScope) {
            // The inbox needs the block list so a direct chat with a
            // blocked peer can say so instead of previewing their message.
            await blockedUsers.run(using: appState, target: nil)
        }
        .task(id: BlockedAuthorsToken(
            account: appState.activeAccountRef,
            accountIdHexes: blockedUsers.blockedAccountIds(for: appState.activeAccountRef),
            isViewModelReady: viewModel != nil
        )) {
            viewModel?.applyBlockedAccounts(
                blockedUsers.blockedAccountIds(for: appState.activeAccountRef), account: appState.activeAccountRef
            )
        }
        .task(id: subscriptionScope) {
            // Own both creation and binding here so bind() can't be skipped
            // by a nil viewModel: the lazy-creation task could fire after
            // this one, leaving the list permanently empty and unbound.
            let vm = viewModel ?? ChatsListViewModel(appState: appState)
            if viewModel == nil { viewModel = vm }
            vm.refreshExpiredPreviews()
            if subscriptionScope.isRuntimeAvailable {
                listViewport.reset()
            }
            let viewport = listViewport
            vm.windowWillChange = { [weak viewport] snapshot in viewport?.prepare(for: snapshot) }
            await vm.bind(accountRef: appState.activeAccountRef, force: true, mode: listMode)
            restoreSelectionIfNeeded()
        }
    }

    /// Regular width: the sidebar is the chat list, or Settings while it is open.
    @ViewBuilder
    private func splitSidebar(
        visibleRows: [ChatsListViewModel.Item],
        visibleRowIds: Set<String>,
        visibleRowsKey: VisibleRowsKey
    ) -> some View {
        if showSettings {
            settingsScreen
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showSettings = false } label: {
                            Label("Chats", systemImage: "chevron.backward")
                        }
                        .tint(SidebarPalette.label)
                    }
                }
                // The system grey selection, not the app's primary-tinted black. Row labels
                // use the adaptive label color, so the selected row stays dark in light mode.
                .tint(SidebarPalette.selectionBackground)
        } else {
            chatListColumn(visibleRows: visibleRows, visibleRowIds: visibleRowIds, visibleRowsKey: visibleRowsKey)
        }
    }

    /// The chat list shared by both layouts. Navigation destinations are added by
    /// the layout that owns them, because a sidebar cannot push.
    @ViewBuilder
    private func chatListColumn(
        visibleRows: [ChatsListViewModel.Item],
        visibleRowIds: Set<String>,
        visibleRowsKey: VisibleRowsKey
    ) -> some View {
        // Built in stages: one modifier chain this long exceeds the type checker's budget.
        let listColumn = VStack(spacing: 0) {
                Group {
                    if let viewModel {
                        content(viewModel: viewModel, rows: visibleRows)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .scrollDismissesKeyboard(.interactively)
            .sensoryFeedback(.selection, trigger: selectionMode) { _, isSelecting in isSelecting }
            .safeAreaInset(edge: .bottom) {
                if selectionMode, viewModel != nil {
                    chatSelectionBar(visibleRows: visibleRows)
                } else if search.isActive {
                    WNSearchBar(
                        query: $search.query,
                        prompt: "Search Chats",
                        onClose: exitSearch
                    )
                }
            }
            .modifier(
                ChatListReadAllBottomBar(
                    isVisible: !selectionMode
                        && scope == .unread
                        && viewModel?.items.contains(where: \.hasUnread) == true,
                    isLoading: isMarkingAllRead,
                    action: { Task { await markAllChatsRead() } }
                )
            )
            .task(id: visibleRowsKey) {
                selectedChatIds = ChatListSelection.reconcile(selectedChatIds, visibleIds: visibleRowIds)
            }
            // The bulk-leave sheet stays up while it waits, so it shows the prompt itself.
            .groupChangeAdvisoryAlert(leaveAdvisoryPrompter, isEnabled: !showBulkLeaveConfirmation)
        let titledColumn = listColumn
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selectionMode {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(ChatListSelection.allSelected(selectedChatIds, visibleIds: visibleRowIds)
                               ? L10n.string("Deselect All") : L10n.string("Select All")) {
                            withAnimation(selectionAnimation) {
                                selectedChatIds = ChatListSelection.togglingAll(selectedChatIds, visibleIds: visibleRowIds)
                            }
                        }
                        .tint(.primary)
                        .disabled(selectionMutationInProgress || visibleRows.isEmpty)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Close", systemImage: "xmark") { endSelectionMode() }
                            .labelStyle(.iconOnly)
                            .tint(.primary)
                            .disabled(selectionMutationInProgress)
                    }
                } else {
                    // Stage Manager window controls sit over the leading edge at regular width.
                    if sizeClass == .regular, #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarLeading)
                    }
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .topBarLeading) {
                            settingsButton
                        }
                        .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            settingsButton
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        filterMenu
                            .tint(.primary)
                        if !search.isActive {
                            searchButton
                                .tint(.primary)
                        }
                        newChatButton
                            .tint(.primary)
                    }
                }
            }
            .compatibleTopSafeAreaBar(belowNavigationBar: true) {
                VStack(spacing: 0) {
                    if appState.isConnectivityCatchUpInProgress {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Syncing…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Account-wide notices; group-scoped ones show in their conversation.
                    ForEach(appState.historyNotices.accountNotices, id: \.noticeId) { notice in
                        HistoryNoticeBanner(
                            message: HistoryNoticePresentation.message(for: notice.cause),
                            isDismissing: appState.historyNotices.dismissing.contains(notice.noticeId)
                        ) {
                            Task { _ = await appState.historyNotices.dismiss([notice.noticeId], using: appState) }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }

                    let deviceBanner = appState.deviceLinks.attentionBanner(
                        using: appState,
                        hasVisibleChats: !visibleRows.isEmpty
                    )
                    if let banner = deviceBanner {
                        DeviceAttentionBannerView(
                            banner: banner,
                            onOpenDevices: { showDevices = true },
                            onShowChatSyncInfo: { showChatSyncInfo = true }
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }

                    if !appState.historyNotices.accountNotices.isEmpty || deviceBanner != nil {
                        Color.clear
                            .frame(height: 6)
                    }
                }
            }
            .task(id: "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntime)") {
                await appState.historyNotices.refresh(using: appState)
            }
            .animation(.smooth(duration: 0.2), value: appState.isConnectivityCatchUpInProgress)
            .background { keyboardShortcutButtons(rows: visibleRows) }
        let observedColumn = titledColumn
            .onAppear {
                chatsVisible = true
                appState.productAnalytics.record(.screen(.inbox))
                if appState.openSettingsAfterProfileSelection {
                    appState.openSettingsAfterProfileSelection = false
                    openSettings()
                }
                if canPresentDiagnostics { showDiagnosticsPrompt = true }
            }
            .onDisappear { chatsVisible = false }
            .onChange(of: path) { oldPath, newPath in
                for target in oldPath where !newPath.contains(target) {
                    if appState.navigation.pendingChatPerformance !== target.performance {
                        target.performance?.finish(.cancelled, recorder: appState.productAnalytics)
                    }
                }
            }
            .onChange(of: appState.openSettingsAfterProfileSelection) {
                if appState.openSettingsAfterProfileSelection {
                    appState.openSettingsAfterProfileSelection = false
                    openSettings()
                }
            }
            .onChange(of: canPresentDiagnostics) {
                if canPresentDiagnostics { showDiagnosticsPrompt = true }
            }
            .modifier(ChatListIdentifierProfileRouting(
                query: search.query,
                identifierQuery: identifierQuery,
                onOpenProfile: exitSearch
            ))
            // Chats owns the consent read: bootstrap's own refresh runs while the
            // phase is still `.bootstrapping`, so it cannot see the runtime.
            .task(id: ConsentRuntimeState(
                generation: appState.runtimeGeneration,
                isReady: appState.canUseLiveRuntime
            )) {
                guard appState.canUseLiveRuntime else { return }
                await appState.diagnosticsConsent.reload(using: appState)
            }
            // Only on the device that just finished setup. Waits for the consent
            // sheet and other sheets, which would swallow an alert raised under them.
            .alert(
                "Signed in on another device?",
                isPresented: Binding(
                    get: { newDeviceOfferPresented },
                    set: { (isOn: Bool) in
                        if !isOn { appState.deviceLinks.dismissNewDeviceOffer() }
                    }
                )
            ) {
                Button("Not Now", role: .cancel) {}
                Button(LinkThisDeviceCopy.action) { appState.deviceLinks.linkFromNewDeviceOffer() }
            } message: {
                Text(LinkThisDeviceCopy.offer)
            }
        let presentedColumn = observedColumn
            .sheet(isPresented: $showDiagnosticsPrompt) {
                DiagnosticsConsentSheet()
                    .appAppearance()
            }
            .sheet(isPresented: $showNewChat, onDismiss: { secondarySheetVisible = false }) {
                NewChatFlowView()
                    .onAppear { secondarySheetVisible = true }
                    .appAppearance()
            }
            .sheet(isPresented: $showChatSyncInfo, onDismiss: { secondarySheetVisible = false }) {
                let closedInfo = appState.deviceLinks.infoSheetClosedChats
                LinkedDevicesChatSyncInfoSheet(
                    closedChats: closedInfo.count,
                    isFromOtherDevice: closedInfo.isFromOtherDevice
                )
                    .onAppear { secondarySheetVisible = true }
                    .appAppearance()
            }
            .sheet(item: incomingFileShareBinding, onDismiss: { secondarySheetVisible = false }) { _ in
                IncomingFileChatPicker(
                    readiness: "\(viewModel?.currentAccount ?? "")/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntimeWork)",
                    loadDestinations: { try await viewModel?.incomingFileDestinations() },
                    onSelect: { appState.sendIncomingFiles(toGroupIdHex: $1, accountRef: $0) },
                    onCancel: { appState.discardIncomingFiles() }
                )
                .onAppear { secondarySheetVisible = true }
                .appAppearance()
            }
        presentedColumn
            .onAppear {
                // Reflect messages we sent from a conversation (which emit no
                // event) when returning to the list.
                viewModel?.refreshDisplayProjections()
                Task { await viewModel?.refreshRows() }
            }
            .onChange(of: appState.profileRefreshGeneration) { _, _ in
                viewModel?.refreshDisplayProjections()
            }
            .onChange(of: appState.conversationDraftStore.pendingSendHandoffGeneration) { _, _ in
                viewModel?.refreshDisplayProjections()
            }
            // Previews flatten Markdown timestamps with the current locale.
            .onChange(of: appState.markdownTimestampClock.formatGeneration) { _, _ in
                viewModel?.refreshDisplayProjections()
            }
            .onChange(of: appState.runtimeGeneration) { _, _ in
                pendingMute = nil
                bulkLeave.cancelConfirmation()
                showBulkLeaveConfirmation = false
                bulkLeaveRequest = nil
            }
            .onChange(of: path.count) { oldCount, count in
                if count > 0 || (oldCount > 0 && count == 0) {
                    exitSearch()
                }
                if oldCount > 0 && count == 0 {
                    viewModel?.refreshDisplayProjections()
                }
            }
            .onChange(of: path) { _, newPath in
                storedSelectedGroupIdHex = newPath.last?.groupIdHex
                storedSelectedAccountRef = newPath.isEmpty ? nil : appState.activeAccountRef
                // A layout change keeps the same path entry, so only a closed or replaced navigation clears it.
                if newPath.last?.navigationId != readerPlace?.navigationId {
                    readerPlace = nil
                }
            }
            .onDisappear {
                // Sign-out clears the active account before this list is removed, so
                // no stored chat survives it.
                if appState.activeAccountRef == nil {
                    storedSelectedGroupIdHex = nil
                    storedSelectedAccountRef = nil
                }
            }
    }

    private var incomingFileShareBinding: Binding<IncomingFileShare?> {
        Binding(
            get: { appState.navigation.incomingFileShare },
            set: { share in
                if share == nil, appState.navigation.incomingFileShare != nil {
                    appState.discardIncomingFiles()
                }
            }
        )
    }

    private func completeAddedProfile() {
        guard showAddProfile, !dismissAddProfileAfterSettingsRemoval else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showSettings = false
            dismissAddProfileAfterSettingsRemoval = true
        }
    }

    /// Navigate into a chat requested via `AppState.pendingChatId`, closing any
    /// presenting sheets (composer, account switcher and its nested QR/profile
    /// sheets) so the pushed conversation lands on top.
    ///
    /// Two-phase on purpose: replacing the path in one shot while a deep
    /// stack (details → profile → flow sheet) is tearing down makes
    /// NavigationStack silently restore the old path. Popping to root always
    /// sticks; the clean push follows once the unwind has settled. The
    /// pending id stays set until the final phase so deeper views' unwind
    /// observers are guaranteed to see it.
    private func consumePendingChat() {
        guard let newId = appState.pendingChatId else { return }
        let performance = appState.navigation.pendingChatPerformance
        showNewChat = false
        showAddProfile = false
        showSettings = false
        showDevices = false
        showChatSyncInfo = false
        exitSearch()
        scope = .active
        path = []
        Task { @MainActor in
            // Cascaded dismissals (flow sheet → profile → details) each take
            // an animation beat, and a push landing mid-cascade gets
            // reverted. No fixed delay wins that race, so push, observe
            // whether the stack kept it, and retry until it sticks.
            for attempt in 0..<8 {
                try? await Task.sleep(nanoseconds: attempt == 0 ? 350_000_000 : 450_000_000)
                guard appState.pendingChatId == newId,
                      appState.navigation.pendingChatPerformance === performance else { return }
                // Re-read the anchor so a newer jump for the same chat wins.
                let target = ChatNavigationTarget(
                    groupIdHex: newId,
                    messageIdHex: appState.pendingChatMessageIdHex,
                    performance: performance
                )
                path = [target]
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard appState.pendingChatId == newId,
                      appState.navigation.pendingChatPerformance === performance else { return }
                if path == [target] {
                    appState.clearPendingChat()
                    return
                }
                path = []
            }
            performance?.finish(.cancelled, recorder: appState.productAnalytics)
            appState.clearPendingChat()
        }
    }

    /// Every exit funnels here; removing the bar takes the keyboard with it.
    private func exitSearch() {
        search.exit()
        bodySearch.invalidate()
    }

    private var bodySearchKey: BodySearchKey {
        let candidates: Set<String>
        if search.isFiltering, let viewModel {
            candidates = Set(scopedRows(viewModel).map(\.id))
        } else {
            candidates = []
        }
        return BodySearchKey(
            accountRef: appState.activeAccountRef,
            runtimeGeneration: appState.runtimeGeneration,
            erasureGeneration: appState.appDataErasureGeneration,
            isRuntimeAvailable: appState.canUseLiveRuntimeWork,
            isActive: search.isActive,
            query: search.trimmedQuery,
            scope: scope,
            candidateGroupIds: candidates,
            blockedAccountIds: blockedUsers.blockedAccountIds(for: appState.activeAccountRef)
        )
    }

    private func syncBodySearch(force: Bool = false) {
        guard let viewModel,
              let request = ChatListMessageSearchController.makeRequest(
                  isActive: search.isActive,
                  isFiltering: search.isFiltering,
                  isRuntimeAvailable: appState.canUseLiveRuntimeWork,
                  context: ChatListMessageSearchController.ScopeContext(
                      accountRef: appState.activeAccountRef,
                      runtimeGeneration: appState.runtimeGeneration,
                      erasureGeneration: appState.appDataErasureGeneration,
                      view: scope.chatListView
                  ),
                  query: search.trimmedQuery,
                  candidateGroupIds: scopedRows(viewModel).map(\.id),
                  blockedAccountIds: blockedUsers.blockedAccountIds(for: appState.activeAccountRef)
              )
        else {
            bodySearch.invalidate()
            return
        }
        bodySearch.update(request: request, force: force) {
            try appState.currentMarmotClient()
        }
    }

    private func retryBodySearch() {
        syncBodySearch(force: true)
    }

    private var subscriptionScope: SubscriptionScope {
        SubscriptionScope(
            accountRef: appState.activeAccountRef,
            runtimeGeneration: appState.runtimeGeneration,
            isRuntimeAvailable: appState.canUseLiveRuntimeWork,
            mode: listMode
        )
    }

    struct SubscriptionScope: Hashable {
        let accountRef: String?
        let runtimeGeneration: Int
        let isRuntimeAvailable: Bool
        var mode: ChatsListViewModel.ListMode = .complete
    }

    private var listMode: ChatsListViewModel.ListMode {
        if search.isActive || selectionMode { return .complete }
        return .window(scope.chatListView)
    }

    // MARK: - Filter

    private var searchButton: some View {
        Button {
            search.activate()
        } label: {
            Label("Search Chats", systemImage: "magnifyingglass")
                .labelStyle(.iconOnly)
                .foregroundStyle(.primary)
        }
    }

    private var newChatButton: some View {
        Button {
            showNewChat = true
        } label: {
            Label("New Message", systemImage: "plus.bubble")
                .labelStyle(.iconOnly)
                .foregroundStyle(.primary)
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Filter", selection: $scope) {
                ForEach(ChatScope.allCases, id: \.self) { scope in
                    Label(scope.title, systemImage: scope.systemImage)
                        .tag(scope)
                }
            }
        } label: {
            if scope == .active {
                Image(systemName: "line.3.horizontal.decrease")
                    .frame(width: 34, height: 34)
                    .contentShape(.rect)
            } else {
                HStack {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text(scope.title)
                }
                .font(.subheadline)
                .foregroundStyle(Color(.systemBackground))
                .padding(.trailing, 10)
                .frame(height: 34)
                .background {
                    Capsule()
                        .fill(Color.primary)
                        .padding(.leading, -5)
                }
                .contentShape(.capsule)
            }
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Filter chats")
        .accessibilityValue(Text(scope.title))
    }

    // MARK: - List

    @ViewBuilder
    private func content(
        viewModel: ChatsListViewModel,
        rows: [ChatsListViewModel.Item]
    ) -> some View {
        if viewModel.isLoading && rows.isEmpty {
            ProgressView()
        } else if let error = viewModel.loadError {
            ContentUnavailableView(
                "Couldn't load chats",
                systemImage: "exclamationmark.triangle",
                description: Text(error)
            )
        } else {
            // Keep row identity stable when selection controls appear.
            let groupsPinnedRows = scope == .active && !search.isFiltering
            let canReorderPinnedRows = selectionMode && groupsPinnedRows
            let pinnedRows = groupsPinnedRows ? rows.filter(\.isPinned) : []
            let otherRows = groupsPinnedRows ? rows.filter { !$0.isPinned } : []

            List {
                if viewModel.windowSnapshot?.hasMoreBefore == true {
                    windowPageButton(.backward, viewModel: viewModel)
                    Button("Return to newest chats") {
                        listViewport.requestTop()
                        Task { await viewModel.returnWindowToTop() }
                    }
                }
                if search.isFiltering {
                    let searchSections = currentSearchSections(viewModel)
                    if !searchSections.chats.isEmpty {
                        Section("Chats") {
                            ForEach(searchSections.chats) { item in
                                chatListRow(item, bodyMatch: nil)
                            }
                        }
                    }
                    if !searchSections.messages.isEmpty {
                        Section("Messages") {
                            ForEach(searchSections.messages) { row in
                                chatListRow(row.item, bodyMatch: row.bodyMatch, isMessageSearchResult: true)
                            }
                        }
                    }
                    if bodySearch.hadIncompleteResults, !bodySearch.isSearching, !searchSections.isEmpty {
                        Section {
                            HStack(spacing: 12) {
                                Label("Some search results may be missing.", systemImage: "exclamationmark.triangle")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Retry") { retryBodySearch() }
                                    .font(.footnote.weight(.semibold))
                            }
                            .listRowSeparator(.hidden)
                        }
                    }
                } else if groupsPinnedRows {
                    ForEach(pinnedRows) { item in
                        chatListRow(item)
                            .moveDisabled(!canReorderPinnedRows)
                    }
                    .onMove { source, destination in
                        guard canReorderPinnedRows else { return }
                        movePinnedRows(pinnedRows, from: source, to: destination)
                    }

                    ForEach(otherRows) { item in
                        chatListRow(item)
                    }
                } else {
                    ForEach(rows) { item in
                        chatListRow(item)
                    }
                }
                if viewModel.windowSnapshot?.hasMoreAfter == true {
                    windowPageButton(.forward, viewModel: viewModel)
                }
                if let error = viewModel.pageError {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .idle, let id = listViewport.visibleAnchor() {
                    viewModel.setVisibleWindowAnchor(id)
                }
            }
            .environment(\.editMode, $chatListEditMode)
            .listStyle(.plain)
            .compatibleBottomScrollEdgeEffect()
            .overlay {
                if rows.isEmpty { emptyState }
            }
            .refreshable {
                if case .window = viewModel.listMode {
                    listViewport.requestTop()
                    await viewModel.returnWindowToTop()
                } else {
                    await viewModel.refreshRows()
                }
            }
        }
    }

    private func windowPageButton(
        _ direction: ChatListPageDirectionFfi, viewModel: ChatsListViewModel
    ) -> some View {
        Button {
            requestWindowPage(direction, viewModel: viewModel)
        } label: {
            HStack {
                Text(direction == .forward ? L10n.string("Load more chats") : L10n.string("Load previous chats"))
                if viewModel.isPaging { ProgressView() }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(viewModel.isPaging)
        .modifier(TimelinePaginationVisibility(isEnabled: !viewModel.isPaging) {
            requestWindowPage(direction, viewModel: viewModel)
        })
    }

    private func requestWindowPage(_ direction: ChatListPageDirectionFfi, viewModel: ChatsListViewModel) {
        if let id = listViewport.visibleAnchor() { viewModel.setVisibleWindowAnchor(id) }
        Task { await viewModel.pageWindow(direction) }
    }

    private func chatListRow(
        _ item: ChatsListViewModel.Item,
        bodyMatch: ChatListMessageMatch? = nil,
        isMessageSearchResult: Bool = false
    ) -> some View {
        let isDeleting = deletingChatIds.contains(item.id)
        let isUpdating = updatingChatIds.contains(item.id)
        let isPreparingLeave = leaveActionState.preparingGroupIds.contains(item.id)
        let isLeaving = leaveActionState.leavingGroupIds.contains(item.id)
        let rowActionInProgress = isDeleting || isUpdating || isPreparingLeave || isLeaving || bulkLeave.isBusy
        // Regular width: the row whose conversation fills the detail column keeps the sidebar's selection grey.
        let isOpenInSplit = ChatSplitSelection.layout(for: sizeClass) == .split
            && path.last?.groupIdHex == item.id

        return HStack(spacing: 12) {
            if selectionMode {
                Image(systemName: selectedChatIds.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedChatIds.contains(item.id) ? Color.accentColor : .secondary)
                    .font(.title3)
                    .frame(width: selectionIndicatorWidth)
                    .accessibilityHidden(true)
            }
            ChatRow(item: item, bodyMatch: bodyMatch)
            if isDeleting {
                ProgressView()
                    .accessibilityLabel("Deleting…")
            } else if isLeaving {
                HStack(spacing: 6) {
                    ProgressView()
                    Text("Leaving…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if isPreparingLeave {
                ProgressView()
            } else if isUpdating {
                ProgressView()
            }
        }
        .background {
            if let sequence = viewModel?.windowSnapshot?.sequence {
                ChatListRowAnchor(groupId: item.id, sequence: sequence, viewport: listViewport)
            }
        }
        .contentShape(.rect)
        // Matches the Settings sidebar's selection grey; see splitSidebar.
        .listRowBackground(isOpenInSplit ? SidebarPalette.selectionBackground : Color.clear)
        // Pointer feedback on iPad trackpads and mice; no effect on iPhone.
        .hoverEffect(.highlight)
        .onTapGesture {
            guard !rowActionInProgress else { return }
            if selectionMode {
                withAnimation(selectionAnimation) {
                    selectedChatIds = ChatListSelection.toggling(selectedChatIds, id: item.id)
                }
                Haptics.selection()
            } else {
                navigate(
                    to: item,
                    bodyMatch: bodyMatch,
                    isMessageSearchResult: isMessageSearchResult
                )
            }
        }
        .modifier(ChatListSelectionPress(isEnabled: !selectionMode && !rowActionInProgress) {
            beginSelectionMode(id: item.id)
        })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        // In selection mode the trait is the bulk selection; the open chat is only indicated outside it.
        .accessibilityAddTraits(
            (selectionMode ? selectedChatIds.contains(item.id) : isOpenInSplit) ? .isSelected : []
        )
        .accessibilityActions {
            if !selectionMode, !rowActionInProgress {
                Button("Select chat") {
                    beginSelectionMode(id: item.id)
                }
            }
        }
        .swipeActions(edge: .leading) {
            if !selectionMode, !rowActionInProgress {
                leadingSwipeActions(for: item)
            }
        }
        .swipeActions(edge: .trailing) {
            if !selectionMode, !rowActionInProgress {
                swipeActions(for: item)
            }
        }
        .confirmationDialog(
            singleDeleteConfirmationTitle,
            isPresented: singleDeleteConfirmationPresented(for: item.id),
            titleVisibility: .visible
        ) {
            if let target = pendingSingleDelete {
                Button("Delete Chat", role: .destructive) {
                    pendingSingleDelete = nil
                    Task { _ = await deleteLocal(groupIdHex: target.id) }
                }
            }
            Button("Cancel", role: .cancel) { pendingSingleDelete = nil }
        } message: {
            Text("This permanently removes the chat and its messages from this device. Signing in again won’t restore them.")
        }
        .confirmationDialog(
            leaveConfirmationTitle,
            isPresented: leaveConfirmationPresented(for: item.id),
            titleVisibility: .visible
        ) {
            if let target = leaveActionState.pendingConfirmation {
                Button("Leave Chat", role: .destructive) {
                    startConfirmedLeave(target)
                }
            }
            Button("Cancel", role: .cancel) {
                leaveActionState.cancelConfirmation()
            }
        } message: {
            Text(ChatListLeavePresentation.confirmationMessage)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(
            top: density.metrics.chatRowVerticalInset,
            leading: 16,
            bottom: density.metrics.chatRowVerticalInset,
            trailing: 16
        ))
        .background(alignment: .trailing) {
            if let target = pendingMute, !target.fromSelection, target.groupIds == [item.id] {
                mutePicker(target: target, item: item)
                    .id(target.id)
                    .frame(width: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if search.isFiltering {
            switch identifierQuery.resolution {
            case .resolving:
                ProgressView()
            case .noProfile:
                ContentUnavailableView(
                    "No profile found for that address.",
                    systemImage: "person.crop.circle.badge.questionmark"
                )
            case .failed:
                ContentUnavailableView {
                    Label("Couldn't check that address.", systemImage: "wifi.exclamationmark")
                } actions: {
                    Button("Retry") { identifierQuery.queryChanged(using: appState) }
                }
            case .idle, .resolved, .invalid:
                switch ChatListSearchEmptyState.resolve(
                    isSearching: bodySearch.isSearching,
                    hadIncompleteResults: bodySearch.hadIncompleteResults
                ) {
                case .searching:
                    ProgressView("Searching…")
                case .incomplete:
                    ContentUnavailableView {
                        Label("Some search results may be missing.", systemImage: "exclamationmark.triangle")
                    } actions: {
                        Button("Retry") { retryBodySearch() }
                    }
                case .noResults:
                    ContentUnavailableView {
                        Label("No Results", systemImage: "magnifyingglass")
                    } description: {
                        Text("Check the spelling or try a different search.")
                    }
                }
            }
        } else if scope == .archived {
            ContentUnavailableView(
                "No Archived Chats",
                systemImage: "archivebox",
                description: Text("Chats you archive will appear here.")
            )
        } else if scope == .unread {
            ContentUnavailableView(
                "No Unread Chats",
                systemImage: "message.badge",
                description: Text("You’re all caught up.")
            )
        } else if scope == .left {
            ContentUnavailableView(
                "No Left Chats",
                systemImage: "rectangle.portrait.and.arrow.right",
                description: Text("Chats you leave or are removed from will appear here.")
            )
        } else if LinkedDevicePresentation.shouldShowLinkedEmptyChatsState(
            hasDeviceGroup: appState.deviceLinks.hasDeviceGroup,
            startedFresh: appState.deviceLinks.startedFresh,
            newDeviceStep: appState.deviceLinks.newDeviceStep
        ) {
            let remoteClosed = appState.deviceLinks.newDeviceClosedChatsCount
            ContentUnavailableView {
                Label("No Multi-Device Chats Yet", systemImage: "laptopcomputer.and.iphone")
            } description: {
                if remoteClosed > 0 {
                    Text(verbatim: L10n.plural(
                        "This device is linked. %lld chats on your other device aren’t ready yet and will turn on automatically once everyone updates White Noise. New chats you start with updated contacts can sync across your linked devices.",
                        Int64(remoteClosed)
                    ))
                } else {
                    Text("This device is linked. Older chats stay on your other device until everyone updates White Noise, then turn on automatically. New chats you start with updated contacts can sync across your linked devices.")
                }
            } actions: {
                WNButton(title: "Why Aren’t My Chats Here?", size: .compact) { showChatSyncInfo = true }
                Button("Devices") { showDevices = true }
                    .buttonStyle(.bordered)
            }
        } else {
            ContentUnavailableView(
                "No Chats",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Start a new chat to send a message.")
            )
        }
    }

    private var selectionMode: Bool { chatListEditMode.isEditing }

    private var selectionMutationInProgress: Bool {
        bulkDeleteInProgress || bulkLeave.isBusy
    }

    private var selectionAnimation: Animation? {
        reduceMotion ? nil : .default
    }

    private func beginSelectionMode(id: String) {
        withAnimation(selectionAnimation) {
            selectedChatIds = [id]
            chatListEditMode = .active
        }
    }

    private func endSelectionMode() {
        showBulkLeaveConfirmation = false
        bulkLeaveRequest = nil
        bulkLeave.clearSelection()
        withAnimation(selectionAnimation) {
            selectedChatIds = []
            chatListEditMode = .inactive
        }
    }

    private func singleDeleteConfirmationPresented(for groupIdHex: String) -> Binding<Bool> {
        Binding(
            get: { pendingSingleDelete?.id == groupIdHex },
            set: { presented in
                if !presented { pendingSingleDelete = nil }
            }
        )
    }

    private var singleDeleteConfirmationTitle: String {
        guard let target = pendingSingleDelete else { return L10n.string("Delete chat from this device?") }
        return L10n.formatted("Delete “%@” from this device?", target.title)
    }

    private func leaveConfirmationPresented(for groupIdHex: String) -> Binding<Bool> {
        Binding(
            get: { leaveActionState.pendingConfirmation?.groupIdHex == groupIdHex },
            set: { presented in
                if !presented {
                    leaveActionState.cancelConfirmation()
                }
            }
        )
    }

    private var leaveConfirmationTitle: String {
        guard let target = leaveActionState.pendingConfirmation else {
            return L10n.string("Leave this chat?")
        }
        return ChatListLeavePresentation.confirmationTitle(for: target)
    }

    private func chatSelectionBar(visibleRows: [ChatsListViewModel.Item]) -> some View {
        let items = visibleRows.filter { selectedChatIds.contains($0.id) }
        let archiveAction = ChatListSelection.bulkArchiveAction(archivedFlags: items.map(\.isArchived))
        let departureActions = items.map(\.departureAction)
        let canDeleteLocally = ChatListSelection.canDeleteLocally(departureActions)

        return ChatListSelectionBar(count: items.count) {
            selectionAction(
                archiveAction == .unarchive ? "Unarchive" : "Archive",
                systemImage: archiveAction == .unarchive ? "tray.and.arrow.up" : "archivebox"
            ) {
                let archived = archiveAction == .archive
                for id in items.map(\.id) {
                    await setArchived(groupIdHex: id, archived: archived)
                }
                endSelectionMode()
            }
            .disabled(selectionMutationInProgress || items.contains {
                guard let actions = $0.actions else { return false }
                return archiveAction == .unarchive ? !actions.canRestore : !actions.canArchive
            })
        } trailing: {
            HStack(spacing: 12) {
                selectionMoreMenu(items)

                if bulkDeleteInProgress {
                    ProgressView()
                        .frame(width: selectionActionDiameter, height: selectionActionDiameter)
                        .wnLiftedChrome(in: .circle)
                        .accessibilityLabel("Deleting…")
                } else if canDeleteLocally {
                    selectionAction("Delete", systemImage: "trash", role: .destructive) {
                        showBulkDeleteConfirmation = true
                    }
                    .disabled(bulkLeave.isBusy)
                    .confirmationDialog(
                        L10n.plural("Delete %lld chats from this device?", Int64(items.count)),
                        isPresented: $showBulkDeleteConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Chats", role: .destructive) {
                            startBulkDelete(items)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This permanently removes these chats and their messages from this device. Signing in again won’t restore them.")
                    }
                }
            }
        }
        .sheet(isPresented: $showBulkLeaveConfirmation, onDismiss: {
            bulkLeaveRequest = nil
            bulkLeave.cancelConfirmation()
        }) {
            if let request = bulkLeaveRequest {
                ChatListLeaveConfirmationSheet(count: request.targets.count) {
                    await confirmBulkLeave(request)
                }
                .groupChangeAdvisoryAlert(leaveAdvisoryPrompter)
            }
        }
    }

    @ViewBuilder
    private func selectionMoreMenu(_ items: [ChatsListViewModel.Item]) -> some View {
        let canMute = !items.isEmpty && !items.contains {
            guard let actions = $0.actions else { return $0.departureAction == nil }
            return !actions.canMute && !actions.canUnmute
        }
        let targets = items.filter { $0.departureAction == .leave }.map {
            ChatListLeavePresentation.Target(groupIdHex: $0.id, title: $0.title)
        }
        ChatSelectionButton(title: L10n.string("More"), systemImage: "ellipsis", menu: {
            var actions: [UIMenuElement] = []
            if canMute,
               let target = muteTarget(groupIds: items.map(\.id), fromSelection: true) {
                if ChatListSelection.bulkMuteMutes(mutedFlags: items.map(\.isMuted)) {
                    actions.append(UIMenu(title: L10n.string("Mute"), image: UIImage(systemName: "bell.slash"), children:
                        ChatMuteDuration.allCases.map { duration in
                            UIAction(title: duration.title) { _ in
                                updateMute(.mute(duration), target: target)
                            }
                        }
                    ))
                } else {
                    actions.append(UIAction(title: L10n.string("Unmute"), image: UIImage(systemName: "bell")) { _ in
                        updateMute(.unmute, target: target)
                    })
                }
            }
            if !targets.isEmpty, let accountRef = appState.activeAccountRef {
                let context = ChatLeaveOperation.Context(accountRef: accountRef, runtimeGeneration: appState.runtimeGeneration)
                actions.append(UIAction(
                    title: targets.count == 1 ? L10n.string("Leave Chat") : L10n.string("Leave Chats"),
                    image: UIImage(systemName: "rectangle.portrait.and.arrow.right"),
                    attributes: .destructive
                ) { _ in
                    guard selectionMode, leaveContextIsCurrent(context) else { return }
                    bulkLeaveRequest = BulkLeaveRequest(context: context, targets: targets)
                    showBulkLeaveConfirmation = true
                })
            }
            return actions
        })
        .id([appState.activeAccountRef ?? "", String(appState.runtimeGeneration)] + items.map(\.id).sorted())
        .disabled((!canMute && targets.isEmpty) || selectionMutationInProgress
                  || !appState.canUseRuntimeForLocalForegroundWork)
    }

    private func selectionAction(
        _ title: String.LocalizationValue,
        systemImage: String,
        role: ButtonRole? = nil,
        perform: @escaping () async -> Void
    ) -> some View {
        ChatSelectionButton(
            title: L10n.string(title),
            systemImage: systemImage,
            isDestructive: role == .destructive,
            action: { Task { await perform() } }
        )
        .disabled(selectedChatIds.isEmpty)
    }

    private func scopedRows(_ viewModel: ChatsListViewModel) -> [ChatsListViewModel.Item] {
        let base: [ChatsListViewModel.Item]
        switch scope {
        case .active:
            base = viewModel.items.filter { !$0.belongsToLeft }
        case .archived:
            base = viewModel.archivedItems.filter { !$0.belongsToLeft }
        case .unread:
            base = viewModel.items.filter { !$0.belongsToLeft && !$0.row.pendingConfirmation && ($0.hasUnread || $0.row.manuallyMarkedUnread) }
        case .left:
            base = (viewModel.items + viewModel.archivedItems).filter(\.belongsToLeft)
        }
        let baseIDs = Set(base.map(\.id))
        let retained = selectionMode ? (viewModel.items + viewModel.archivedItems).filter {
            bulkLeave.retainedIDs.contains($0.id) && !baseIDs.contains($0.id)
        } : []
        return base + retained
    }

    private func currentSearchSections(
        _ viewModel: ChatsListViewModel
    ) -> ChatListSearchResultMerger.Sections<ChatsListViewModel.Item> {
        ChatListSearchResultMerger.sections(
            scopedItems: scopedRows(viewModel),
            query: search.trimmedQuery,
            id: \.id,
            chatHaystack: \.chatSearchHaystack,
            messageHaystack: \.messageSearchHaystack,
            textMatchedGroupIds: bodySearch.textMatchedGroupIds,
            bodyMatchesByGroupId: bodySearch.bodyMatchesByGroupId
        )
    }

    private func currentRows(_ viewModel: ChatsListViewModel) -> [ChatsListViewModel.Item] {
        if case .window = viewModel.listMode {
            return viewModel.windowSnapshot?.rows.compactMap { viewModel.item(groupIdHex: $0.row.groupIdHex) } ?? []
        }
        guard search.isFiltering else { return scopedRows(viewModel) }
        return currentSearchSections(viewModel).uniqueRows(id: \.id).map(\.item)
    }

    @MainActor
    private func movePinnedRows(
        _ pinnedRows: [ChatsListViewModel.Item],
        from source: IndexSet,
        to destination: Int
    ) {
        guard !isUpdatingPinnedOrder else { return }
        var orderedGroupIds = pinnedRows.map(\.id)
        let previousOrder = orderedGroupIds
        orderedGroupIds.move(fromOffsets: source, toOffset: destination)
        guard orderedGroupIds != previousOrder else { return }

        isUpdatingPinnedOrder = true
        viewModel?.applyPinnedOrder(orderedGroupIds)
        Task { await persistPinnedOrder(orderedGroupIds) }
    }

    @MainActor
    private func persistPinnedOrder(_ orderedGroupIds: [String]) async {
        defer { isUpdatingPinnedOrder = false }
        guard let ref = appState.activeAccountRef, let viewModel else {
            presentChatMutationFailure(title: L10n.string("Couldn't update pin"))
            return
        }

        do {
            let client = try appState.currentMarmotClient()
            let state = try await client.setPinnedChatOrder(
                accountRef: ref,
                orderedGroupIds: orderedGroupIds
            )
            viewModel.applyPinnedOrder(state.orderedGroupIds)
        } catch {
            await viewModel.refreshRows()
            presentChatMutationFailure(title: L10n.string("Couldn't update pin"))
        }
    }

    private func navigate(
        to item: ChatsListViewModel.Item,
        bodyMatch: ChatListMessageMatch? = nil,
        isMessageSearchResult: Bool = false
    ) {
        let performance = appState.beginConversationOpenPerformance()
        let fallbackMessageId: String?
        let fallbackQuery: String?
        if isMessageSearchResult,
           bodyMatch == nil,
           !item.isBlockedDirectPeer,
           let previewText = item.searchablePreviewText,
           let latestMessageId = item.lastMessage?.messageIdHex,
           ChatListSearch.matches(query: search.trimmedQuery, in: previewText) {
            fallbackMessageId = latestMessageId
            fallbackQuery = search.trimmedQuery
        } else {
            fallbackMessageId = nil
            fallbackQuery = nil
        }
        let messageTarget = ChatListSearchResultMerger.navigationMessageTarget(
            firstUnreadMessageIdHex: item.firstUnreadMessageIdHex,
            bodyMatch: bodyMatch,
            fallbackMatchedMessageIdHex: fallbackMessageId,
            fallbackSearchQuery: fallbackQuery
        )
        viewModel?.retainDestination(groupIdHex: item.id)
        exitSearch()
        // Replace rather than append: one selected chat, and the split detail shows it.
        showDevices = false
        showShareInDetail = false
        path = [
            ChatNavigationTarget(
                groupIdHex: item.id,
                messageIdHex: messageTarget.messageIdHex,
                unreadMessageIdHex: messageTarget.unreadMessageIdHex,
                searchHighlightQuery: messageTarget.searchHighlightQuery,
                performance: performance
            )
        ]
    }

    @ViewBuilder
    private func chatDestination(for target: ChatNavigationTarget) -> some View {
        if let viewModel {
            let layout = ChatSplitSelection.layout(for: sizeClass)
            ChatDestination(
                target: readerRestoredTarget(for: target, layout: layout),
                destinationViewId: ChatDestinationIdentity.viewId(for: target),
                viewModel: viewModel,
                appState: appState,
                onGroupLeft: { groupIdHex in
                    bodySearch.removeGroup(groupIdHex)
                    viewModel.markGroupLeft(groupIdHex: groupIdHex)
                    path = ChatSplitSelection.pathRemoving(path, groupIdHex: groupIdHex, groupId: \.groupIdHex)
                },
                onGroupDeleted: { groupIdHex in
                    bodySearch.removeGroup(groupIdHex)
                    viewModel.removeChatListRow(groupIdHex: groupIdHex)
                    path = ChatSplitSelection.pathRemoving(path, groupIdHex: groupIdHex, groupId: \.groupIdHex)
                },
                onReaderPlaceChanged: { messageIdHex in
                    readerPlace = ReaderPlace(
                        navigationId: target.navigationId,
                        groupIdHex: target.groupIdHex,
                        messageIdHex: messageIdHex,
                        layout: layout
                    )
                }
            )
        }
    }

    /// The open chat is rebuilt when the width crosses the breakpoint. Reopen it at the
    /// reader's place recorded in the other layout, so the switch keeps their position.
    /// Only the same selected navigation qualifies; a fresh open keeps its explicit target.
    private func readerRestoredTarget(for target: ChatNavigationTarget, layout: ChatSplitLayout) -> ChatNavigationTarget {
        guard let readerPlace, readerPlace.navigationId == target.navigationId,
              readerPlace.groupIdHex == target.groupIdHex, readerPlace.layout != layout,
              readerPlace.messageIdHex != target.messageIdHex else { return target }
        return ChatNavigationTarget(
            groupIdHex: target.groupIdHex,
            messageIdHex: readerPlace.messageIdHex,
            unreadMessageIdHex: target.unreadMessageIdHex,
            performance: target.performance,
            navigationId: target.navigationId
        )
    }

    @ViewBuilder private var settingsScreen: some View {
        if let viewModel {
            SettingsView(
                chatsViewModel: viewModel,
                onAddProfile: {
                    secondarySheetVisible = true
                    showAddProfile = true
                },
                onShowInDetail: ChatSplitSelection.layout(for: sizeClass) == .split
                    ? { showSettingsInDetail($0) }
                    : nil
            )
        }
    }

    /// Regular width: Settings' Devices and Share and Connect open in the detail column.
    private func showSettingsInDetail(_ destination: SettingsDetailDestination) {
        switch destination {
        case .shareAndConnect:
            showDevices = false
            showShareInDetail = true
        case .devices:
            showShareInDetail = false
            showDevices = true
        }
    }

    /// Only Settings and the chat list swap the split sidebar. Opening Devices or
    /// Share and Connect must not rebuild it, which would reset the sidebar's state.
    private var splitMode: String {
        showSettings ? "settings" : "chats"
    }

    /// Regular width: the detail shows Devices, Share and Connect from Settings,
    /// or the selected chat. Other Settings pages push within the sidebar. Back
    /// clears the chat and reveals the sidebar, so a hidden sidebar is never left without a way back.
    @ViewBuilder private var splitDetail: some View {
        if showDevices {
            LinkedDevicesView()
        } else if showSettings, showShareInDetail, let active = appState.activeAccount {
            ShareAndConnectView(accountIdHex: active.accountIdHex)
        } else if !showSettings, let target = path.last {
            chatDestination(for: target)
                .id(target)
                .environment(\.chatDetailClose, closeSelectedChat)
        } else if showSettings {
            ContentUnavailableView(
                "Choose a Setting",
                systemImage: "gearshape",
                description: Text("Pick an option from the sidebar.")
            )
        } else {
            ContentUnavailableView(
                "Select a Chat",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Choose a conversation from the list.")
            )
        }
    }

    /// Hidden buttons carry the hardware-keyboard shortcuts, so they show in
    /// the Command-key overlay on iPad.
    private func keyboardShortcutButtons(rows: [ChatsListViewModel.Item]) -> some View {
        Group {
            Button("New Message") { showNewChat = true }
                .keyboardShortcut("n", modifiers: .command)
            Button("Search Chats") { search.activate() }
                .keyboardShortcut("f", modifiers: .command)
            Button("Previous Chat") { selectAdjacent(in: rows, offset: -1) }
                .keyboardShortcut(.upArrow, modifiers: .option)
            Button("Next Chat") { selectAdjacent(in: rows, offset: 1) }
                .keyboardShortcut(.downArrow, modifiers: .option)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func selectAdjacent(in rows: [ChatsListViewModel.Item], offset: Int) {
        guard let id = ChatSplitSelection.adjacentGroupId(
            to: path.last?.groupIdHex, in: rows.map(\.id), offset: offset
        ) else { return }
        if search.isFiltering, let viewModel,
           let matchedRow = currentSearchSections(viewModel)
            .uniqueRows(id: \.id)
            .first(where: { $0.item.id == id }) {
            let isMessageRow = matchedRow.id == ChatListSearchResultMerger.messageRowId(for: matchedRow.item.id)
            navigate(
                to: matchedRow.item,
                bodyMatch: matchedRow.bodyMatch,
                isMessageSearchResult: isMessageRow
            )
            return
        }
        guard let item = rows.first(where: { $0.id == id }) else { return }
        navigate(to: item)
    }

    /// Restores the stored chat once per view, only in the split layout and only
    /// for the account it was stored under, and only when its row still exists.
    /// The one-shot flag is set only after a restore happens, so a later attempt
    /// (row arrives, or the width becomes regular) can still succeed.
    /// A stored chat outside the loaded window is read on its own first, so the
    /// restore doesn't wait for a window change that may never come.
    private func restoreSelectionIfNeeded(allowLoad: Bool = true) {
        guard !selectionRestored, ChatSplitSelection.layout(for: sizeClass) == .split, path.isEmpty,
              let groupIdHex = ChatSplitSelection.restoredGroupId(
                  stored: storedSelectedGroupIdHex,
                  storedAccount: storedSelectedAccountRef,
                  activeAccount: appState.activeAccountRef
              ),
              let viewModel else { return }
        guard viewModel.item(groupIdHex: groupIdHex) != nil else {
            if allowLoad, !viewModel.isLoading, storedSelectionLoadingGroupIdHex != groupIdHex {
                storedSelectionLoadingGroupIdHex = groupIdHex
                Task {
                    await viewModel.refreshRow(groupIdHex: groupIdHex)
                    storedSelectionLoadingGroupIdHex = nil
                    restoreSelectionIfNeeded(allowLoad: false)
                }
            }
            return
        }
        selectionRestored = true
        path = [ChatNavigationTarget(groupIdHex: groupIdHex)]
    }

    /// Clears the selected chat and reveals the sidebar; used by the detail column's back control.
    private func closeSelectedChat() {
        path = []
        showShareInDetail = false
        splitVisibility = .all
    }

    @ViewBuilder
    private func leadingSwipeActions(for item: ChatsListViewModel.Item) -> some View {
        let actions = item.actions.map { ChatListSwipeActionsPresentation.leadingActions($0) }
            ?? ChatListSwipeActionsPresentation.leadingActions(
            hasUnread: item.hasUnread,
            isPinned: item.isPinned,
            isArchived: item.isArchived
        )

        ForEach(actions) { action in
            WNSwipeActionButton(
                title: action.title,
                systemImage: action.systemImage,
                tint: action.tint
            ) {
                perform(action, on: item)
            }
        }
    }

    @ViewBuilder
    private func swipeActions(for item: ChatsListViewModel.Item) -> some View {
        let actions = item.actions.map { ChatListSwipeActionsPresentation.trailingActions($0, isMuted: item.isMuted) }
            ?? ChatListSwipeActionsPresentation.trailingActions(
            isArchived: item.isArchived,
            selfMembership: item.selfMembership,
            leaveRequestPending: item.leaveRequestPending,
            isMuted: item.isMuted
        )

        ForEach(actions) { action in
            WNSwipeActionButton(
                title: action.title,
                systemImage: action.systemImage,
                tint: action.tint
            ) {
                perform(action, on: item)
            }
        }
    }

    @MainActor
    private func perform(
        _ action: ChatListSwipeAction,
        on item: ChatsListViewModel.Item
    ) {
        switch action {
        case .read:
            Task { await markRead(item) }
        case .unread:
            Task { await markUnread(item) }
        case .pin:
            Task { await setPinned(item, pinned: true) }
        case .unpin:
            Task { await setPinned(item, pinned: false) }
        case .mute:
            pendingMute = muteTarget(groupIds: [item.id], fromSelection: false)
        case .unmute:
            if let target = muteTarget(groupIds: [item.id], fromSelection: false) {
                updateMute(.unmute, target: target)
            }
        case .archive:
            Task { await setArchived(groupIdHex: item.id, archived: true) }
        case .unarchive:
            Task { await setArchived(groupIdHex: item.id, archived: false) }
        case .leave:
            let target = ChatListLeavePresentation.Target(
                groupIdHex: item.id,
                title: item.title
            )
            Task { await prepareLeave(target) }
        case .delete:
            // Never give this a destructive role: SwiftUI would optimistically
            // remove the row before the confirmation dialog has resolved.
            pendingSingleDelete = LocalDeleteTarget(id: item.id, title: item.title)
        }
    }

    private func openSettings() {
        // Profile selection can request Settings before the list's task starts.
        if viewModel == nil {
            viewModel = ChatsListViewModel(appState: appState)
        }
        showSettings = true
    }

    private var avatarSize: CGFloat {
        sizeClass == .regular ? 34 : 44
    }

    private var settingsButton: some View {
        Button {
            openSettings()
        } label: {
            if let active = appState.activeAccount {
                AvatarBubble(
                    seed: active.accountIdHex,
                    title: appState.displayName(forAccountIdHex: active.accountIdHex),
                    pictureURL: appState.avatarURL(forAccountIdHex: active.accountIdHex)
                )
                // Same 34 pt box as the filter and search icons at regular width.
                .frame(width: avatarSize, height: avatarSize)
            } else {
                Image(systemName: "person.crop.circle")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
    }

    @MainActor
    private func markRead(_ item: ChatsListViewModel.Item) async {
        guard updatingChatIds.insert(item.id).inserted else { return }
        defer { updatingChatIds.remove(item.id) }
        let succeeded: Bool
        if let messageIdHex = item.lastMessage?.messageIdHex {
            succeeded = await markRead(
                groupIdHex: item.id,
                messageIdHex: messageIdHex
            )
        } else if item.row.manuallyMarkedUnread {
            succeeded = await setManuallyUnread(item, manuallyUnread: false)
        } else {
            succeeded = false
        }
        if !succeeded {
            presentMarkReadFailure()
        }
    }

    @MainActor
    private func markUnread(_ item: ChatsListViewModel.Item) async {
        guard updatingChatIds.insert(item.id).inserted else { return }
        defer { updatingChatIds.remove(item.id) }
        guard await setManuallyUnread(item, manuallyUnread: true) else {
            presentChatMutationFailure(title: L10n.string("Couldn't mark as unread"))
            return
        }
    }

    @MainActor
    private func setManuallyUnread(
        _ item: ChatsListViewModel.Item,
        manuallyUnread: Bool
    ) async -> Bool {
        guard let viewModel else { return false }
        switch await viewModel.setManuallyUnread(groupIdHex: item.id, manuallyUnread: manuallyUnread) {
        case .failed:
            return false
        case .applied, .superseded:
            await viewModel.refreshRow(groupIdHex: item.id, retainAsDestination: false)
            return true
        }
    }

    @MainActor
    private func setPinned(_ item: ChatsListViewModel.Item, pinned: Bool) async {
        guard !isPinMutationInProgress, updatingChatIds.insert(item.id).inserted else { return }
        isPinMutationInProgress = true
        defer {
            isPinMutationInProgress = false
            updatingChatIds.remove(item.id)
        }
        guard let ref = appState.activeAccountRef, let viewModel else {
            presentChatMutationFailure(title: L10n.string("Couldn't update pin"))
            return
        }
        let transitionID = viewModel.beginPinOrderUITransition()
        // SwiftUI exposes no completion callback for the system swipe drawer.
        let swipeDrawerCloseTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
        }
        do {
            let client = try appState.currentMarmotClient()
            let state = try await client.setChatPinned(
                accountRef: ref,
                groupIdHex: item.id,
                pinned: pinned
            )
            await swipeDrawerCloseTask.value
            await Task.yield()
            withAnimation(.smooth(duration: 0.25)) {
                _ = viewModel.finishPinOrderUITransition(
                    transitionID: transitionID,
                    orderedGroupIds: state.orderedGroupIds
                )
            }
            await viewModel.refreshRow(groupIdHex: item.id, retainAsDestination: false)
        } catch {
            await swipeDrawerCloseTask.value
            var appliedDeferredSnapshot = false
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                appliedDeferredSnapshot = viewModel.finishPinOrderUITransition(
                    transitionID: transitionID,
                    orderedGroupIds: nil
                )
            }
            if !appliedDeferredSnapshot {
                await viewModel.refreshRows()
            }
            presentChatMutationFailure(title: L10n.string("Couldn't update pin"))
        }
    }

    @MainActor
    private func markAllChatsRead() async {
        guard !isMarkingAllRead, let viewModel else { return }
        isMarkingAllRead = true
        defer { isMarkingAllRead = false }

        let unreadItems: [ChatsListViewModel.Item]
        do { unreadItems = try await viewModel.allUnreadItems() }
        catch { presentMarkReadFailure(); return }
        var hadFailure = false
        for item in unreadItems {
            if let messageIdHex = item.lastMessage?.messageIdHex {
                if !(await markRead(groupIdHex: item.id, messageIdHex: messageIdHex)) {
                    hadFailure = true
                }
            } else if item.row.manuallyMarkedUnread {
                if !(await setManuallyUnread(item, manuallyUnread: false)) {
                    hadFailure = true
                }
            } else {
                hadFailure = true
            }
        }
        if hadFailure {
            presentMarkReadFailure()
        }
    }

    @MainActor
    private func markRead(groupIdHex: String, messageIdHex: String) async -> Bool {
        guard let ref = appState.activeAccountRef else { return false }
        do {
            let client = try appState.currentMarmotClient()
            guard let result = await client.markTimelineMessagesRead(
                accountRef: ref,
                groupIdHex: groupIdHex,
                messageIdHexes: [messageIdHex]
            ).first, result.succeeded else {
                return false
            }
            if let row = result.row {
                viewModel?.applyChatListRow(row)
            }
            await viewModel?.refreshRow(groupIdHex: groupIdHex, retainAsDestination: false)
            await appState.notifications.reconcileDeliveredNotificationsAfterRead(
                accountRef: ref,
                groupIdHex: groupIdHex,
                readMessageIdHexes: [messageIdHex],
                conversationStillHasUnread: result.row?.hasUnread
            )
            return true
        } catch {
            return false
        }
    }

    private func presentMarkReadFailure() {
        presentChatMutationFailure(title: L10n.string("Couldn't mark as read"))
    }

    private func presentChatMutationFailure(title: String) {
        Haptics.error()
        appState.present(.error(
            title,
            message: L10n.string("Try again.")
        ))
    }

    @MainActor
    private func startBulkDelete(_ items: [ChatsListViewModel.Item]) {
        guard !bulkDeleteInProgress else { return }
        let targets = items.map { LocalDeleteTarget(id: $0.id, title: $0.title) }
        bulkDeleteInProgress = true
        Task { @MainActor in
            defer { bulkDeleteInProgress = false }
            var failedIds = Set<String>()
            for target in targets {
                let deleted = await deleteLocal(groupIdHex: target.id, presentsFailure: false)
                if !deleted { failedIds.insert(target.id) }
            }
            guard !failedIds.isEmpty else {
                endSelectionMode()
                return
            }
            selectedChatIds = failedIds
            Haptics.error()
            appState.present(.error(
                L10n.string("Some chats couldn’t be deleted"),
                message: L10n.plural("%lld chats remain. Try again.", Int64(failedIds.count))
            ))
        }
    }

    @MainActor
    @discardableResult
    private func deleteLocal(groupIdHex: String, presentsFailure: Bool = true) async -> Bool {
        guard !deletingChatIds.contains(groupIdHex) else { return false }
        guard let ref = appState.activeAccountRef else { return false }
        deletingChatIds.insert(groupIdHex)
        defer { deletingChatIds.remove(groupIdHex) }
        do {
            let client = try appState.currentMarmotClient()
            _ = try await client.deleteGroupLocal(
                accountRef: ref,
                groupIdHex: groupIdHex
            )
            bodySearch.removeGroup(groupIdHex)
            viewModel?.removeChatListRow(groupIdHex: groupIdHex)
            path = ChatSplitSelection.pathRemoving(path, groupIdHex: groupIdHex, groupId: \.groupIdHex)
            Haptics.warning()
            return true
        } catch {
            if presentsFailure {
                Haptics.error()
                appState.present(.error(
                    L10n.string("Couldn't delete chat"),
                    message: L10n.string("Try again.")
                ))
            }
            return false
        }
    }

    private struct BulkLeaveBlocked: Error {
        let title: String
        let message: String
    }

    private func leaveContextIsCurrent(_ context: ChatLeaveOperation.Context) -> Bool {
        appState.activeAccountRef == context.accountRef
            && appState.runtimeGeneration == context.runtimeGeneration
            && appState.canUseRuntimeForLocalForegroundWork
    }

    private func confirmBulkLeave(_ request: BulkLeaveRequest) async -> String? {
        let context = request.context
        guard !selectionMutationInProgress, leaveContextIsCurrent(context) else { return nil }
        do {
            try await bulkLeave.prepare(context: context, targets: request.targets, isCurrent: {
                leaveContextIsCurrent(context)
            }) { target in
                let state = try await readLeaveState(groupIdHex: target.groupIdHex, context: context)
                if state.settledResult != nil { return false }
                guard state.canLeave else {
                    throw BulkLeaveBlocked(
                        title: L10n.formatted("Couldn't leave “%@”", target.title),
                        message: state.blockedMessage
                    )
                }
                return state.requiresSelfDemotion
            }
        } catch {
            guard !Task.isCancelled, leaveContextIsCurrent(context) else { return nil }
            Haptics.error()
            if let blocked = error as? BulkLeaveBlocked {
                return blocked.title + "\n" + blocked.message
            }
            return ChatListLeavePresentation.failureMessage
        }
        guard !Task.isCancelled,
              let confirmation = bulkLeave.confirmation,
              confirmation.context == context,
              confirmation.targets == request.targets,
              bulkLeave.approve(confirmation, isCurrent: leaveContextIsCurrent(context))
        else { return nil }
        // Follows a consented retry onto a replacement runtime; account changes still stop the batch.
        var batchContext = context
        guard let result = await bulkLeave.runApproved(isCurrent: {
            leaveContextIsCurrent(batchContext)
        }, leave: { target in
            await performChatLeave(groupIdHex: target.groupIdHex, context: &batchContext)
        }) else { return nil }
        guard result.failedIDs.isEmpty else {
            Haptics.error()
            return L10n.plural("Couldn't leave %lld chats. Try again.", Int64(result.failedIDs.count))
        }
        Haptics.warning()
        // Choosing Wait is not a failure: close the sheet and say what didn't change.
        if let notice = ChatListLeavePresentation.bulkWaitNotice(waitMessage: result.waitMessage,
            waitedCount: result.waitedIDs.count, targetCount: request.targets.count) {
            appState.present(.warning(notice))
        }
        return nil
    }

    private func readLeaveState(
        groupIdHex: String,
        context: ChatLeaveOperation.Context
    ) async throws -> ChatLeaveOperation.State {
        guard leaveContextIsCurrent(context), !Task.isCancelled else { throw CancellationError() }
        let client = try appState.currentMarmotClient()
        guard let row = try await client.chatListRow(accountRef: context.accountRef, groupIdHex: groupIdHex) else {
            throw CancellationError()
        }
        guard leaveContextIsCurrent(context), !Task.isCancelled else { throw CancellationError() }
        if !GroupManagementPresentation.isActiveChatListMember(row.selfMembership) {
            return .init(membershipEnded: true)
        }
        if row.leaveRequestPending { return .init(leaveRequestPending: true) }
        let state = try await client.groupManagementState(accountRef: context.accountRef, groupIdHex: groupIdHex)
        guard leaveContextIsCurrent(context), !Task.isCancelled else { throw CancellationError() }
        return .init(
            leaveRequestPending: state.leaveRequestPending,
            canLeave: GroupManagementPresentation.canLeave(state: state, fallbackIsLastAdmin: false),
            requiresSelfDemotion: GroupManagementPresentation.shouldSelfDemoteBeforeLeave(state: state),
            blockedMessage: GroupManagementPresentation.leaveHelpMessage(
                state: state,
                fallbackIsLastAdmin: false,
                isArchived: row.archived
            )
        )
    }

    /// `context` advances when a consented step-down runs on a runtime that
    /// replaced the one that refused it, so callers keep following it.
    private func performChatLeave(
        groupIdHex: String,
        context: inout ChatLeaveOperation.Context
    ) async -> ChatLeaveOperation.Result {
        var didLeave = false
        let accountRef = context.accountRef
        var liveContext = context
        defer { context = liveContext }
        let result = await ChatLeaveOperation.perform(isCurrent: {
            leaveContextIsCurrent(liveContext)
        }, readState: {
            try await readLeaveState(groupIdHex: groupIdHex, context: liveContext)
        }, selfDemote: {
            _ = try await GroupChangeAdvisoryRetry.perform(prompter: leaveAdvisoryPrompter, client: {
                liveContext = .init(accountRef: accountRef, runtimeGeneration: appState.runtimeGeneration)
                return try appState.currentMarmotClient()
            }, accountRef: accountRef, groupIdHex: groupIdHex) { client in
                try await client.selfDemoteAdminDetailed(accountRef: accountRef, groupIdHex: groupIdHex)
            }
        }, leave: {
            _ = try await appState.currentMarmotClient().leaveGroup(
                accountRef: accountRef, groupIdHex: groupIdHex
            )
            didLeave = true
        })
        guard leaveContextIsCurrent(liveContext), !Task.isCancelled else { return .cancelled }
        switch result {
        case .left:
            if didLeave {
                bodySearch.removeGroup(groupIdHex)
                viewModel?.markGroupLeft(groupIdHex: groupIdHex)
            }
            await viewModel?.refreshRow(groupIdHex: groupIdHex)
        case .pending:
            viewModel?.markGroupLeavePending(groupIdHex: groupIdHex)
            await viewModel?.refreshRow(groupIdHex: groupIdHex)
        case .failed, .blocked, .waited, .cancelled: break
        }
        guard leaveContextIsCurrent(liveContext), !Task.isCancelled else { return .cancelled }
        return result
    }

    @MainActor
    private func prepareLeave(_ target: ChatListLeavePresentation.Target) async {
        guard let accountRef = appState.activeAccountRef,
              leaveActionState.beginPreparation(for: target)
        else { return }
        let context = ChatLeaveOperation.Context(accountRef: accountRef, runtimeGeneration: appState.runtimeGeneration)
        leaveConfirmationContext = nil
        var canConfirm = false
        defer { leaveActionState.finishPreparation(for: target, canPresentConfirmation: canConfirm) }
        do {
            let state = try await readLeaveState(groupIdHex: target.groupIdHex, context: context)
            guard leaveContextIsCurrent(context), !Task.isCancelled else { return }
            if let result = state.settledResult {
                if result == .pending { viewModel?.markGroupLeavePending(groupIdHex: target.groupIdHex) }
                await viewModel?.refreshRow(groupIdHex: target.groupIdHex)
                return
            }
            guard state.canLeave else {
                Haptics.error()
                appState.present(.error(ChatListLeavePresentation.failureTitle, message: state.blockedMessage))
                return
            }
            leaveConfirmationContext = context
            canConfirm = true
        } catch {
            guard leaveContextIsCurrent(context), !Task.isCancelled else { return }
            presentLeaveFailure()
        }
    }

    @MainActor
    private func startConfirmedLeave(_ target: ChatListLeavePresentation.Target) {
        guard let context = leaveConfirmationContext, leaveContextIsCurrent(context) else {
            leaveActionState.cancelConfirmation()
            leaveConfirmationContext = nil
            return
        }
        guard leaveActionState.beginConfirmedLeave(for: target) else { return }
        leaveConfirmationContext = nil
        Task { @MainActor in
            defer { leaveActionState.finishLeave(groupIdHex: target.groupIdHex) }
            var liveContext = context
            switch await performChatLeave(groupIdHex: target.groupIdHex, context: &liveContext) {
            case .left, .pending:
                Haptics.warning()
            case .blocked(let message):
                Haptics.error()
                appState.present(.error(ChatListLeavePresentation.failureTitle, message: message))
            case .waited(let message):
                appState.present(.warning(message))
            case .failed:
                presentLeaveFailure()
            case .cancelled:
                break
            }
        }
    }

    private func presentLeaveFailure() {
        Haptics.error()
        appState.present(.error(
            ChatListLeavePresentation.failureTitle,
            message: ChatListLeavePresentation.failureMessage
        ))
    }

    private func mutePicker(target: MuteTarget, item: ChatsListViewModel.Item) -> some View {
        ChatMutePicker(
            isPresented: Binding(
                get: { pendingMute?.id == target.id },
                set: { presented in
                    guard !presented, pendingMute?.id == target.id else { return }
                    pendingMute = nil
                }
            ),
            message: MutedChatMentionsCopy.mutePickerMessage(
                chatTitle: item.title,
                mentionsBreakThroughMute: MutedChatMentionsStore.mentionsBreakThroughMute()
            )
        ) { duration in
            guard pendingMute?.id == target.id else { return }
            pendingMute = nil
            updateMute(.mute(duration), target: target)
        }
    }

    private func muteTarget(groupIds: [String], fromSelection: Bool) -> MuteTarget? {
        guard !groupIds.isEmpty,
              let accountIdHex = appState.activeAccount?.accountIdHex,
              let accountRef = appState.activeAccountRef else { return nil }
        return MuteTarget(
            accountIdHex: accountIdHex, accountRef: accountRef,
            groupIds: groupIds, fromSelection: fromSelection
        )
    }

    private func muteTargetIsCurrent(_ target: MuteTarget) -> Bool {
        appState.activeAccountRef == target.accountRef
            && appState.activeAccount?.accountIdHex == target.accountIdHex
    }

    @MainActor
    private func updateMute(_ action: ChatMuteAction, target: MuteTarget) {
        guard muteTargetIsCurrent(target) else { return }
        guard let defaults = ChatMuteStore.defaults else {
            presentChatMutationFailure(title: L10n.string("Couldn't update notifications"))
            return
        }
        let now = Date.now
        for id in target.groupIds {
            action.perform(accountIdHex: target.accountIdHex, groupIdHex: id, defaults: defaults, now: now)
        }
        viewModel?.refreshDisplayProjections()
        if target.fromSelection { endSelectionMode() }
        Haptics.success()
    }

    @MainActor
    private func setArchived(groupIdHex: String, archived: Bool) async {
        guard let ref = appState.activeAccountRef else { return }
        do {
            let client = try appState.currentMarmotClient()
            let updated = try await client.setGroupArchived(
                accountRef: ref,
                groupIdHex: groupIdHex,
                archived: archived
            )
            // The chats subscription only fires on transport events, not local
            // projection writes, so reflect the archive change immediately.
            viewModel?.applyLocalGroupChange(updated)
            Haptics.success()
        } catch {
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't archive chat"), error: error))
        }
    }
}

/// Resolves a group id to its conversation. A just-created or deep-linked
/// chat may not be in the list yet, so show a spinner until the chats
/// subscription delivers it. Once the row exists, open from the projected row
/// immediately; `ConversationViewModel` refreshes authoritative group details
/// after the local timeline snapshot can render.
struct ChatDestination: View {
    let target: ChatsListView.ChatNavigationTarget
    var destinationViewId: String? = nil
    let viewModel: ChatsListViewModel
    let appState: AppState
    let onGroupLeft: (String) -> Void
    let onGroupDeleted: (String) -> Void
    var onReaderPlaceChanged: ((String?) -> Void)? = nil
    @State private var timedOut = false
    @State private var retryPerformance: ConversationOpenPerformance?

    private var performance: ConversationOpenPerformance? { retryPerformance ?? target.performance }
    private var resolvedViewId: String { destinationViewId ?? ChatDestinationIdentity.viewId(for: target) }

    private var item: ChatsListViewModel.Item? {
        viewModel.item(groupIdHex: target.groupIdHex)
    }

    var body: some View {
        destination
            .onDisappear {
                if appState.navigation.pendingChatPerformance !== performance {
                    performance?.finish(.cancelled, recorder: appState.productAnalytics)
                }
            }
    }

    @ViewBuilder private var destination: some View {
        if let item {
            ChatDestinationConversation(
                chat: item.projectedGroup,
                title: item.title,
                avatarAsset: appState.pendingInviteAvatarReveals.showsAvatars(
                    pendingInvite: item.row.pendingConfirmation, account: appState.activeAccountRef, groupIdHex: item.id
                ) ? item.avatarAsset : nil,
                avatarSeed: item.selectedAvatar != nil ? item.avatarSeed : nil,
                otherMember: item.directPeerAccountIdHex,
                memberCount: item.isDirectMessage == true ? 2 : nil,
                leaveRequestPending: item.leaveRequestPending,
                target: target,
                viewId: resolvedViewId,
                performance: performance,
                viewModel: viewModel,
                appState: appState,
                onGroupLeft: onGroupLeft,
                onGroupDeleted: onGroupDeleted,
                onReaderPlaceChanged: onReaderPlaceChanged
            )
            .equatable()
        } else if timedOut {
            // A slow network can take longer than the spin-wait to deliver the
            // chat-list row. Offer Retry instead of a dead end so the user can
            // wait out another window rather than being told the chat is gone (#71).
            ContentUnavailableView {
                Label("Chat unavailable", systemImage: "questionmark.circle")
            } description: {
                Text("It may still be syncing. Try again in a moment.")
            } actions: {
                Button("Retry") {
                    retryPerformance = appState.beginConversationOpenPerformance()
                    timedOut = false
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task {
                    await viewModel.refreshRow(groupIdHex: target.groupIdHex)
                    guard viewModel.item(groupIdHex: target.groupIdHex) == nil else { return }
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                    guard viewModel.item(groupIdHex: target.groupIdHex) == nil else { return }
                    performance?.finish(.timeout, recorder: appState.productAnalytics)
                    timedOut = true
                }
        }
    }
}

/// The chat list model republishes its rows whenever any chat changes, which
/// re-evaluates `ChatDestination`. The callbacks handed to `ConversationView`
/// are fresh closures SwiftUI cannot compare, so each of those passes used to
/// rebuild the whole open timeline. This view holds no state of its own and is
/// compared by the values the conversation actually consumes.
private struct ChatDestinationConversation: View, Equatable {
    let chat: AppGroupRecordFfi
    let title: String
    let avatarAsset: AvatarAssetFfi?
    let avatarSeed: String?
    let otherMember: String?
    let memberCount: Int?
    let leaveRequestPending: Bool
    let target: ChatsListView.ChatNavigationTarget
    let viewId: String
    let performance: ConversationOpenPerformance?
    let viewModel: ChatsListViewModel
    let appState: AppState
    let onGroupLeft: (String) -> Void
    let onGroupDeleted: (String) -> Void
    let onReaderPlaceChanged: ((String?) -> Void)?

    static func == (lhs: ChatDestinationConversation, rhs: ChatDestinationConversation) -> Bool {
        ChatDestinationConversationInputs(lhs) == ChatDestinationConversationInputs(rhs)
            && lhs.performance === rhs.performance
            && lhs.viewModel === rhs.viewModel
            && lhs.appState === rhs.appState
    }

    var body: some View {
        ConversationView(
            chat: chat,
            accountRef: appState.activeAccountRef,
            initialTitle: title,
            initialAvatarAsset: avatarAsset,
            initialAvatarSeed: avatarSeed,
            initialOtherMember: otherMember,
            initialMemberCount: memberCount,
            initialLeaveRequestPending: leaveRequestPending,
            initialTargetMessageIdHex: target.messageIdHex,
            initialUnreadMessageIdHex: target.unreadMessageIdHex,
            initialSearchHighlightQuery: target.searchHighlightQuery,
            initialAppState: appState,
            openPerformance: performance,
            forwardDestinationProvider: {
                try await viewModel.forwardDestinations(excludingGroupIdHex: target.groupIdHex)
            },
            onChatListRowUpdated: { viewModel.enqueueChatListRowUpdate($0) },
            onGroupChanged: { viewModel.applyLocalGroupChange($0) },
            onGroupLeft: onGroupLeft,
            onGroupDeleted: onGroupDeleted,
            onDraftChanged: { viewModel.refreshDisplayProjections() },
            onReaderPlaceChanged: onReaderPlaceChanged
        )
        .id(viewId)
        .onAppear {
            HostActionPerformance.conversationBecameVisible(groupIdHex: target.groupIdHex)
        }
        .background {
            ManualUnreadClearOnOpen(groupIdHex: target.groupIdHex, viewModel: viewModel, appState: appState)
        }
    }
}

/// Reads runtime lifecycle state in its own body so a suspend/resume does not
/// invalidate `ChatDestinationConversation` and rebuild the conversation.
private struct ManualUnreadClearOnOpen: View {
    let groupIdHex: String
    let viewModel: ChatsListViewModel
    let appState: AppState

    var body: some View {
        // Keyed on runtime readiness so a chat opened during foreground resume
        // still clears its reminder once the runtime is back.
        Color.clear
            .task(id: "\(groupIdHex)/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntimeWork)") {
                await viewModel.clearManualUnreadReminderOnOpen(groupIdHex: groupIdHex)
            }
    }
}

/// Derives the SwiftUI identity of an open conversation. Ordinary opens share
/// the chat's `groupIdHex`; an explicit message-target jump carries its
/// `navigationId` so jumping to a matched message in an already-open split-view
/// chat still re-centers the conversation on that message.
nonisolated enum ChatDestinationIdentity {
    static func viewId(for target: ChatsListView.ChatNavigationTarget) -> String {
        if let messageId = target.messageIdHex, messageId != target.unreadMessageIdHex {
            return "\(target.groupIdHex)#\(target.navigationId.uuidString)"
        }
        return target.groupIdHex
    }
}

/// The values of a chat-list row that an open conversation consumes.
nonisolated struct ChatDestinationConversationInputs: Equatable {
    let viewId: String
    let chat: AppGroupRecordFfi
    let title: String
    let avatarAsset: AvatarAssetFfi?
    let avatarSeed: String?
    let otherMember: String?
    let memberCount: Int?
    let leaveRequestPending: Bool
    let groupIdHex: String
    let messageIdHex: String?
    let unreadMessageIdHex: String?
    let searchHighlightQuery: String?
}

private extension ChatDestinationConversationInputs {
    @MainActor init(_ view: ChatDestinationConversation) {
        self.init(viewId: view.viewId, chat: view.chat, title: view.title,
                  avatarAsset: view.avatarAsset, avatarSeed: view.avatarSeed,
                  otherMember: view.otherMember, memberCount: view.memberCount,
                  leaveRequestPending: view.leaveRequestPending, groupIdHex: view.target.groupIdHex,
                  messageIdHex: view.target.messageIdHex, unreadMessageIdHex: view.target.unreadMessageIdHex,
                  searchHighlightQuery: view.target.searchHighlightQuery)
    }
}

private struct ChatListReadAllBottomBar: ViewModifier {
    let isVisible: Bool
    let isLoading: Bool
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isVisible {
            if #available(iOS 26.0, *) {
                content
                    .toolbar {
                        ToolbarItem(placement: .bottomBar) {
                            readAllButton
                        }
                        ToolbarSpacer(.flexible, placement: .bottomBar)
                    }
            } else {
                content
                    .toolbar {
                        ToolbarItemGroup(placement: .bottomBar) {
                            readAllButton
                            Spacer()
                        }
                    }
            }
        } else {
            content
        }
    }

    private var readAllButton: some View {
        Button(action: action) {
            if isLoading {
                ProgressView()
                    .accessibilityLabel("Marking chats as read…")
            } else {
                Text("Read All")
            }
        }
        .disabled(isLoading)
    }
}

nonisolated enum ChatListSearch {
    static func matches(
        query: String,
        in haystack: String,
        locale: Locale = .current
    ) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return haystack.range(
            of: trimmed,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) != nil
    }
}
