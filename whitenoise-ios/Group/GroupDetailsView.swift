import SwiftUI
import UIKit
import MarmotKit

enum GroupDetailsConfirmation: Identifiable {
    case leave
    case deleteLocal
    case remove(GroupMemberDetailsFfi)
    case selfDemote
    case disband

    var id: String {
        switch self {
        case .leave:
            return "leave"
        case .deleteLocal:
            return "delete-local"
        case .remove(let member):
            return "remove-\(member.memberIdHex)"
        case .selfDemote:
            return "self-demote"
        case .disband:
            return "disband"
        }
    }
}

/// Full-page conversation details, pushed from the conversation header.
/// Direct messages and groups share one information architecture — identity,
/// actions, shared media, settings, people, technical details, destructive
/// actions — with contextual differences: a DM leads with the contact's
/// identity and shared groups, a group with its roster and admin editing.
struct GroupDetailsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Bindable var viewModel: ConversationViewModel
    var openAddMembersOnAppear = false
    var onGroupChanged: (AppGroupRecordFfi) -> Void = { _ in }
    var onGroupLeft: (String) -> Void = { _ in }
    var onGroupDeleted: (String) -> Void = { _ in }

    @State private var model = GroupDetailsViewModel()
    @State private var sharedMediaGallery: MessageMediaGallery?
    /// Presents the tapped member contextually, with moderation scope.
    @State private var memberProfileTarget: MemberProfileTarget?
    @State private var showTechnicalDetails = false
    @State private var showNotifications = false
    @State private var mediaLibraryCategory: SharedMediaLibraryPresentation.Category?
    @State private var showRelays = false
    @State private var showContactProfile = false
    @State private var showsAvatarViewer = false
    @State private var showAddContactToGroup = false
    @State private var didOpenRequestedAddMembers = false
    @State private var blockedUsers = BlockedUsersModel()
    @State private var blockReload = 0
    @State private var contactIdentity = ProfileAddressVerificationModel()
    @State private var confirmsSiblingRepair = false
    @State private var confirmsSiblingGrant = false
    @State private var rejoinSelection: GroupRejoinSelection?
    @State private var recoveryRoute: RuntimeEventRouter.GroupRecoveryUpdate?

    private var isAdmin: Bool {
        viewModel.canEditGroup && !viewModel.isGroupDisbandingOrDisbanded
    }
    private var isDirectMessage: Bool { viewModel.groupDisplay.isDirectMessage }
    private var retentionPresentation: GroupRetentionControlPresentation {
        model.retentionPresentation
    }
    /// Membership or epoch changes can change which leaves advertise linked devices
    /// or reflect an automatic activation commit.
    private var accountDevicesActivationKey: String {
        let epoch = viewModel.conversationWindow?.header.epoch.map(String.init) ?? "none"
        return "\(viewModel.group.groupIdHex)/\(appState.runtimeGeneration)/\(isAdmin)/"
            + "\(epoch)/\(viewModel.members.hashValue)/\(viewModel.groupMemberDetails.count)"
    }

    private var memberCount: Int {
        viewModel.groupMemberDetails.isEmpty ? viewModel.members.count : viewModel.groupMemberDetails.count
    }

    var body: some View {
        @Bindable var model = model
        // @ObservationIgnored, so this never triggers a re-render; it guarantees
        // the model's conversation/onGroupChanged are set before any method runs.
        model.conversation = viewModel
        model.onGroupChanged = onGroupChanged
        model.onGroupLeft = onGroupLeft
        model.onGroupDeleted = onGroupDeleted
        return Form {
            if isDirectMessage {
                contactIdentitySection
            } else {
                groupIdentitySection
            }
            groupLifecycleSection
            if shouldShowAccountDevicesReadiness,
               let readiness = viewModel.accountDevicesReadiness,
               readiness.ownAccount != nil {
                accountDevicesReadinessSection(readiness)
            }
            if isDirectMessage {
                encryptionStatusSection
                contactProfileActionsSection
                contactSharedContentSection
                contactChatActionsSection
                if shouldShowAccountDevicesReadiness,
                   let readiness = viewModel.accountDevicesReadiness,
                   readiness.ownAccount == nil {
                    accountDevicesReadinessSection(readiness)
                }
            } else {
                actionsRowSection
                encryptionStatusSection
                sharedMediaSection
                settingsSection
                if shouldShowAccountDevicesReadiness,
                   let readiness = viewModel.accountDevicesReadiness,
                   readiness.ownAccount == nil {
                    accountDevicesReadinessSection(readiness)
                }
                GroupMembersSection(
                    viewModel: viewModel,
                    model: model,
                    memberCount: memberCount,
                    memberActions: memberActions(for:),
                    onSelectMember: { member in
                        memberProfileTarget = MemberProfileTarget(member: member)
                    }
                )
                relaysSection
            }
            if shouldShowSiblingRecoverySection {
                siblingRecoverySection
            }
            if viewModel.moderation.canModerateReports {
                Section {
                    NavigationLink {
                        GroupModerationView(conversation: viewModel)
                            .environment(\.requestsAvatars, !viewModel.avatarsHeld)
                    } label: {
                        Label("Moderation", systemImage: "flag")
                    }
                }
            }
            if !isDirectMessage {
                technicalDetailsSection
                destructiveActionsSection
            }

            if appState.developerMode, !isDirectMessage {
                Section {
                    NavigationLink {
                        ChatDeveloperToolsView(model: model, conversation: viewModel)
                    } label: {
                        Label("Chat Developer Tools", systemImage: "wrench.and.screwdriver")
                    }
                }
            }

            if let actionError = model.actionError ?? model.notifyModeError {
                Section {
                    Label(actionError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .environment(\.avatarGroupIdHex, viewModel.group.groupIdHex)
        .productScreen(.groupDetails)
        .navigationTitle(isDirectMessage ? Text("Chat Info") : Text("Group Info"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .navigationDestination(item: $memberProfileTarget) { target in
            // Resolve the live roster entry so promote/demote done from the
            // destination is reflected without reopening it.
            let member = viewModel.groupMemberDetails.first {
                $0.memberIdHex == target.member.memberIdHex
            } ?? target.member
            profileDestination(
                npub: member.npub,
                moderation: moderationContext(for: member)
            )
            .groupChangeAdvisoryAlert(model.advisoryPrompter)
        }
        .navigationDestination(isPresented: $showContactProfile) {
            if let contactNpub {
                ProfileContentView(npub: contactNpub, showsMessageAction: false,
                                   allowsRemoteAvatars: viewModel.showsAvatars, avatarConversation: viewModel)
                    .toolbarRole(.editor)
            }
        }
        .sheet(isPresented: $showAddContactToGroup) {
            if let contactNpub {
                AddToGroupSheet(
                    contactNpub: contactNpub,
                    contactName: contactTitle,
                    groups: model.addableGroups,
                    isLoading: model.isLoadingSharedGroups,
                    loadError: model.sharedGroupsLoadError,
                    onReload: { await model.loadSharedGroups(using: appState, force: true) },
                    onAdded: {
                        await model.loadSharedGroups(using: appState, force: true)
                    }
                )
                .appAppearance()
            }
        }
        // Unwind every details-owned presentation when a chat navigation
        // posts; isPresented pushes otherwise re-assert over the new stack.
        .onChange(of: appState.pendingChatId) { _, pending in
            if pending != nil {
                showContactProfile = false
                showNotifications = false
                mediaLibraryCategory = nil
                showRelays = false
                memberProfileTarget = nil
                showAddContactToGroup = false
            }
        }
        .environment(\.requestsAvatars, !viewModel.avatarsHeld)
        .navigationDestination(isPresented: $showNotifications) {
            ChatNotificationsView(model: model)
        }
        .navigationDestination(item: $mediaLibraryCategory) { category in
            SharedMediaLibraryView(conversation: viewModel, initialCategory: category)
                .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
        }
        .navigationDestination(isPresented: $showRelays) {
            GroupRelaysView(relays: viewModel.group.relays)
        }
        .toolbar {
            if !isDirectMessage && isAdmin {
                ToolbarItem(placement: .topBarTrailing) {
                    WNButton(title: "Edit", emphasis: .secondary, size: .compact, action: openGroupInfoEditor)
                        .disabled(model.membershipActionInFlight)
                }
            }
        }
        .sheet(isPresented: $model.showAddMembers) {
            AddMembersSheet(
                normalize: { try await appState.currentMarmotClient().normalizeMemberRef(memberRef: $0) },
                onSubmit: { submission in try await model.invite(submission, using: appState) },
                excludedAccountIds: AddMembersPresentation.excludedInviteAccountIds(
                    activeAccountIdHex: appState.activeAccount?.accountIdHex,
                    members: viewModel.members,
                    groupMemberDetails: viewModel.groupMemberDetails
                ),
                excludedMemberMessage: AddMembersPresentation.existingMemberMessage
            )
            .groupChangeAdvisoryAlert(model.advisoryPrompter)
            .appAppearance()
        }
        .onChange(of: viewModel.canInviteMembers) { _, _ in
            model.reconcileInviteAccess()
        }
        .onChange(of: model.canEditRetention) { _, _ in
            model.reconcileRetentionEditorAccess()
        }
        .sheet(isPresented: $model.showRetentionEditor) {
            GroupRetentionEditorSheet(
                currentSeconds: viewModel.group.disappearingMessageSecs,
                onSubmit: GroupRetentionSubmitter { seconds in
                    await model.updateRetention(seconds: seconds, using: appState)
                }
            )
            .groupChangeAdvisoryAlert(model.advisoryPrompter)
            .appAppearance()
        }
        .sheet(isPresented: $model.showProfileEditor) {
            GroupInfoEditSheet(
                model: model,
                hasCurrentImage: viewModel.group.avatarUrl != nil || viewModel.group.imageHashHex != nil,
                showsCurrentAvatar: hasGroupImage
            ) {
                let groupDisplay = viewModel.groupDisplay
                groupAvatar(groupDisplay: groupDisplay, displayTitle: viewModel.displayTitle(for: groupDisplay))
            }
            .groupChangeAdvisoryAlert(model.advisoryPrompter)
            .appAppearance()
        }
        .fullScreenCover(item: $model.pendingConfirmation) { confirmation in
            fullScreenConfirmation(for: confirmation)
                .appAppearance()
        }
        // Sheets and the member profile that submit group changes show the prompt themselves.
        .groupChangeAdvisoryAlert(
            model.advisoryPrompter,
            isEnabled: !model.showAddMembers && !model.showProfileEditor && !model.showRetentionEditor
                && memberProfileTarget == nil
        )
        .onDisappear {
            model.advisoryPrompter.cancelPending()
            model.cancelSharedMediaLoad()
            if appState.runtimeEvents.groupDetailsRecoveryRoute?.id == recoveryRoute?.id {
                appState.runtimeEvents.groupDetailsRecoveryRoute = nil
            }
        }
        .onAppear {
            updateRecoveryRoute()
        }
        .onChange(of: appState.activeAccount?.accountIdHex) { _, _ in
            updateRecoveryRoute()
        }
        .onChange(of: viewModel.group.groupIdHex) { _, _ in
            updateRecoveryRoute()
        }
        .task(id: appState.runtimeEvents.groupRecoveryUpdate) {
            guard let update = appState.runtimeEvents.groupRecoveryUpdate,
                  update.groupID == viewModel.group.groupIdHex,
                  update.accountID == appState.activeAccount?.accountIdHex else { return }
            await viewModel.handleGroupStateUpdated(using: appState)
        }
        .fullScreenCover(item: $sharedMediaGallery) { gallery in
            MessageMediaFullscreenGalleryView(
                gallery: gallery,
                onLoadMedia: mediaLoader,
                forwardingContext: MediaForwardingContext(
                    viewModel: viewModel,
                    destinationProvider: { try await viewModel.forwarding.destinations() }
                ),
                onGoToMessage: { messageIdHex in
                    appState.presentChat(
                        groupIdHex: viewModel.group.groupIdHex,
                        messageIdHex: messageIdHex
                    )
                },
                onDismiss: { sharedMediaGallery = nil }
            )
        }
        .task(id: "\(isDirectMessage)/\(contactAccountIdHex ?? "")/\(contactNip05 ?? "")") {
            guard isDirectMessage else {
                contactIdentity.applyResolvedAccount(nil)
                return
            }
            contactIdentity.applyResolvedAccount(contactAccountIdHex)
            await contactIdentity.verifyDeclaredNip05(contactNip05)
        }
        .task(id: blockSubscriptionKey) {
            guard let peer = blockablePeer else { return }
            await blockedUsers.run(using: appState, target: peer)
        }
        .task(id: appState.developerMode) {
            await model.refreshGroupManagementAndNotify()
            await model.refreshVisibleDebugState(using: appState)
        }
        .task(id: viewModel.groupMlsRefreshGeneration) {
            await model.refreshVisibleDebugState(using: appState)
        }
        .task(id: "\(viewModel.group.groupIdHex)/\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)") {
            await viewModel.recovery.refresh(using: appState, groupID: viewModel.group.groupIdHex)
            if openAddMembersOnAppear, !didOpenRequestedAddMembers, isAdmin, !isDirectMessage {
                didOpenRequestedAddMembers = true
                model.showAddMembers = true
            }
            if !isDirectMessage {
                await model.loadSharedMedia(using: appState, force: true)
            }
            await model.loadSharedGroups(using: appState)
            guard !isDirectMessage else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refreshSharedMediaVersion(using: appState)
            }
        }
        .onReceive(appState.attachmentProjectionUpdates) { update in
            guard !isDirectMessage else { return }
            model.observeProjectionUpdate(update, using: appState)
        }
        .onChange(of: appState.retentionSweepGeneration) { _, _ in
            guard !isDirectMessage,
                  appState.retentionSweepPrunedGroupIds.contains(viewModel.group.groupIdHex) else { return }
            model.invalidateLinkSummary(using: appState)
        }
        .task(id: muteStateKey) {
            model.loadMuteState(using: appState)
        }
        .task(id: accountDevicesActivationKey) {
            await viewModel.refreshAccountDevicesActivation()
            await model.refreshVisibleDebugState(using: appState)
        }
        .alert("Turn On Linked Devices Now?", isPresented: $model.confirmsEnableAccountDevices) {
            Button("Turn On Now") { Task { await model.enableAccountDevices(using: appState) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Linked devices will turn on automatically soon, or you can turn them on right now. This can’t be turned off.")
        }
        .alert(SiblingChatRecoveryPresentation.confirmationTitle, isPresented: $confirmsSiblingRepair) {
            Button(L10n.string("Repair")) {
                Task {
                    _ = await viewModel.recovery.requestSiblingResync(
                        using: appState,
                        groupID: viewModel.group.groupIdHex
                    )
                }
            }
            Button(L10n.string("Cancel"), role: .cancel) {}
        } message: {
            Text(SiblingChatRecoveryPresentation.confirmationMessage)
        }
        .onChange(of: viewModel.recovery.status?.siblingRecovery?.state) { _, next in
            if next != .awaitingGrantConfirmation { confirmsSiblingGrant = false }
        }
        .onChange(of: appState.activeAccountRef) { confirmsSiblingGrant = false }
        .onChange(of: appState.runtimeGeneration) { confirmsSiblingGrant = false }
        .alert(SiblingChatRecoveryPresentation.grantConfirmationTitle, isPresented: $confirmsSiblingGrant) {
            Button(SiblingChatRecoveryPresentation.confirmActionTitle) {
                Task {
                    _ = await viewModel.recovery.confirmSiblingResync(
                        using: appState,
                        groupID: viewModel.group.groupIdHex
                    )
                }
            }
            Button(L10n.string("Cancel"), role: .cancel) {}
        } message: {
            Text(
                SiblingChatRecoveryPresentation.grantConfirmationMessage(
                    deliveryUnverified: viewModel.recovery.status?.siblingRecovery?.deliveryUnverified == true
                )
            )
        }
        .groupRejoinInvitationSheet(
            selection: $rejoinSelection,
            model: viewModel.recovery,
            appState: appState,
            onRejoined: {
                await viewModel.refreshGroupManagement()
                await viewModel.refreshAccountDevicesActivation()
                onGroupChanged(viewModel.group)
            }
        )
        .task(id: model.muteExpiresAt) {
            guard let deadline = model.muteExpiresAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                try Task.checkCancellation()
                model.loadMuteState(using: appState)
            } catch { }
        }
        .refreshable {
            model.loadMuteState(using: appState)
            await viewModel.recovery.refresh(using: appState, groupID: viewModel.group.groupIdHex)
            if !isDirectMessage {
                await model.loadSharedMedia(using: appState, force: true)
            }
            await model.loadSharedGroups(using: appState, force: true)
        }
    }

    // MARK: - Navigation hooks

    /// Details is pushed over the conversation; search lives in the
    /// conversation chrome, so pop back and activate it there.
    private func openConversationSearch() {
        dismiss()
        viewModel.search.activate()
    }

    private func openChat(_ groupIdHex: String) {
        DeferredChatPresentation.present(
            groupIdHex: groupIdHex,
            using: appState,
            dismissFirst: dismiss
        )
    }

    private var mediaLoader: ConversationMediaLoader {
        ConversationMediaLoader { media in
            try await viewModel.data(for: media)
        } playbackFileURL: { media in
            try await viewModel.playbackFileURL(for: media)
        } admitAutomaticAttachment: { media in
            await viewModel.admitAutomaticAttachment(for: media)
        } verifiedKind: { media in
            viewModel.verifiedKind(for: media)
        }
    }

    // MARK: - Confirmations

    @ViewBuilder
    private func fullScreenConfirmation(for confirmation: GroupDetailsConfirmation) -> some View {
        switch confirmation {
        case .leave:
            FullScreenConfirmationDialog(
                title: isDirectMessage ? L10n.string("Leave this chat?") : L10n.string("Leave this group?"),
                message: GroupManagementPresentation.leaveConfirmationMessage(state: viewModel.managementState),
                systemImage: "rectangle.portrait.and.arrow.right",
                destructiveTitle: "Leave",
                onConfirm: {
                    model.pendingConfirmation = nil
                    Task { await model.leave(using: appState, dismiss: { dismiss() }) }
                },
                onCancel: { model.pendingConfirmation = nil }
            )
        case .deleteLocal:
            FullScreenConfirmationDialog(
                title: "Delete local copy?",
                message: "This removes the local history from this device. It won't send a leave proposal.",
                systemImage: "trash",
                destructiveTitle: "Delete Local Copy",
                onConfirm: {
                    model.pendingConfirmation = nil
                    Task { await model.deleteLocal(using: appState, dismiss: { dismiss() }) }
                },
                onCancel: { model.pendingConfirmation = nil }
            )
        case .remove(let member):
            FullScreenConfirmationDialog(
                title: "Remove this member?",
                message: "They'll stop receiving new messages in this group.",
                systemImage: "person.crop.circle.badge.minus",
                destructiveTitle: "Remove from Group",
                onConfirm: {
                    model.pendingConfirmation = nil
                    Task { await model.remove(member: member, using: appState) }
                },
                onCancel: { model.pendingConfirmation = nil }
            )
        case .selfDemote:
            FullScreenConfirmationDialog(
                title: "Step down as admin?",
                message: "You'll stay in the group, but another admin will need to restore your admin status.",
                systemImage: "star.slash",
                destructiveTitle: "Step Down",
                onConfirm: {
                    model.pendingConfirmation = nil
                    Task { await model.selfDemote(using: appState) }
                },
                onCancel: { model.pendingConfirmation = nil }
            )
        case .disband:
            FullScreenConfirmationDialog(
                title: L10n.string("End this group?"),
                message: GroupManagementPresentation.disbandConfirmationMessage,
                systemImage: "xmark.circle",
                destructiveTitle: L10n.string("End Group"),
                onConfirm: {
                    model.pendingConfirmation = nil
                    Task { await model.endGroup(using: appState) }
                },
                onCancel: { model.pendingConfirmation = nil }
            )
        }
    }

    // MARK: - Identity

    private var groupIdentitySection: some View {
        let groupDisplay = viewModel.groupDisplay
        let displayTitle = viewModel.displayTitle(for: groupDisplay)
        return Section {
            VStack(spacing: 10) {
                Group {
                    if let reveal = viewModel.avatarReveal() {
                        avatarRevealButton(reveal) {
                            groupAvatar(groupDisplay: groupDisplay, displayTitle: displayTitle)
                                .frame(width: 104, height: 104)
                        }
                    } else if hasGroupImage {
                        Button {
                            showsAvatarViewer = true
                        } label: {
                            groupAvatar(groupDisplay: groupDisplay, displayTitle: displayTitle)
                                .frame(width: 104, height: 104)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.string("Photo"))
                    } else if isAdmin {
                        Button {
                            openGroupInfoEditor()
                        } label: {
                            groupAvatar(groupDisplay: groupDisplay, displayTitle: displayTitle)
                                .frame(width: 104, height: 104)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.string("Set group image"))
                        .disabled(model.membershipActionInFlight)
                    } else {
                        groupAvatar(groupDisplay: groupDisplay, displayTitle: displayTitle)
                            .frame(width: 104, height: 104)
                    }
                }
                .wnAvatarViewer(isPresented: $showsAvatarViewer) { size in
                    groupAvatar(groupDisplay: groupDisplay, displayTitle: displayTitle,
                                nativeMaxPixelSize: NativeAvatarImageCache.viewerPixelSize(for: size, displayScale: displayScale))
                        .frame(width: size, height: size)
                }

                Text(displayTitle)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text(L10n.plural("Group · %lld members", Int64(memberCount)))
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if let description = ContentSanitizer.multilineText(
                    viewModel.group.description,
                    maxLength: ContentSanitizer.maxGroupDescriptionLength
                ) {
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                } else if isAdmin {
                    Button {
                        openGroupInfoEditor()
                    } label: {
                        Text("Add Description")
                            .font(.callout)
                    }
                    .disabled(model.membershipActionInFlight)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
        }
    }

    private func groupAvatar(
        groupDisplay: GroupDisplay.Resolved,
        displayTitle: String,
        nativeMaxPixelSize: Int = NativeAvatarImageCache.thumbnailPixelSize
    ) -> some View {
        GroupAvatarBubble(
            groupIdHex: viewModel.group.groupIdHex,
            imageHashHex: viewModel.selectedImageHash,
            seed: viewModel.selectedAvatarSeed,
            title: displayTitle,
            pictureURL: viewModel.selectedAvatarURL,
            profileAccountIdHex: viewModel.headerAvatarOwnerAccountIdHex,
            nativeAsset: viewModel.showsAvatars ? viewModel.windowHeader?.avatarAsset : nil,
            usesNativeAsset: viewModel.conversationWindow != nil,
            nativeMaxPixelSize: nativeMaxPixelSize
        )
    }

    private func contactAvatar(maxPixelSize: Int = NativeAvatarImageCache.thumbnailPixelSize) -> some View {
        NativeAvatarBubble(
            seed: contactAccountIdHex ?? viewModel.group.groupIdHex,
            title: contactTitle,
            asset: viewModel.showsAvatars ? viewModel.windowHeader?.avatarAsset : nil,
            maxPixelSize: maxPixelSize,
            ownerAccountIdHex: contactAccountIdHex,
            groupIdHex: viewModel.group.groupIdHex
        )
    }

    /// When avatars are held (unaccepted invite, Lockdown Mode, or fetch policy),
    /// a tap loads the chat's pictures instead of opening one.
    private func avatarRevealButton(_ reveal: ConversationViewModel.AvatarReveal, @ViewBuilder avatar: () -> some View) -> some View {
        Button {
            Task { await viewModel.revealAvatars(reveal) }
        } label: {
            avatar().overlay(alignment: .bottomTrailing) { AvatarRevealBadge(diameter: 30) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.string("Profile and Group Pictures"))
        .accessibilityHint(L10n.string("Tap to load"))
    }

    private var hasContactImage: Bool {
        guard viewModel.showsAvatars, !viewModel.isHeaderAvatarSuppressedByLockdown else { return false }
        return viewModel.windowHeader?.avatarAsset?.hasStoredImage == true
    }

    private var contactIdentitySection: some View {
        Section {
            VStack(spacing: 10) {
                ProfileIdentityHeader(
                    name: contactTitle,
                    npub: contactNpub,
                    profileName: contactProfileName,
                    nostrAddress: contactNip05,
                    isAddressVerified: contactIdentity.verifiedNip05 == contactNip05,
                    isOfficialAccount: viewModel.isOfficialDirectChat
                ) { size in
                    if let reveal = viewModel.avatarReveal() {
                        avatarRevealButton(reveal) {
                            contactAvatar().frame(width: size, height: size)
                        }
                    } else {
                        Button {
                            showsAvatarViewer = true
                        } label: {
                            contactAvatar().frame(width: size, height: size)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.string("Photo"))
                        .disabled(!hasContactImage)
                    }
                }
                .wnAvatarViewer(isPresented: $showsAvatarViewer) { size in
                    contactAvatar(maxPixelSize: NativeAvatarImageCache.viewerPixelSize(for: size, displayScale: displayScale)).frame(width: size, height: size)
                }
                dynamicTypeSize.detailsQuickActionsLayout {
                    DetailsQuickAction(title: "About") {
                        Button { showContactProfile = true } label: {
                            Image(systemName: "person.crop.circle")
                        }
                        .disabled(contactNpub == nil)
                    }
                    DetailsQuickAction(title: model.isMuted ? "Unmute" : "Mute") {
                        Menu {
                            Button(model.isMuted ? "Unmute" : "Mute") {
                                model.setMuted(!model.isMuted, using: appState)
                            }
                            .disabled(!model.isMuteStateLoaded)
                            Button("Notifications") { showNotifications = true }
                        } label: {
                            Image(systemName: model.isMuted ? "bell" : "bell.slash")
                        }
                    }
                    DetailsQuickAction(title: "Disappearing") {
                        Button { model.openRetentionEditor() } label: {
                            Image(systemName: "timer")
                        }
                        .disabled(!isAdmin || model.membershipActionInFlight)
                    }
                    DetailsQuickAction(title: "Search") {
                        Button(action: openConversationSearch) {
                            Image(systemName: "magnifyingglass")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .listRowInsets(.init(top: 24, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)

    }

    private var contactProfileActionsSection: some View {
        Section {
            if contactNpub != nil {
                GroupsInCommonRow(
                    sharedGroups: model.sharedGroups,
                    hasLoaded: model.groupsLoadState.hasLoaded,
                    loadError: model.sharedGroupsLoadError,
                    onRetry: { Task { await model.loadSharedGroups(using: appState, force: true) } },
                    onOpenChat: openChat,
                    onAddToGroup: { showAddContactToGroup = true },
                    canAddToGroup: !blockedUsers.targetIsBlocked
                )
            }
            if let contactAccountIdHex {
                ContactNicknameRow(accountIdHex: contactAccountIdHex)
                ProfileFollowButton(accountIdHex: contactAccountIdHex)
                    .disabled(blockedUsers.targetIsBlocked)
                BlockUserActions(model: blockedUsers) { blockReload += 1 }
                    .disabled(blockablePeer == nil)
            }
        }
    }

    private var contactSharedContentSection: some View {
        Section("Shared in Chat") {
            NavigationLink {
                SharedMediaLibraryView(conversation: viewModel, initialCategory: .media)
                    .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
            } label: {
                Label("Photos & Videos", systemImage: "photo.on.rectangle.angled")
            }
            NavigationLink {
                SharedMediaLibraryView(conversation: viewModel, initialCategory: .links)
                    .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
            } label: {
                Label("Links", systemImage: "link")
            }
            NavigationLink {
                SharedMediaLibraryView(conversation: viewModel, initialCategory: .files)
                    .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
            } label: {
                Label("Documents", systemImage: "doc")
            }
        }
    }

    private var contactChatActionsSection: some View {
        Section("Chat Actions") {
            NavigationLink {
                GroupRelaysView(relays: viewModel.group.relays)
            } label: {
                Label("Relays", systemImage: "network")
            }
            if appState.developerMode {
                NavigationLink {
                    ChatDeveloperToolsView(model: model, conversation: viewModel)
                } label: {
                    Label("Developer Tools", systemImage: "wrench.and.screwdriver")
                }
            }
            Button(viewModel.group.archived ? "Unarchive" : "Archive", systemImage: "archivebox") {
                Task { await model.setArchived(!viewModel.group.archived, using: appState) }
            }
            .disabled(model.membershipActionInFlight)
            destructiveActionRows
        }
    }

    // MARK: - Actions

    private var actionsRowSection: some View {
        Section {
            dynamicTypeSize.detailsQuickActionsLayout {
                if isDirectMessage {
                    DetailsActionButton(
                        title: "About",
                        systemImage: "person.crop.circle",
                        isDisabled: contactNpub == nil,
                        appearance: .circular,
                        action: { showContactProfile = true }
                    )
                }
                DetailsActionButton(
                    title: model.isMuted ? "Unmute" : "Mute",
                    systemImage: model.isMuted ? "bell.fill" : "bell.slash",
                    isDisabled: !model.isMuteStateLoaded,
                    appearance: .circular,
                    action: { model.setMuted(!model.isMuted, using: appState) }
                )
                switch retentionPresentation.header {
                case .actionButton(let isEnabled):
                    DetailsActionButton(
                        title: "Disappearing",
                        systemImage: "timer",
                        isDisabled: !isEnabled,
                        appearance: .circular,
                        action: { model.openRetentionEditor() }
                    )
                case .readOnlyStatus(
                    let compactDuration,
                    let showsLockBadge,
                    let accessibilityValue
                ):
                    readOnlyRetentionHeaderStatus(
                        compactDuration: compactDuration,
                        showsLockBadge: showsLockBadge,
                        accessibilityValue: accessibilityValue
                    )
                }
                DetailsActionButton(
                    title: "Search",
                    systemImage: "magnifyingglass",
                    appearance: .circular,
                    action: openConversationSearch
                )
            }
            // Form cells clip overflow; leave room for the glass press expansion.
            .padding(.vertical, 12)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    private func readOnlyRetentionHeaderStatus(
        compactDuration: String,
        showsLockBadge: Bool,
        accessibilityValue: String
    ) -> some View {
        let borderOpacity = colorSchemeContrast == .increased ? 1.0 : 0.7
        let borderWidth: CGFloat = colorSchemeContrast == .increased ? 1.75 : 1.5
        return VStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .strokeBorder(
                        .secondary.opacity(borderOpacity),
                        style: StrokeStyle(lineWidth: borderWidth, dash: [4, 3])
                    )
                    .frame(width: 44, height: 44)
                    .overlay {
                        Image(systemName: "timer")
                            .font(.body.weight(.medium))
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(.secondary)
                    }
                if showsLockBadge {
                    Image(systemName: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(.secondary)
                        .padding(3)
                        .background(
                            Circle()
                                .fill(Color(uiColor: .systemGroupedBackground))
                        )
                        .offset(x: 2, y: 2)
                }
            }
            .accessibilityHidden(true)
            VStack(spacing: 2) {
                Text("Disappearing")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(DetailsQuickActionsGridLayout.labelMinimumScaleFactor)
                Text(compactDuration)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Disappearing messages")
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(.isStaticText)
    }

    private func openGroupInfoEditor() {
        model.prepareProfileDrafts()
        model.showProfileEditor = true
    }

    // MARK: - Shared media

    private var sharedMediaSection: some View {
        GroupSharedMediaSection(
            items: model.sharedMediaItems,
            didLoad: model.didLoadSharedMedia,
            hasMoreAttachments: model.sharedMediaHasMoreAttachments,
            authoritativeLinkCount: model.sharedMediaAuthoritativeLinkCount,
            isLoading: model.isLoadingSharedMedia,
            error: model.sharedMediaError,
            onRetry: {
                Task { await model.loadSharedMedia(using: appState, force: true) }
            },
            onLoadMedia: mediaLoader,
            onOpenGallery: { gallery in
                sharedMediaGallery = gallery
            },
            onSeeAll: { category in
                mediaLibraryCategory = category
            }
        )
        .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
    }

    // MARK: - Settings

    private var settingsSection: some View {
        Section {
            if retentionPresentation.canEdit {
                Button {
                    model.openRetentionEditor()
                } label: {
                    settingsRow(title: "Disappearing messages", systemImage: "timer") {
                        HStack(spacing: 6) {
                            Text(retentionPresentation.durationLabel)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(model.membershipActionInFlight)
            } else {
                LabeledContent {
                    Text(retentionPresentation.durationLabel)
                        .foregroundStyle(.secondary)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Disappearing messages")
                            if let reason = retentionPresentation.readOnlyReason {
                                Text(reason)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let notice = retentionPresentation.timerNotice {
                                Text(notice)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } icon: {
                        Image(systemName: "timer")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isStaticText)
            }

            Button {
                showNotifications = true
            } label: {
                settingsRow(title: "Notifications", systemImage: "bell") {
                    HStack(spacing: 6) {
                        Text(model.notifyModeSummary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .buttonStyle(.plain)

            Button {
                Task { await model.setArchived(!viewModel.group.archived, using: appState) }
            } label: {
                settingsRow(
                    title: viewModel.group.archived ? "Unarchive" : "Archive",
                    systemImage: viewModel.group.archived ? "tray.and.arrow.up" : "archivebox"
                ) {
                    EmptyView()
                }
            }
            .buttonStyle(.plain)
            .disabled(model.membershipActionInFlight)
        } header: {
            Text("Settings")
        } footer: {
            Text("Archiving hides the chat from your main list. It doesn't notify anyone.")
        }
    }

    private func updateRecoveryRoute() {
        guard let accountID = appState.activeAccount?.accountIdHex else {
            if appState.runtimeEvents.groupDetailsRecoveryRoute?.id == recoveryRoute?.id {
                appState.runtimeEvents.groupDetailsRecoveryRoute = nil
            }
            recoveryRoute = nil
            return
        }
        let route = RuntimeEventRouter.GroupRecoveryUpdate(
            accountID: accountID,
            groupID: viewModel.group.groupIdHex
        )
        recoveryRoute = route
        appState.runtimeEvents.groupDetailsRecoveryRoute = route
    }

    private var canOfferSiblingRepair: Bool {
        SiblingChatRecoveryPresentation.canOfferRepair(
            group: viewModel.group,
            account: appState.activeAccount,
            deviceLinksAvailable: appState.deviceLinks.isAvailable
        )
    }

    private var shouldShowSiblingRecoverySection: Bool {
        canOfferSiblingRepair
            || viewModel.recovery.status?.siblingRecovery != nil
            || viewModel.recovery.isSiblingResyncBusy
            || viewModel.recovery.siblingResyncError != nil
    }

    @ViewBuilder
    private var siblingRecoverySection: some View {
        let siblingStatus = viewModel.recovery.status?.siblingRecovery
        let siblingDisplay = siblingStatus.map(SiblingChatRecoveryPresentation.display(for:))
        let rejoinOffers = viewModel.recovery.status?.rejoinInvitations ?? []
        Section {
            if siblingStatus != nil || viewModel.recovery.isSiblingResyncBusy || viewModel.recovery.siblingResyncError != nil {
                SiblingChatRecoveryStatusContent(
                    status: siblingStatus,
                    activeAction: viewModel.recovery.activeSiblingResyncAction,
                    error: viewModel.recovery.siblingResyncError,
                    errorAction: viewModel.recovery.siblingResyncErrorAction
                )
                .padding(.vertical, 2)
            }
            if siblingDisplay?.leadsToGrantConfirmation == true {
                Button {
                    confirmsSiblingGrant = true
                } label: {
                    HStack(spacing: 8) {
                        Label(
                            SiblingChatRecoveryPresentation.confirmActionTitle,
                            systemImage: "checkmark.circle"
                        )
                        if viewModel.recovery.activeSiblingResyncAction == .confirming {
                            Spacer(minLength: 8)
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .disabled(viewModel.recovery.isSiblingResyncBusy)
                Button {
                    Task {
                        _ = await viewModel.recovery.cancelSiblingResync(
                            using: appState,
                            groupID: viewModel.group.groupIdHex
                        )
                    }
                } label: {
                    HStack(spacing: 8) {
                        Label(
                            SiblingChatRecoveryPresentation.cancelActionTitle,
                            systemImage: "xmark.circle"
                        )
                        if viewModel.recovery.activeSiblingResyncAction == .cancelling {
                            Spacer(minLength: 8)
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .disabled(viewModel.recovery.isSiblingResyncBusy)
            }
            if siblingDisplay?.leadsToRejoinConfirmation == true {
                ForEach(rejoinOffers, id: \.welcomeIdHex) { offer in
                    Button {
                        rejoinSelection = GroupRejoinSelection.make(for: offer, using: appState)
                    } label: {
                        Label("Review Rejoin Invitation", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(viewModel.recovery.isBusy)
                }
            }
            if canOfferSiblingRepair, siblingDisplay?.leadsToGrantConfirmation != true {
                Button {
                    confirmsSiblingRepair = true
                } label: {
                    HStack(spacing: 8) {
                        Label(
                            SiblingChatRecoveryPresentation.actionTitle,
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        if viewModel.recovery.isRequestingSiblingResync {
                            Spacer(minLength: 8)
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .disabled(viewModel.recovery.isSiblingResyncBusy)
            }
        } header: {
            Text("Recovery")
        }
    }

    private var shouldShowAccountDevicesReadiness: Bool {
        viewModel.isActiveParticipant
            && !viewModel.isGroupDisbandingOrDisbanded
            && !viewModel.hasPendingInvite
    }

    private func accountDevicesReadinessSection(_ readiness: AccountDevicesReadinessFfi) -> some View {
        AccountDevicesReadinessSection(
            readiness: readiness,
            isDirectMessage: isDirectMessage,
            myAccountIdHex: appState.activeAccount?.accountIdHex,
            isBusy: model.membershipActionInFlight || viewModel.isEnablingAccountDevices,
            resolveName: { appState.displayName(forAccountIdHex: $0) },
            onTurnOn: { model.confirmsEnableAccountDevices = true }
        )
    }

    private func settingsRow(
        title: LocalizedStringKey,
        systemImage: String,
        @ViewBuilder value: () -> some View
    ) -> some View {
        LabeledContent {
            value()
        } label: {
            Label(title, systemImage: systemImage)
        }
        .contentShape(.rect)
    }

    // MARK: - Technical details

    private var relaysSection: some View {
        Section {
            Button {
                showRelays = true
            } label: {
                LabeledContent {
                    HStack(spacing: 6) {
                        Text(GroupRelaysPresentation.summary(for: viewModel.group.relays))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                } label: {
                    Label("Relays", systemImage: "network")
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        } header: {
            Text("Advanced")
        }
    }

    private var technicalDetailsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showTechnicalDetails) {
                copyableDeveloperValueRow(title: "Group ID", value: viewModel.group.groupIdHex)
            } label: {
                Text("Group Details")
            }
        }
    }

    // MARK: - Destructive actions

    @ViewBuilder
    private var encryptionStatusSection: some View {
        let effectiveSuccessorStatus: ReInitSuccessorStatusFfi? =
            viewModel.recovery.reinitSuccessorNotReceived ? .notReceived : viewModel.group.successorStatus
        let isActiveGroup = viewModel.isActiveParticipant
            && !viewModel.isGroupDisbanding
            && !viewModel.isGroupDisbanded
            && !viewModel.isGroupUnrecoverable
            && viewModel.departureStatus != .leaving
        if let status = ChatEncryptionStatus.resolve(
            isReinitialized: viewModel.isGroupReinitialized,
            effectiveSuccessorStatus: effectiveSuccessorStatus,
            isActiveGroup: isActiveGroup,
            mlsState: model.mlsState
        ) {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: status.symbolName)
                        .font(.title3)
                        .foregroundStyle(status.tintColor)
                        .frame(width: 24, alignment: .center)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.title)
                            .font(.subheadline.weight(.semibold))
                        Text(status.subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chatInfo.encryptionStatus")
            }
        }
    }

    @ViewBuilder
    private var groupLifecycleSection: some View {
        switch GroupManagementPresentation.disbandStatus(
            group: viewModel.group,
            state: viewModel.managementState
        ) {
        case .none:
            EmptyView()
        case .pending:
            Section("Group Status") {
                HStack(alignment: .top, spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Ending group…")
                            .font(.body.weight(.medium))
                        Text("Everyone is being removed. Messaging and group changes are disabled while the final update is processed.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .failed(let reason):
            Section("Group Status") {
                Label(
                    GroupManagementPresentation.disbandFailureMessage(reason),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
                Button("Dismiss") {
                    Task { await model.acknowledgeDisbandFailure(using: appState) }
                }
                .disabled(model.membershipActionInFlight)
            }
        case .disbanded:
            Section("Group Status") {
                Label("Group ended", systemImage: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                Text("This group was permanently disbanded. No one can send new messages or make group changes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var destructiveActionsSection: some View {
        Section {
            destructiveActionRows
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let blocker = GroupManagementPresentation.disbandBlockerMessage(
                    state: viewModel.managementState
                ) {
                    Text(blocker)
                    let blockerNames = GroupManagementPresentation.disbandBlockerNames(
                        state: viewModel.managementState,
                        resolveName: { appState.displayName(forAccountIdHex: $0) }
                    )
                    if !blockerNames.isEmpty {
                        Text(L10n.formatted(
                            "Waiting on: %@",
                            ListFormatter.localizedString(byJoining: blockerNames)
                        ))
                    }
                }
                if viewModel.departureStatus == .leaving {
                    Text(
                        BlockedLeavePresentation.isBlocked(viewModel.managementState)
                            ? BlockedLeavePresentation.detail
                            : GroupManagementPresentation.leavingGroupComposerMessage
                    )
                } else if let leaveFooter = GroupManagementPresentation.leaveFooter(
                    state: viewModel.managementState,
                    fallbackIsLastAdmin: viewModel.isLastAdmin,
                    otherMemberCount: viewModel.otherActiveMemberCount
                ), viewModel.isActiveParticipant {
                    Text(leaveFooter)
                } else if viewModel.isGroupDisbanded {
                    Text("Deletes this chat's local history from this device.")
                }
            }
        }
    }

    @ViewBuilder
    private var destructiveActionRows: some View {
        if GroupManagementPresentation.shouldShowEndGroup(
            state: viewModel.managementState
        ) {
            Button(role: .destructive) {
                model.pendingConfirmation = .disband
            } label: {
                Label("End Group", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(
                !viewModel.canEndGroup || model.membershipActionInFlight
            )
        }

        if !isDirectMessage, shouldShowSelfDemoteAction {
            Button(role: .destructive) {
                model.pendingConfirmation = .selfDemote
            } label: {
                Label("Step Down as Admin", systemImage: "star.slash")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!canSelfDemoteAction || model.membershipActionInFlight)
        }

        if !viewModel.isGroupDisbanding {
            if viewModel.departureStatus == .leaving,
               BlockedLeavePresentation.isBlocked(viewModel.managementState) {
                blockedLeaveRows
            } else if viewModel.departureStatus == .leaving {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(GroupManagementPresentation.leavingGroupComposerMessage)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.isActiveParticipant && !canDeleteSoloGroup {
                Button(role: .destructive) {
                    model.pendingConfirmation = .leave
                } label: {
                    Label(
                        isDirectMessage ? L10n.string("Leave Chat") : L10n.string("Leave Group"),
                        systemImage: "rectangle.portrait.and.arrow.right"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(
                    !viewModel.canLeaveGroup || model.membershipActionInFlight
                )
            } else {
                Button(role: .destructive) {
                    model.pendingConfirmation = .deleteLocal
                } label: {
                    Label("Delete Local Copy", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(model.membershipActionInFlight)
            }
        }

    }

    @ViewBuilder
    private var blockedLeaveRows: some View {
        Label(BlockedLeavePresentation.title, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
        if BlockedLeavePresentation.offersCancel(viewModel.managementState) {
            Button {
                Task { await model.cancelBlockedLeave(using: appState) }
            } label: {
                Label(BlockedLeavePresentation.cancelAction, systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .disabled(model.membershipActionInFlight)
        }
    }

    /// The direct peer this screen can offer a block action for, or nil when
    /// the chat is a group or its peer is the active profile itself.
    private var blockablePeer: String? {
        guard isDirectMessage, let peer = viewModel.otherMember,
              BlockedUsersPresentation.canBlock(
                  targetAccountIdHex: peer,
                  activeAccountIdHex: appState.activeAccount?.accountIdHex
              )
        else { return nil }
        return peer
    }

    private var muteStateKey: String {
        "\(appState.activeAccountRef ?? ""):\(appState.isAppSceneActive):\(viewModel.group.groupIdHex)"
    }

    private var blockSubscriptionKey: String {
        "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseRuntimeForForegroundWork)/\(blockablePeer ?? "")/\(blockReload)"
    }

    private var hasGroupImage: Bool {
        guard viewModel.showsAvatars, !viewModel.isHeaderAvatarSuppressedByLockdown else { return false }
        if let header = viewModel.windowHeader {
            return header.avatarAsset?.hasStoredImage == true
        }
        return viewModel.selectedAvatarURL != nil || viewModel.selectedImageHash != nil
    }

    private var shouldShowSelfDemoteAction: Bool {
        isAdmin || viewModel.managementState?.requiresSelfDemoteBeforeLeave == true
    }

    private var canSelfDemoteAction: Bool {
        if GroupManagementPresentation.canSelfDemote(state: viewModel.managementState) { return true }
        return viewModel.managementState == nil && isAdmin && !viewModel.isLastAdmin
    }

    private var canDeleteSoloGroup: Bool {
        GroupManagementPresentation.canDeleteSoloGroup(
            state: viewModel.managementState,
            fallbackIsLastAdmin: viewModel.isLastAdmin,
            isActiveParticipant: viewModel.isActiveParticipant,
            departureStatus: viewModel.departureStatus,
            isDisbanding: viewModel.isGroupDisbanding,
            otherMemberCount: viewModel.otherActiveMemberCount
        )
    }

    private func copyableDeveloperValueRow(title key: String.LocalizationValue, value: String) -> some View {
        let title = L10n.string(key)
        return WNCopyButton(value: value, accessibilityTitle: L10n.formatted("Copy %@", title)) { copied in
            LabeledContent(title) {
                HStack(spacing: 6) {
                    Text(value)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    WNCopyIcon(copied: copied)
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.formatted("Copies %@", title))
    }

    // MARK: - Member actions

    private func profileDestination(npub: String, moderation: ProfileModerationContext?) -> some View {
        ProfileContentView(npub: npub, moderation: moderation, allowsRemoteAvatars: viewModel.showsAvatars, avatarConversation: viewModel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarRole(.editor)
    }

    private struct MemberProfileTarget: Identifiable, Hashable {
        let member: GroupMemberDetailsFfi
        var id: String { member.memberIdHex }
    }

    /// Moderation scope for the contextual profile sheet, built from the
    /// live management state each presentation. Self-demote stays in the
    /// destructive section, not on another member's profile.
    private func moderationContext(for member: GroupMemberDetailsFfi) -> ProfileModerationContext? {
        let actions = memberActions(for: member).filter { $0 != .selfDemote }
        guard !actions.isEmpty else { return nil }
        return ProfileModerationContext(
            actions: actions,
            isAdmin: member.isAdmin,
            isBusy: model.membershipActionInFlight,
            onPromote: { Task { await model.setAdmin(member: member, admin: true, using: appState) } },
            onDemote: { Task { await model.setAdmin(member: member, admin: false, using: appState) } },
            onRemove: { Task { await model.remove(member: member, using: appState) } }
        )
    }

    private func memberActions(for member: GroupMemberDetailsFfi) -> [GroupMemberManagementAction] {
        guard let action = viewModel.managementAction(for: member.memberIdHex) else { return [] }
        return GroupManagementPresentation.memberActions(for: action, state: viewModel.managementState)
    }

    // MARK: - Contact identity helpers

    private var contactAccountIdHex: String? { viewModel.otherMember }

    private var contactNpub: String? {
        viewModel.directMessageCounterpartNpub
            ?? contactAccountIdHex.flatMap { appState.npub(forAccountIdHex: $0) }
    }

    private var contactTitle: String { viewModel.displayTitle }

    private var contactProfileName: String? {
        guard let contactAccountIdHex,
              appState.contactNickname(forAccountIdHex: contactAccountIdHex) != nil else { return nil }
        return appState.knownProfileDisplayName(forAccountIdHex: contactAccountIdHex)
    }

    private var contactNip05: String? {
        contactAccountIdHex.flatMap {
            ContentSanitizer.profileAddress(appState.profile(forAccountIdHex: $0)?.nip05)
        }
    }

    /// A group rename must publish a non-empty sanitized name; an empty value
    /// would silently blank the shared group name (#80), and raw text would
    /// propagate spoofing characters to Marmot/relays (#195).
    static func validatedGroupName(_ draft: String) -> String? {
        ContentSanitizer.groupName(draft)
    }

    /// `nil` means "leave unchanged" to Marmot, while an empty string is the
    /// explicit remove-description sentinel. Keep that distinction at the UI
    /// boundary while still applying the shared peer-text sanitizer.
    static func normalizedGroupDescriptionForUpdate(_ draft: String) -> String {
        ContentSanitizer.multilineText(
            draft,
            maxLength: ContentSanitizer.maxGroupDescriptionLength
        ) ?? ""
    }

}

enum GroupDetailsActionError: Equatable, LocalizedError {
    case noActiveAccount
    case operationInFlight

    var errorDescription: String? {
        switch self {
        case .noActiveAccount:
            L10n.string("No active account is selected.")
        case .operationInFlight:
            L10n.string("Another group update is still in progress.")
        }
    }
}

nonisolated enum ChatEncryptionStatus: Equatable, Sendable {
    case quantumSafe
    case upgradedToQuantumSafe
    case upgrading
    case upgradeNotReceived
    case upgradedPredecessor
    case standard

    /// GroupReInitOriginV1 (`0x8010`). MDK's `is_allowed_reinit_upgrade`
    /// only allows strictly upward ciphersuite upgrades (`0x0001 -> 0x0020`),
    /// so an active post-quantum group carrying `0x8010` is a quantum-safe
    /// upgrade successor rather than a chat created directly on a post-quantum
    /// ciphersuite.
    static let groupReInitComponentID: UInt16 = 0x8010

    static func resolve(
        isReinitialized: Bool,
        effectiveSuccessorStatus: ReInitSuccessorStatusFfi?,
        isActiveGroup: Bool,
        mlsState: AppGroupMlsStateFfi?
    ) -> ChatEncryptionStatus? {
        if isReinitialized {
            switch effectiveSuccessorStatus {
            case .awaiting:
                return .upgrading
            case .notReceived:
                return .upgradeNotReceived
            case .dismissed, nil:
                return .upgradedPredecessor
            }
        }
        guard isActiveGroup, let mlsState else { return nil }
        switch mlsState.encryptionStatus {
        case .postQuantum:
            if mlsState.requiredAppComponents.contains(groupReInitComponentID) {
                return .upgradedToQuantumSafe
            }
            return .quantumSafe
        case .classical:
            return .standard
        case .unavailable:
            return nil
        }
    }

    var symbolName: String {
        switch self {
        case .quantumSafe, .upgradedToQuantumSafe, .upgradedPredecessor: "lock.circle.fill"
        case .upgrading: "arrow.triangle.2.circlepath"
        case .upgradeNotReceived: "exclamationmark.shield.fill"
        case .standard: "lock.circle.dotted"
        }
    }

    var tintColor: Color {
        switch self {
        case .quantumSafe, .upgradedToQuantumSafe, .upgradedPredecessor: QuantumSafePalette.accent
        case .upgrading: .blue
        case .upgradeNotReceived: .orange
        case .standard: .secondary
        }
    }

    var title: String {
        switch self {
        case .quantumSafe, .upgradedToQuantumSafe:
            L10n.string("Quantum-Safe")
        case .upgrading:
            L10n.string("Upgrading to quantum-safe…")
        case .upgradeNotReceived, .upgradedPredecessor:
            L10n.string("Upgraded to quantum-safe encryption")
        case .standard:
            L10n.string("Standard encryption")
        }
    }

    var subtitle: String {
        switch self {
        case .quantumSafe:
            L10n.string("Protected with quantum-safe encryption.")
        case .upgradedToQuantumSafe:
            L10n.string("Upgraded to quantum-safe encryption.")
        case .upgrading:
            L10n.string("Waiting for the updated chat to arrive.")
        case .upgradeNotReceived:
            L10n.string("The updated chat didn’t arrive.")
        case .upgradedPredecessor:
            L10n.string("This chat was replaced by an upgraded chat.")
        case .standard:
            L10n.string("Not yet upgraded to quantum-safe. Upgrades automatically once everyone updates.")
        }
    }
}

/// Owns member search, expansion, and projection-cache state so typing into
/// member search invalidates only this section instead of all of `GroupDetailsView`.
private struct GroupMembersSection: View {
    @Environment(AppState.self) private var appState
    let viewModel: ConversationViewModel
    let model: GroupDetailsViewModel
    let memberCount: Int
    let memberActions: (GroupMemberDetailsFfi) -> [GroupMemberManagementAction]
    let onSelectMember: (GroupMemberDetailsFfi) -> Void

    @State private var memberSearchText = ""
    @State private var membersExpanded = false
    @State private var memberProjectionCache = GroupMemberListProjectionCache()

    var body: some View {
        let details = viewModel.groupMemberDetails
        let projection = memberProjectionCache.projection(
            members: details,
            profileGeneration: appState.profileRefreshGeneration,
            resolveName: { member in
                GroupMemberDetailsPresentation.displayName(for: member, appState: appState)
            }
        )
        let filtered = projection.filtered(query: memberSearchText)
        let isSearching = !memberSearchText.trimmingCharacters(in: .whitespaces).isEmpty
        let visible = GroupMemberOrdering.visible(
            filtered,
            isSearching: isSearching,
            isExpanded: membersExpanded
        )
        return Section {
            if viewModel.canInviteMembers {
                Button {
                    model.showAddMembers = true
                } label: {
                    Label("Add People", systemImage: "person.badge.plus")
                }
                .disabled(model.membershipActionInFlight)
            }

            if details.count > GroupMemberOrdering.previewCount {
                WNSearchField(query: $memberSearchText, prompt: "Search members")
                    .wnInputRow()
            }

            if details.isEmpty {
                ForEach(viewModel.members, id: \.memberIdHex) { member in
                    GroupMemberRow(
                        member: member,
                        isAdmin: viewModel.isAdmin(member),
                        conversation: viewModel
                    )
                }
            } else if filtered.isEmpty {
                Text("No members match your search.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visible, id: \.memberIdHex) { member in
                    if member.isSelf {
                        // Your own row is informational; your controls live in
                        // the destructive section and Settings.
                        GroupMemberDetailsRow(
                            member: member,
                            conversation: viewModel
                        )
                    } else {
                        Button {
                            onSelectMember(member)
                        } label: {
                            GroupMemberDetailsRow(
                                member: member,
                                conversation: viewModel
                            )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            swipeActions(for: member)
                        }
                    }
                }
                if !isSearching, !membersExpanded, filtered.count > GroupMemberOrdering.previewCount {
                    Button {
                        membersExpanded = true
                    } label: {
                        Text(L10n.plural("See all %lld members", Int64(filtered.count)))
                    }
                }
            }
        } header: {
            Text(L10n.plural("%lld members", Int64(memberCount)))
        } footer: {
            if !viewModel.canInviteMembers {
                Text("Only admins can add or manage members.")
            }
        }
    }

    @ViewBuilder
    private func swipeActions(for member: GroupMemberDetailsFfi) -> some View {
        let actions = memberActions(member)
        if actions.contains(.remove) {
            Button {
                model.pendingConfirmation = .remove(member)
            } label: {
                Label("Remove", systemImage: "person.crop.circle.badge.minus")
            }
            .tint(.red)
        }
        if actions.contains(.demote) {
            Button {
                Task { await model.setAdmin(member: member, admin: false, using: appState) }
            } label: {
                Label("Remove Admin", systemImage: "star.slash")
            }
            .tint(.orange)
        }
        if actions.contains(.promote) {
            Button {
                Task { await model.setAdmin(member: member, admin: true, using: appState) }
            } label: {
                Label("Make Admin", systemImage: "star")
            }
            .tint(.orange)
        }
    }
}
