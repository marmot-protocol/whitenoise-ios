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
            chatsVisible: chatsVisible && path.isEmpty && !showSettings && !showRelays && !showMediaLibrary,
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
    @State private var showRelays = false
    @State private var showMediaLibrary = false
    @State private var mediaLibrarySelectedTarget: ChatNavigationTarget?
    /// Regular width: Settings' Share and Connect, shown in the detail column.
    @State private var showShareInDetail = false
    /// Increments on each Settings detail selection so re-tapping Share & Connect or Devices resets its stack.
    @State private var settingsDetailResetGeneration = 0
    @State private var showChatSyncInfo = false
    @State private var showAddProfile = false
    @State private var dismissAddProfileAfterSettingsRemoval = false
    @State private var pendingChatCoordinator = PendingChatNavigationCoordinator()
    @State private var pendingChatTask: Task<Void, Never>?
    @State private var pendingChatTaskID = UUID()
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The selected chat's identifiers, restored into the split detail column. No message content.
    @SceneStorage("chats.selectedGroupIdHex") private var storedSelectedGroupIdHex: String?
    @SceneStorage("chats.selectedAccountRef") private var storedSelectedAccountRef: String?
    @State private var selectionRestored = false
    @State private var storedSelectionLoadingGroupIdHex: String?
    /// The reader's place in the open chat. Held here, outside the layout that a width change replaces.
    /// Kept in a non-observable reference box so scrolling the open conversation does not invalidate the list.
    @State private var readerPlaceBox = ReaderPlaceBox()
    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    /// The selection is the navigation path: the detail column (regular width) or the pushed chat (compact).
    @State private var path: [ChatNavigationTarget] = []
    @State private var search = ChatListSearchPresentation()
    @State private var attachmentSearchModel = AccountAttachmentLibraryModel()
    @State private var attachmentSearchActionTask: Task<Void, Never>?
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
    @State private var bulkArchiveInProgress = false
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
    }

    enum ChatScope: CaseIterable, Hashable {
        case active, unread, archived, left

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

    private final class ReaderPlaceBox {
        // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
        // https://github.com/swiftlang/swift/issues/88036
        nonisolated deinit {}

        var current: ReaderPlace?
    }

    struct ChatNavigationTarget: Hashable {
        /// Identifies one selected navigation, so a fresh open never inherits a reader place.
        let navigationId = UUID()
        let groupIdHex: String
        let messageIdHex: String?
        let unreadMessageIdHex: String?
        let performance: ConversationOpenPerformance?

        init(
            groupIdHex: String,
            messageIdHex: String? = nil,
            unreadMessageIdHex: String? = nil,
            performance: ConversationOpenPerformance? = nil
        ) {
            self.performance = performance
            self.groupIdHex = groupIdHex
            let messageId = messageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.messageIdHex = messageId?.isEmpty == false ? messageId : nil
            let unreadMessageId = unreadMessageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.unreadMessageIdHex = unreadMessageId?.isEmpty == false ? unreadMessageId : nil
        }

        // Retries of the same navigation attempt construct a new ChatNavigationTarget with
        // the same destination and performance token, so `navigationId` stays outside value equality.
        static func == (lhs: ChatNavigationTarget, rhs: ChatNavigationTarget) -> Bool {
            lhs.groupIdHex == rhs.groupIdHex
                && lhs.messageIdHex == rhs.messageIdHex
                && lhs.unreadMessageIdHex == rhs.unreadMessageIdHex
                && lhs.performance == rhs.performance
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(groupIdHex)
            hasher.combine(messageIdHex)
            hasher.combine(unreadMessageIdHex)
            hasher.combine(performance)
        }
    }


    var body: some View {
        let activeSpeechChat = showMediaLibrary ? mediaLibrarySelectedTarget : path.last
        liveList.modifier(ConversationSpeechSession(speech: conversationSpeech,
            route: SpeechRoute(chat: activeSpeechChat, settings: showSettings, account: appState.activeAccountRef,
                               generation: appState.runtimeGeneration)))
    }

    @ViewBuilder private var liveList: some View {
        let visibleRows = viewModel.map(currentRows) ?? []
        let visibleRowIds = selectionMode ? Set(visibleRows.map(\.id)) : []
        let visibleRowsKey = VisibleRowsKey(
            scope: scope,
            searchText: search.query,
            revision: viewModel?.visibleRowsRevision ?? 0
        )
        Group {
            if ChatSplitSelection.layout(for: sizeClass) == .split {
                NavigationSplitView(columnVisibility: $splitVisibility) {
                    splitSidebar(visibleRows: visibleRows, visibleRowIds: visibleRowIds, visibleRowsKey: visibleRowsKey)
                } detail: {
                    // Explicit NavigationStack so ConversationView's Chat/Group Info,
                    // sender profiles, and Share & Connect scanned profiles can push
                    // inside the detail column. Resetting the stack's navigation
                    // controller pops pushed pages when switching chats or Settings
                    // detail screens without detaching the split detail column.
                    NavigationStack {
                        splitDetail
                            .background {
                                SplitDetailNavigationStackReset(token: splitDetailIdentity)
                                    .accessibilityHidden(true)
                            }
                    }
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
                                .background {
                                    SplitDetailNavigationStackReset(token: settingsDetailResetGeneration)
                                        .accessibilityHidden(true)
                                }
                        }
                        .navigationDestination(isPresented: $showRelays) {
                            RelaysView()
                        }
                        .navigationDestination(isPresented: $showMediaLibrary) {
                            AccountMediaLibraryView(
                                chatsViewModel: viewModel,
                                selectedMessageTarget: $mediaLibrarySelectedTarget
                            )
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
            showRelays = false
            mediaLibrarySelectedTarget = nil
            readerPlaceBox.current = nil
        }
        .task(id: attachmentSearchLoadID) {
            await loadAttachmentSearchIfNeeded()
        }
        .onChange(of: attachmentSearchFilterID) { _, _ in
            applyAttachmentSearchFilter()
        }
        .onReceive(appState.attachmentProjectionUpdates) { update in
            guard search.isFiltering,
                  update.accountLabel == appState.activeAccountRef || update.accountIdHex == appState.activeAccount?.accountIdHex
            else { return }
            Task { await attachmentSearchModel.refreshVersion(using: appState) }
        }
        .onChange(of: appState.retentionSweepGeneration) { _, _ in
            guard search.isFiltering else { return }
            Task { await attachmentSearchModel.refreshVersion(using: appState) }
        }
        .onChange(of: showMediaLibrary) { _, isOpen in
            if !isOpen {
                mediaLibrarySelectedTarget = nil
                consumePendingDevicesRoute()
            }
        }
        .onChange(of: sizeClass) { _, _ in
            // Width changes can make the stored chat restorable (e.g. after a compact start).
            restoreSelectionIfNeeded()
        }
        .onChange(of: showSettings) { _, isOpen in
            // Closing Settings returns the selected chat to the detail column.
            if !isOpen {
                showDevices = false
                showRelays = false
                showShareInDetail = false
                reconcilePendingChatNavigation(unwindCommitted: true)
                consumePendingDevicesRoute()
            }
        }
        .onChange(of: showDevices) { _, isOpen in
            if !isOpen {
                reconcilePendingChatNavigation(unwindCommitted: true)
            }
        }
        .onChange(of: showRelays) { _, isOpen in
            if !isOpen {
                reconcilePendingChatNavigation(unwindCommitted: true)
                consumePendingDevicesRoute()
            }
        }
        // The stored chat's row may arrive after the first bind; retry as rows change.
        .onChange(of: viewModel?.visibleRowsRevision) { _, _ in
            restoreSelectionIfNeeded()
        }
        .sheet(isPresented: $showAddProfile, onDismiss: {
            secondarySheetVisible = false
            dismissAddProfileAfterSettingsRemoval = false
            reconcilePendingChatNavigation()
            consumePendingDevicesRoute()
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
        .task {
            consumePendingChat()
            consumePendingDevicesRoute()
        }
        .onChange(of: appState.navigation.pendingDevicesRoute?.id) { _, _ in
            if appState.navigation.pendingDevicesRoute != nil { consumePendingDevicesRoute() }
        }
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
                guard selectionMode else { return }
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
                ChatsListTopBannersView(
                    isConnectivityCatchUpInProgress: appState.isConnectivityCatchUpInProgress,
                    hasVisibleChats: !visibleRows.isEmpty,
                    onOpenDevices: {
                        showMediaLibrary = false
                        showRelays = false
                        showDevices = true
                    },
                    onOpenRelays: {
                        showMediaLibrary = false
                        showDevices = false
                        showShareInDetail = false
                        settingsDetailResetGeneration += 1
                        showRelays = true
                    },
                    onShowChatSyncInfo: { showChatSyncInfo = true }
                )
            }
            .task(id: "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntime)") {
                await appState.historyNotices.refresh(using: appState)
                await appState.peerPqKeyAlerts.refresh(using: appState)
                await appState.relayHealth.refresh(using: appState)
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
            .sheet(isPresented: $showDiagnosticsPrompt, onDismiss: {
                reconcilePendingChatNavigation()
            }) {
                DiagnosticsConsentSheet()
                    .appAppearance()
            }
            .sheet(isPresented: $showNewChat, onDismiss: {
                secondarySheetVisible = false
                reconcilePendingChatNavigation()
                consumePendingDevicesRoute()
            }) {
                NewChatFlowView()
                    .onAppear { secondarySheetVisible = true }
                    .appAppearance()
            }
            .sheet(isPresented: $showChatSyncInfo, onDismiss: {
                secondarySheetVisible = false
                reconcilePendingChatNavigation()
                consumePendingDevicesRoute()
            }) {
                let closedInfo = appState.deviceLinks.infoSheetClosedChats
                LinkedDevicesChatSyncInfoSheet(
                    closedChats: closedInfo.count,
                    isFromOtherDevice: closedInfo.isFromOtherDevice
                )
                    .onAppear { secondarySheetVisible = true }
                    .appAppearance()
            }
            .sheet(item: incomingFileShareBinding, onDismiss: {
                secondarySheetVisible = false
                reconcilePendingChatNavigation()
                consumePendingDevicesRoute()
            }) { _ in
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
                    reconcilePendingChatNavigation(unwindCommitted: true)
                    consumePendingDevicesRoute()
                }
            }
            .onChange(of: path) { _, newPath in
                storedSelectedGroupIdHex = newPath.last?.groupIdHex
                storedSelectedAccountRef = newPath.isEmpty ? nil : appState.activeAccountRef
                // A layout change keeps the same path entry, so only a closed or replaced navigation clears it.
                if newPath.last?.navigationId != readerPlaceBox.current?.navigationId {
                    readerPlaceBox.current = nil
                }
            }
            .onDisappear {
                attachmentSearchActionTask?.cancel()
                attachmentSearchActionTask = nil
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
    /// presenting navigation sheets so the pushed conversation lands cleanly.
    ///
    /// Waits on SwiftUI's sheet `onDismiss` and navigation-unwind callbacks via
    /// `PendingChatNavigationCoordinator` instead of pushing mid-dismissal
    /// (#1309). Leaves `showDiagnosticsPrompt` open for the user to finish, and
    /// bounds every wait with a terminal cancellation fallback so requests never
    /// stay stranded in `AppState.pendingChatId`.
    private func consumePendingChat() {
        guard let request = currentPendingChatRequest else { return }
        let performance = appState.navigation.pendingChatPerformance
        let hadNonEmptyStack = !path.isEmpty || showSettings || showDevices || showRelays

        pendingChatTask?.cancel()
        pendingChatTask = nil
        pendingChatTaskID = UUID()

        showNewChat = false
        showAddProfile = false
        showSettings = false
        showDevices = false
        showRelays = false
        showMediaLibrary = false
        showChatSyncInfo = false
        exitSearch()
        scope = .active
        path = []

        let action = pendingChatCoordinator.begin(
            request,
            blockers: pendingChatBlockers,
            hadNonEmptyStack: hadNonEmptyStack
        )
        handlePendingChatAction(action, performance: performance)
    }

    private var currentPendingChatRequest: PendingChatNavigationRequest? {
        guard let groupIdHex = appState.pendingChatId else { return nil }
        return PendingChatNavigationRequest(
            groupIdHex: groupIdHex,
            performanceID: appState.navigation.pendingChatPerformance?.id
        )
    }

    private var pendingChatBlockers: PendingChatNavigationBlockers {
        PendingChatNavigationBlockers(
            hasDismissingSheet: showNewChat
                || showAddProfile
                || showChatSyncInfo
                || secondarySheetVisible
                || appState.navigation.incomingFileShare != nil,
            hasDiagnosticsPrompt: showDiagnosticsPrompt,
            hasUnwindingNavigation: !path.isEmpty || showSettings || showDevices || showRelays
        )
    }

    private func reconcilePendingChatNavigation(unwindCommitted: Bool = false) {
        let performance = appState.navigation.pendingChatPerformance
        let action = pendingChatCoordinator.blockersChanged(
            pendingChatBlockers,
            currentRequest: currentPendingChatRequest,
            unwindCommitted: unwindCommitted
        )
        handlePendingChatAction(action, performance: performance)
    }

    private func handlePendingChatAction(
        _ action: PendingChatNavigationAction,
        performance: ConversationOpenPerformance?
    ) {
        switch action {
        case .idle:
            return
        case .wait:
            guard pendingChatTask == nil,
                  let activeRequest = pendingChatCoordinator.activeRequest
            else { return }
            let token = UUID()
            pendingChatTaskID = token
            pendingChatTask?.cancel()
            pendingChatTask = Task { @MainActor in
                defer {
                    if pendingChatTaskID == token {
                        pendingChatTask = nil
                    }
                }
                do {
                    try await Task.sleep(for: PendingChatNavigationCoordinator.defaultTimeout)
                } catch {
                    return
                }
                guard !Task.isCancelled, pendingChatTaskID == token else { return }
                let timeoutAction = pendingChatCoordinator.timeoutExpired(
                    for: activeRequest,
                    currentRequest: currentPendingChatRequest
                )
                handlePendingChatAction(timeoutAction, performance: performance)
            }
        case .push(let request, let confirmStickiness):
            pendingChatTask?.cancel()
            pendingChatTask = nil
            guard currentPendingChatRequest == request,
                  appState.navigation.pendingChatPerformance === performance
            else { return }
            if !confirmStickiness {
                let target = ChatNavigationTarget(
                    groupIdHex: request.groupIdHex,
                    messageIdHex: appState.pendingChatMessageIdHex,
                    performance: performance
                )
                path = [target]
                appState.clearPendingChat()
                return
            }
            let token = UUID()
            pendingChatTaskID = token
            pendingChatTask = Task { @MainActor in
                defer {
                    if pendingChatTaskID == token {
                        pendingChatTask = nil
                    }
                }
                let deadline = ContinuousClock.now.advanced(
                    by: PendingChatNavigationCoordinator.defaultTimeout
                )
                while !Task.isCancelled,
                      pendingChatTaskID == token,
                      currentPendingChatRequest == request,
                      appState.navigation.pendingChatPerformance === performance {
                    // Re-read the anchor so a newer jump for the same chat wins.
                    let target = ChatNavigationTarget(
                        groupIdHex: request.groupIdHex,
                        messageIdHex: appState.pendingChatMessageIdHex,
                        performance: performance
                    )
                    path = [target]
                    do {
                        try await Task.sleep(for: PendingChatNavigationCoordinator.postUnwindConfirmationDelay)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled,
                          pendingChatTaskID == token,
                          currentPendingChatRequest == request,
                          appState.navigation.pendingChatPerformance === performance
                    else { return }
                    if path == [target] {
                        appState.clearPendingChat()
                        return
                    }
                    path = []
                    if ContinuousClock.now >= deadline {
                        performance?.finish(.cancelled, recorder: appState.productAnalytics)
                        appState.clearPendingChat()
                        return
                    }
                    // Let the pop-to-root reset commit before attempting the next push so
                    // SwiftUI does not coalesce `path = []` and `path = [target]` in one turn.
                    do {
                        try await Task.sleep(for: PendingChatNavigationCoordinator.postUnwindConfirmationDelay)
                    } catch {
                        return
                    }
                }
            }
        case .expire(let request):
            pendingChatTask?.cancel()
            pendingChatTask = nil
            guard currentPendingChatRequest == request,
                  appState.navigation.pendingChatPerformance === performance
            else { return }
            performance?.finish(.cancelled, recorder: appState.productAnalytics)
            appState.clearPendingChat()
        }
    }

    /// Every exit funnels here; removing the bar takes the keyboard with it.
    private func exitSearch() {
        attachmentSearchActionTask?.cancel()
        attachmentSearchActionTask = nil
        search.exit()
        attachmentSearchModel.reset()
    }

    private func runAttachmentSearchAction(_ operation: @escaping @MainActor () async -> Void) {
        attachmentSearchActionTask?.cancel()
        attachmentSearchActionTask = Task {
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private struct AttachmentSearchLoadID: Equatable {
        let availability: AccountAttachmentScope.Availability
        let isFiltering: Bool
        let hasScopedChats: Bool
    }

    private struct AttachmentSearchFilterID: Equatable {
        let isFiltering: Bool
        let query: String
        let scope: ChatScope
        let scopedGroupIds: Set<String>
    }

    private var scopedSearchGroupIds: Set<String> {
        guard search.isFiltering, let viewModel else { return [] }
        return Set(scopedRows(viewModel).map(\.id))
    }

    private var attachmentSearchLoadID: AttachmentSearchLoadID {
        AttachmentSearchLoadID(
            availability: AccountAttachmentScope.Availability(appState),
            isFiltering: search.isFiltering,
            hasScopedChats: !scopedSearchGroupIds.isEmpty
        )
    }

    private var attachmentSearchFilterID: AttachmentSearchFilterID {
        AttachmentSearchFilterID(
            isFiltering: search.isFiltering,
            query: search.trimmedQuery,
            scope: scope,
            scopedGroupIds: scopedSearchGroupIds
        )
    }

    private func loadAttachmentSearchIfNeeded() async {
        let scopedIds = scopedSearchGroupIds
        guard search.isFiltering, !scopedIds.isEmpty else {
            attachmentSearchModel.reset()
            return
        }
        attachmentSearchModel.searchText = search.trimmedQuery
        attachmentSearchModel.allowedGroupIds = scopedIds
        await attachmentSearchModel.load(using: appState)
    }

    private func applyAttachmentSearchFilter() {
        let scopedIds = scopedSearchGroupIds
        guard search.isFiltering, !scopedIds.isEmpty else {
            attachmentSearchActionTask?.cancel()
            attachmentSearchActionTask = nil
            attachmentSearchModel.reset()
            return
        }
        attachmentSearchModel.searchText = search.trimmedQuery
        attachmentSearchModel.allowedGroupIds = scopedIds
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
        switch scope {
        case .active: return .window(.chats)
        case .unread: return .window(.unread)
        case .archived: return .window(.archived)
        case .left: return .window(.left)
        }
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
            Divider()
            Button {
                showDevices = false
                showRelays = false
                showShareInDetail = false
                mediaLibrarySelectedTarget = nil
                showMediaLibrary = true
            } label: {
                Label("Media & Files", systemImage: "photo.on.rectangle.angled")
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

            let attachmentSearchLayout = ChatListAttachmentSearchLayout(
                isFiltering: search.isFiltering,
                hasChatRows: !rows.isEmpty,
                identifierResolution: identifierQuery.resolution,
                hasMatchingAttachments: !attachmentSearchModel.filteredItems.isEmpty,
                hasLoadedAnyAttachments: attachmentSearchModel.didLoad,
                attachmentLoadError: attachmentSearchModel.loadError,
                hasMoreAttachments: attachmentSearchModel.hasMore,
                hasNewAttachments: attachmentSearchModel.hasNewAttachments,
                isLoadingAttachments: attachmentSearchModel.isLoading
            )

            List {
                if viewModel.windowSnapshot?.hasMoreBefore == true {
                    windowPageButton(.backward, viewModel: viewModel)
                    Button("Return to newest chats") {
                        listViewport.requestTop()
                        Task { await viewModel.returnWindowToTop() }
                    }
                }
                if groupsPinnedRows {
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
                if attachmentSearchLayout.showsAttachmentSection {
                    attachmentSearchSection(viewModel: viewModel, layout: attachmentSearchLayout)
                } else if attachmentSearchLayout.showsAttachmentContinuationFooter {
                    attachmentSearchContinuationFooter(layout: attachmentSearchLayout)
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
                if attachmentSearchLayout.showsEmptyState {
                    emptyState(attachmentSearchLayout: attachmentSearchLayout)
                }
            }
            .refreshable {
                if case .window = viewModel.listMode {
                    listViewport.requestTop()
                    await viewModel.returnWindowToTop()
                } else {
                    await viewModel.refreshRows()
                    if search.isFiltering, !scopedSearchGroupIds.isEmpty {
                        await attachmentSearchModel.load(using: appState, force: true)
                    }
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

    private func chatListRow(_ item: ChatsListViewModel.Item) -> some View {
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
            ChatRow(item: item)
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
                navigate(to: item)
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
                    guard let context = chatActionContext else { return }
                    Task { _ = await deleteLocal(groupIdHex: target.id, context: context) }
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
    private func emptyState(attachmentSearchLayout: ChatListAttachmentSearchLayout) -> some View {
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
                if attachmentSearchLayout.showsEmptyStateLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView {
                        Label("No Results", systemImage: "magnifyingglass")
                    } description: {
                        if attachmentSearchLayout.showsEmptyStateUnsearchedHistoryCopy {
                            Text("No matching items in loaded history")
                        } else {
                            Text("Check the spelling or try a different search.")
                        }
                    } actions: {
                        if attachmentSearchLayout.showsEmptyStateRefresh {
                            Button {
                                runAttachmentSearchAction {
                                    await attachmentSearchModel.load(using: appState, force: true)
                                }
                            } label: {
                                Label("New items available · Refresh", systemImage: "arrow.clockwise")
                            }
                            .disabled(attachmentSearchModel.isLoading)
                        }
                        if attachmentSearchLayout.showsEmptyStateLoadMore {
                            Button {
                                runAttachmentSearchAction {
                                    await attachmentSearchModel.load(using: appState, nextPage: true)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    if attachmentSearchModel.isLoading {
                                        ProgressView()
                                            .controlSize(.mini)
                                    }
                                    Text("Load more")
                                }
                            }
                            .disabled(attachmentSearchModel.isLoading)
                        }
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
                Button("Devices") {
                    showMediaLibrary = false
                    showDevices = true
                }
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
        bulkDeleteInProgress || bulkArchiveInProgress || bulkLeave.isBusy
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
        let context = chatActionContext

        return ChatListSelectionBar(count: items.count) {
            selectionAction(
                archiveAction == .unarchive ? "Unarchive" : "Archive",
                systemImage: archiveAction == .unarchive ? "tray.and.arrow.up" : "archivebox"
            ) {
                guard let context else { return }
                bulkArchiveInProgress = true
                defer { bulkArchiveInProgress = false }
                await runBulkAction(items, in: context, failureTitle: L10n.string("Some chats couldn’t be updated")) {
                    await setArchived(groupIdHex: $0, archived: archiveAction == .archive, context: context,
                                      presentsFailure: false)
                }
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
                            if let context { startBulkDelete(items, in: context) }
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
        switch scope {
        case .active:
            viewModel.items.filter { !$0.belongsToLeft }
        case .archived:
            viewModel.archivedItems.filter { !$0.belongsToLeft }
        case .unread:
            viewModel.items.filter { !$0.belongsToLeft && !$0.row.pendingConfirmation && ($0.hasUnread || $0.row.manuallyMarkedUnread) }
        case .left:
            (viewModel.items + viewModel.archivedItems).filter(\.belongsToLeft)
        }
    }

    private func currentRows(_ viewModel: ChatsListViewModel) -> [ChatsListViewModel.Item] {
        if case .window = viewModel.listMode {
            return viewModel.windowSnapshot?.rows.compactMap { viewModel.item(groupIdHex: $0.row.groupIdHex) } ?? []
        }
        let base = scopedRows(viewModel)
        let rows: [ChatsListViewModel.Item]
        if selectionMode && !bulkLeave.retainedIDs.isEmpty {
            let baseIDs = Set(base.map(\.id))
            let retained = (viewModel.items + viewModel.archivedItems).filter {
                bulkLeave.retainedIDs.contains($0.id) && !baseIDs.contains($0.id)
            }
            rows = retained.isEmpty ? base : base + retained
        } else {
            rows = base
        }
        let query = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { ChatListSearch.matches(query: query, in: $0.searchHaystack) }
    }

    @ViewBuilder
    private func attachmentSearchSection(
        viewModel: ChatsListViewModel,
        layout: ChatListAttachmentSearchLayout
    ) -> some View {
        Section("Attachments") {
            if layout.showsSectionRefresh {
                Button {
                    runAttachmentSearchAction {
                        await attachmentSearchModel.load(using: appState, force: true)
                    }
                } label: {
                    Label("New items available · Refresh", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .disabled(attachmentSearchModel.isLoading)
            }
            ForEach(attachmentSearchModel.filteredItems) { item in
                let title = AccountAttachmentLibraryPresentation.rowTitle(for: item)
                let chatTitle = viewModel.item(groupIdHex: item.groupIdHex)?.title
                let subtitle = AccountAttachmentLibraryPresentation.subtitle(for: item, chatTitle: chatTitle)
                Button {
                    navigate(toAttachment: item)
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
            }
            if let error = attachmentSearchModel.loadError {
                HStack(spacing: 12) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Retry") {
                        runAttachmentSearchAction {
                            await attachmentSearchModel.load(
                                using: appState,
                                force: attachmentSearchModel.items.isEmpty,
                                nextPage: !attachmentSearchModel.items.isEmpty
                            )
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .disabled(attachmentSearchModel.isLoading)
                }
            }
            if layout.showsSectionLoadMore {
                Button {
                    runAttachmentSearchAction {
                        await attachmentSearchModel.load(using: appState, nextPage: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if attachmentSearchModel.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text("Load more")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(attachmentSearchModel.isLoading)
            }
        }
    }

    @ViewBuilder
    private func attachmentSearchContinuationFooter(
        layout: ChatListAttachmentSearchLayout
    ) -> some View {
        Section {
            if let noMatchesMessage = layout.continuationFooterNoMatchesMessage {
                Text(noMatchesMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if layout.showsContinuationFooterRefresh {
                Button {
                    runAttachmentSearchAction {
                        await attachmentSearchModel.load(using: appState, force: true)
                    }
                } label: {
                    Label("New items available · Refresh", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .disabled(attachmentSearchModel.isLoading)
            }
            if layout.showsContinuationFooterLoadMore {
                Button {
                    runAttachmentSearchAction {
                        await attachmentSearchModel.load(using: appState, nextPage: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if attachmentSearchModel.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text("Load more")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(attachmentSearchModel.isLoading)
            }
        }
    }

    private func navigate(toAttachment item: AccountAttachmentItem) {
        let performance = appState.beginConversationOpenPerformance()
        viewModel?.retainDestination(groupIdHex: item.groupIdHex)
        exitSearch()
        showDevices = false
        showMediaLibrary = false
        showShareInDetail = false
        path = [
            ChatNavigationTarget(
                groupIdHex: item.groupIdHex,
                messageIdHex: item.messageIdHex,
                performance: performance
            )
        ]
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

    private func navigate(to item: ChatsListViewModel.Item) {
        let performance = appState.beginConversationOpenPerformance()
        viewModel?.retainDestination(groupIdHex: item.id)
        exitSearch()
        // Replace rather than append: one selected chat, and the split detail shows it.
        showDevices = false
        showRelays = false
        showMediaLibrary = false
        showShareInDetail = false
        path = [
            ChatNavigationTarget(
                groupIdHex: item.id,
                messageIdHex: item.firstUnreadMessageIdHex,
                unreadMessageIdHex: item.firstUnreadMessageIdHex,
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
                viewModel: viewModel,
                appState: appState,
                onGroupLeft: { groupIdHex in
                    viewModel.markGroupLeft(groupIdHex: groupIdHex)
                    path = ChatSplitSelection.pathRemoving(path, groupIdHex: groupIdHex, groupId: \.groupIdHex)
                },
                onGroupDeleted: { groupIdHex in
                    viewModel.removeChatListRow(groupIdHex: groupIdHex)
                    path = ChatSplitSelection.pathRemoving(path, groupIdHex: groupIdHex, groupId: \.groupIdHex)
                },
                onReaderPlaceChanged: { messageIdHex in
                    readerPlaceBox.current = ReaderPlace(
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
        guard let readerPlace = readerPlaceBox.current, readerPlace.navigationId == target.navigationId,
              readerPlace.groupIdHex == target.groupIdHex, readerPlace.layout != layout,
              readerPlace.messageIdHex != target.messageIdHex else { return target }
        return ChatNavigationTarget(
            groupIdHex: target.groupIdHex,
            messageIdHex: readerPlace.messageIdHex,
            unreadMessageIdHex: target.unreadMessageIdHex,
            performance: target.performance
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
        showMediaLibrary = false
        showRelays = false
        settingsDetailResetGeneration += 1
        switch destination {
        case .shareAndConnect:
            showDevices = false
            showShareInDetail = true
        case .devices:
            showShareInDetail = false
            showDevices = true
        }
    }

    private func consumePendingDevicesRoute() {
        guard let route = appState.navigation.pendingDevicesRoute else { return }
        guard appState.activeAccount?.accountIdHex == route.accountIdHex,
              !appState.isAccountUnlinked(accountIdHex: route.accountIdHex, accountRef: route.accountRef) else {
            appState.clearPendingDevicesRoute()
            return
        }
        exitSearch()
        endSelectionMode()
        let hasObstructingSheet = showNewChat || showAddProfile || showChatSyncInfo || secondarySheetVisible
        showNewChat = false
        showAddProfile = false
        showChatSyncInfo = false

        if ChatSplitSelection.layout(for: sizeClass) == .split {
            guard !hasObstructingSheet else { return }
            appState.clearPendingDevicesRoute()
            showSettingsInDetail(.devices)
            return
        }

        // Compact layout: wait for Settings, Relays, Media Library, pushed conversations,
        // or obstructing sheets to finish unwinding before setting `showDevices`,
        // because `.onChange(of: showSettings)` resets `showDevices = false` and sibling
        // destinations on the same `NavigationStack` cannot present simultaneously.
        let needsUnwind = ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: hasObstructingSheet,
            showSettings: showSettings,
            showRelays: showRelays,
            showMediaLibrary: showMediaLibrary,
            hasOpenChat: !path.isEmpty
        )
        if needsUnwind {
            showSettings = false
            showRelays = false
            showMediaLibrary = false
            path = []
            return
        }

        appState.clearPendingDevicesRoute()
        if showDevices {
            settingsDetailResetGeneration += 1
        } else {
            showDevices = true
        }
    }

    /// Only Settings and the chat list swap the split sidebar. Opening Devices or
    /// Share and Connect must not rebuild it, which would reset the sidebar's state.
    private var splitMode: String {
        showSettings ? "settings" : "chats"
    }

    private var splitDetailIdentity: ChatSplitDetailIdentity {
        ChatSplitSelection.detailIdentity(
            showDevices: showDevices,
            showRelays: showRelays,
            showMediaLibrary: showMediaLibrary,
            showSettings: showSettings,
            showShareInDetail: showShareInDetail,
            activeAccountIdHex: appState.activeAccount?.accountIdHex,
            selectedNavigationId: path.last?.navigationId,
            settingsDetailResetGeneration: settingsDetailResetGeneration
        )
    }

    /// Regular width: the detail shows Devices, Share and Connect from Settings,
    /// or the selected chat. Other Settings pages push within the sidebar. Back
    /// clears the chat and reveals the sidebar, so a hidden sidebar is never left without a way back.
    @ViewBuilder private var splitDetail: some View {
        if showDevices {
            LinkedDevicesView()
        } else if showRelays {
            RelaysView()
        } else if showMediaLibrary {
            AccountMediaLibraryView(
                chatsViewModel: viewModel,
                selectedMessageTarget: $mediaLibrarySelectedTarget
            )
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
        ), let item = rows.first(where: { $0.id == id }) else { return }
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
        case .archive, .unarchive:
            guard let context = chatActionContext else { return }
            Task { await setArchived(groupIdHex: item.id, archived: action == .archive, context: context) }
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
        showMediaLibrary = false
        showRelays = false
        showSettings = true
    }

    private var avatarSize: CGFloat {
        sizeClass == .regular ? 34 : 44
    }

    private var settingsButton: some View {
        ChatsSettingsToolbarButton(avatarSize: avatarSize, action: openSettings)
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

    /// The profile and runtime a chat action starts in. The action keeps this
    /// profile even if another one becomes active while it runs.
    private var chatActionContext: ChatLeaveOperation.Context? {
        appState.activeAccountRef.map {
            ChatLeaveOperation.Context(accountRef: $0, runtimeGeneration: appState.runtimeGeneration)
        }
    }

    /// Whether the list on screen is still the one an action started from. It
    /// binds to a new profile a moment after that profile becomes active.
    private func showsList(of context: ChatLeaveOperation.Context) -> Bool {
        appState.activeAccountRef == context.accountRef && viewModel?.currentAccount == context.accountRef
    }

    @MainActor
    private func startBulkDelete(_ items: [ChatsListViewModel.Item], in context: ChatLeaveOperation.Context) {
        guard !bulkDeleteInProgress else { return }
        bulkDeleteInProgress = true
        Task { @MainActor in
            defer { bulkDeleteInProgress = false }
            await runBulkAction(items, in: context, failureTitle: L10n.string("Some chats couldn’t be deleted")) {
                await deleteLocal(groupIdHex: $0, context: context, presentsFailure: false)
            }
        }
    }

    /// Runs `action` on each selected chat while the profile they were selected
    /// in is active. The rest are reported, and stay selected in that profile.
    private func runBulkAction(
        _ items: [ChatsListViewModel.Item],
        in context: ChatLeaveOperation.Context,
        failureTitle: String,
        action: (_ groupIdHex: String) async -> Bool
    ) async {
        let unfinished = await ChatListSelection.runInTurn(
            items.map(\.id), isCurrent: { leaveContextIsCurrent(context) }, action: action
        )
        let isSameProfile = appState.activeAccountRef == context.accountRef
        guard !unfinished.isEmpty else {
            if isSameProfile { endSelectionMode() }
            return
        }
        if isSameProfile { selectedChatIds = Set(unfinished) }
        Haptics.error()
        appState.present(.error(
            failureTitle,
            message: L10n.plural("%lld chats remain. Try again.", Int64(unfinished.count))
        ))
    }

    @MainActor
    @discardableResult
    private func deleteLocal(
        groupIdHex: String,
        context: ChatLeaveOperation.Context,
        presentsFailure: Bool = true
    ) async -> Bool {
        guard !deletingChatIds.contains(groupIdHex) else { return false }
        deletingChatIds.insert(groupIdHex)
        defer { deletingChatIds.remove(groupIdHex) }
        do {
            let client = try appState.currentMarmotClient()
            _ = try await client.deleteGroupLocal(
                accountRef: context.accountRef,
                groupIdHex: groupIdHex
            )
            appState.attachmentPolicyBridge.refreshContactsIfChanged()
            guard showsList(of: context) else { return true }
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
                fallbackIsLastAdmin: false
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
            appState.attachmentPolicyBridge.refreshContactsIfChanged()
            didLeave = true
        })
        guard leaveContextIsCurrent(liveContext), !Task.isCancelled else { return .cancelled }
        switch result {
        case .left:
            if didLeave { viewModel?.markGroupLeft(groupIdHex: groupIdHex) }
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
    @discardableResult
    private func setArchived(
        groupIdHex: String,
        archived: Bool,
        context: ChatLeaveOperation.Context,
        presentsFailure: Bool = true
    ) async -> Bool {
        do {
            let client = try appState.currentMarmotClient()
            let updated = try await client.setGroupArchived(
                accountRef: context.accountRef,
                groupIdHex: groupIdHex,
                archived: archived
            )
            guard showsList(of: context) else { return true }
            // The chats subscription only fires on transport events, not local
            // projection writes, so reflect the archive change immediately.
            viewModel?.applyLocalGroupChange(updated)
            Haptics.success()
            return true
        } catch {
            if presentsFailure {
                Haptics.error()
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't archive chat"), error: error))
            }
            return false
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
    let viewModel: ChatsListViewModel
    let appState: AppState
    let onGroupLeft: (String) -> Void
    let onGroupDeleted: (String) -> Void
    var onReaderPlaceChanged: ((String?) -> Void)? = nil
    @State private var timedOut = false
    @State private var retryPerformance: ConversationOpenPerformance?

    private var performance: ConversationOpenPerformance? { retryPerformance ?? target.performance }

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
            initialAppState: appState,
            openPerformance: performance,
            onChatListRowUpdated: { viewModel.enqueueChatListRowUpdate($0) },
            onGroupChanged: { viewModel.applyLocalGroupChange($0) },
            onGroupLeft: onGroupLeft,
            onGroupDeleted: onGroupDeleted,
            onDraftChanged: { viewModel.refreshDisplayProjections() },
            onReaderPlaceChanged: onReaderPlaceChanged
        )
        .id(target.groupIdHex)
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

/// The values of a chat-list row that an open conversation consumes.
nonisolated struct ChatDestinationConversationInputs: Equatable {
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
}

private extension ChatDestinationConversationInputs {
    @MainActor init(_ view: ChatDestinationConversation) {
        self.init(chat: view.chat, title: view.title, avatarAsset: view.avatarAsset, avatarSeed: view.avatarSeed,
                  otherMember: view.otherMember, memberCount: view.memberCount,
                  leaveRequestPending: view.leaveRequestPending, groupIdHex: view.target.groupIdHex,
                  messageIdHex: view.target.messageIdHex, unreadMessageIdHex: view.target.unreadMessageIdHex)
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

private struct ChatsSettingsToolbarButton: View {
    @Environment(AppState.self) private var appState
    let avatarSize: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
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
}

private struct ChatsListTopBannersView: View {
    @Environment(AppState.self) private var appState
    let isConnectivityCatchUpInProgress: Bool
    let hasVisibleChats: Bool
    let onOpenDevices: () -> Void
    let onOpenRelays: () -> Void
    let onShowChatSyncInfo: () -> Void

    var body: some View {
        let notices = appState.historyNotices.accountNotices
        let deviceBanner = appState.deviceLinks.attentionBanner(
            using: appState,
            hasVisibleChats: hasVisibleChats
        )
        let relayCriticalBanner = appState.relayHealth.criticalBanner
        VStack(spacing: 0) {
            if isConnectivityCatchUpInProgress {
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

            if let relayCriticalBanner {
                RelayHealthCriticalBannerView(
                    banner: relayCriticalBanner,
                    onOpenRelays: onOpenRelays
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }

            // Account-wide notices; group-scoped ones show in their conversation.
            ForEach(notices, id: \.noticeId) { notice in
                HistoryNoticeBanner(
                    message: HistoryNoticePresentation.message(for: notice.cause),
                    isDismissing: appState.historyNotices.dismissing.contains(notice.noticeId)
                ) {
                    Task { _ = await appState.historyNotices.dismiss([notice.noticeId], using: appState) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }

            if let banner = deviceBanner {
                DeviceAttentionBannerView(
                    banner: banner,
                    onOpenDevices: onOpenDevices,
                    onShowChatSyncInfo: onShowChatSyncInfo
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }

            if relayCriticalBanner != nil || !notices.isEmpty || deviceBanner != nil {
                Color.clear
                    .frame(height: 6)
            }
        }
    }
}
