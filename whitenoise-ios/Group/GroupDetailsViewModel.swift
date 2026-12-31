import SwiftUI
import MarmotKit

/// Screen store for `GroupDetailsView` (a conversation sub-view): owns the local
/// UI/action state and the group-management + transcript-export + debug-refresh
/// orchestration, so the view is pure rendering. The domain data still comes from
/// the `ConversationViewModel`, which this holds (bound at the top of the view's
/// body, alongside the `onGroupChanged` callback); `AppState` is passed into the
/// methods, and `leave` also takes the view's `dismiss`. The tested
/// `validatedGroupName` static stays on the view; `rename` calls it.
@MainActor
@Observable
final class GroupDetailsViewModel {
    var showAddMembers = false
    var showProfileEditor = false
    var showRetentionEditor = false
    var renameDraft = ""
    var descriptionDraft = ""
    var imageEdit: GroupImageEdit = .unchanged
    var actionError: String?
    var mlsState: AppGroupMlsStateFfi?
    var pushDebugInfo: GroupPushDebugInfoFfi?
    var pushDebugError: String?
    var maintenanceStatus: GroupMaintenanceStatusFfi?
    var maintenanceStatusError: String?
    var pendingConfirmation: GroupDetailsConfirmation?
    var confirmsEnableAccountDevices = false
    /// Asks before acknowledging MDK's advisory refusals of a group change.
    @ObservationIgnored let advisoryPrompter = GroupChangeAdvisoryPrompter()
    var membershipActionInFlight = false
    private var localResetCompleted = false
    var isExportingTranscript = false
    var transcriptExportURL: URL?
    var showTranscriptShareSheet = false
    var transcriptExportError: String?
    var isCopyingMemberList = false
    var memberListCopyError: String?
    private var sharedMediaVersion: AttachmentHistoryVersion?
    var sharedMediaItems: [GroupSharedMediaItem] = []
    private(set) var sharedMediaHasMoreAttachments = false
    private(set) var sharedMediaAuthoritativeLinkCount: Int?
    var isLoadingSharedMedia = false
    var sharedMediaError: String?
    @ObservationIgnored private var sharedMediaLoadGeneration = 0
    @ObservationIgnored private var sharedMediaLoadTask: Task<Void, Never>?
    var notifyMode: ChatNotifyMode = .all
    var isMuteStateLoaded = false
    var notifyModeError: String?
    var muteExpiresAt: Date?
    /// Device-wide `MutedChatMentionsStore` preference, read with the mute
    /// state so the Notifications footer can say whether mentions still notify.
    var mentionsBreakThroughMute = MutedChatMentionsStore.mentionsBreakThroughMute()
    var isMuted: Bool { notifyMode == .nothing }
    var notifyModeSummary: String {
        guard isMuteStateLoaded else { return L10n.string("Unavailable") }
        switch notifyMode {
        case .all: return L10n.string("On")
        case .mentionsOnly: return L10n.string("Mentions")
        case .nothing: return L10n.string("Muted")
        }
    }
    private(set) var sharedGroups: [SharedGroupsProjection.SharedGroup] = []
    private(set) var addableGroups: [SharedGroupsProjection.SharedGroup] = []
    private(set) var groupsLoadState = SharedGroupsLoadState()
    private let recipientDirectory = RecipientDirectory()
    var isLoadingSharedGroups: Bool { recipientDirectory.isLoading }
    var sharedGroupsLoadError: String? { recipientDirectory.loadError }
    private(set) var didLoadSharedMedia = false
    private var pendingLegacyAvatarClearAfterImageMutation = false

    // Bound by the view at the top of `body` (both @ObservationIgnored, so the
    // assignment never triggers a re-render). `conversation` is therefore set
    // before any method runs.
    @ObservationIgnored var conversation: ConversationViewModel?
    @ObservationIgnored var onGroupChanged: (AppGroupRecordFfi) -> Void = { _ in }
    @ObservationIgnored var onGroupLeft: (String) -> Void = { _ in }
    @ObservationIgnored var onGroupDeleted: (String) -> Void = { _ in }
    @ObservationIgnored private let marmotCalls: GroupDetailsMarmotCalls

    init(marmotCalls: GroupDetailsMarmotCalls = .marmot) {
        self.marmotCalls = marmotCalls
    }

    isolated deinit {
        cleanupTranscriptExportFile()
    }

    func invite(_ submission: GroupInviteSubmission, using appState: AppState) async throws {
        guard let conversation, let accountRef = appState.activeAccountRef else { throw GroupDetailsActionError.noActiveAccount }
        // Throwing keeps the caller from treating a skipped invite as success
        // (the sheet would dismiss and drop the staged selection).
        guard !membershipActionInFlight else { throw GroupDetailsActionError.operationInFlight }
        guard conversation.canInviteMembers else {
            let error = MarmotKitError.NotGroupAdmin(groupIdHex: conversation.group.groupIdHex)
            handleActionError(error, title: L10n.string("Invite failed"), using: appState)
            throw error
        }
        membershipActionInFlight = true
        defer {
            membershipActionInFlight = false
            reconcileInviteAccess()
        }
        do {
            appState.present(.warning(L10n.string("Inviting members…"), message: L10n.string("Publishing group update.")))
            let result = try await performGroupChange(accountRef: accountRef, isInvite: true, using: appState) {
                guard conversation.canInviteMembers else {
                    throw MarmotKitError.NotGroupAdmin(groupIdHex: conversation.group.groupIdHex)
                }
                return try await self.marmotCalls.inviteMembers(
                    appState,
                    accountRef,
                    conversation.group.groupIdHex,
                    submission.memberRefs,
                    submission.initialAdminRefs
                )
            }
            conversation.applyGroupMutation(result)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            // No summary: nobody requested was available and nothing was committed.
            let summary = try result.invite.requireSummary()
            let skipped = GroupMemberOutcomePresentation.skipped(result.invite.memberOutcomes)
            if let notice = GroupMemberOutcomePresentation.notice(
                for: skipped, knownName: { appState.knownDisplayName(forAccountIdHex: $0) }
            ) {
                Haptics.warning()
                appState.present(.warning(notice.title, message: notice.message))
            } else {
                Haptics.success()
                appState.present(.success(
                    L10n.plural("Invited %lld members", Int64(submission.memberRefs.count)),
                    message: publishMessage(for: summary)
                ))
            }
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Invite failed"), using: appState)
            // The sheet stays open on this error, so it must name who failed too.
            throw (error as? GroupMembersUnavailableError)?.naming { appState.knownDisplayName(forAccountIdHex: $0) }
                ?? error
        }
    }

    /// Dismisses the add-members sheet if the viewer loses invite permission
    /// while browsing or reviewing invitees.
    func reconcileInviteAccess() {
        if conversation?.canInviteMembers != true, !membershipActionInFlight {
            showAddMembers = false
        }
    }

    func remove(member: GroupMemberDetailsFfi, using appState: AppState) async {
        pendingConfirmation = nil
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        do {
            appState.present(.warning(L10n.string("Removing member…"), message: L10n.string("Publishing group update.")))
            let result = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                try await client.removeMembersDetailed(
                    accountRef: accountRef,
                    groupIdHex: conversation.group.groupIdHex,
                    memberRefs: [member.memberIdHex]
                )
            }
            conversation.applyGroupMutation(result)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.success()
            appState.present(.warning(L10n.string("Member removed"), message: publishMessage(for: result.summary)))
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Couldn't remove member"), using: appState)
        }
    }

    func setAdmin(member: GroupMemberDetailsFfi, admin: Bool, using appState: AppState) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        conversation.applyOptimisticAdminStatus(memberIdHex: member.memberIdHex, isAdmin: admin)
        appState.present(.warning(
            admin ? L10n.string("Making admin…") : L10n.string("Removing admin…"),
            message: L10n.string("Publishing group update.")
        ))
        do {
            let result = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                if admin {
                    try await client.promoteAdminDetailed(
                        accountRef: accountRef,
                        groupIdHex: conversation.group.groupIdHex,
                        memberRef: member.memberIdHex
                    )
                } else {
                    try await client.demoteAdminDetailed(
                        accountRef: accountRef,
                        groupIdHex: conversation.group.groupIdHex,
                        memberRef: member.memberIdHex
                    )
                }
            }
            conversation.applyGroupMutation(result)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.success()
            appState.present(
                admin
                    ? .success(L10n.string("Made admin"), message: publishMessage(for: result.summary))
                    : .warning(L10n.string("Admin removed"), message: publishMessage(for: result.summary))
            )
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Couldn't change admin"), using: appState)
        }
    }

    func selfDemote(using appState: AppState) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        if let myAccountId = conversation.managementState?.myAccountIdHex {
            conversation.applyOptimisticAdminStatus(memberIdHex: myAccountId, isAdmin: false)
        }
        appState.present(.warning(L10n.string("Stepping down…"), message: L10n.string("Publishing group update.")))
        do {
            let result = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                try await client.selfDemoteAdminDetailed(
                    accountRef: accountRef,
                    groupIdHex: conversation.group.groupIdHex
                )
            }
            conversation.applyGroupMutation(result)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.success()
            appState.present(.warning(L10n.string("You stepped down as admin"), message: publishMessage(for: result.summary)))
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Couldn't step down"), using: appState)
        }
    }

    func prepareProfileDrafts() {
        guard let conversation else { return }
        renameDraft = ContentSanitizer.groupName(conversation.group.name) ?? ""
        descriptionDraft = GroupDetailsView.normalizedGroupDescriptionForUpdate(
            conversation.group.description
        )
        imageEdit = .unchanged
    }

    var canSaveGroupInfo: Bool {
        guard let conversation, !membershipActionInFlight else { return false }
        let textChanged = groupInfoTextChanged(from: conversation.group)
        if textChanged, GroupDetailsView.validatedGroupName(renameDraft) == nil { return false }
        return textChanged || imageEdit != .unchanged
    }

    private func groupInfoTextChanged(from group: AppGroupRecordFfi) -> Bool {
        (GroupDetailsView.validatedGroupName(renameDraft) ?? "") != (ContentSanitizer.groupName(group.name) ?? "")
            || GroupDetailsView.normalizedGroupDescriptionForUpdate(descriptionDraft)
                != GroupDetailsView.normalizedGroupDescriptionForUpdate(group.description)
    }

    func saveGroupInfo(
        using appState: AppState,
        onProgress: (GroupImageProgressPhase?) -> Void = { _ in }
    ) async -> Bool {
        guard let conversation else { return false }
        let publishesText = groupInfoTextChanged(from: conversation.group)
        if publishesText {
            guard await updateProfile(using: appState) else { return false }
        }
        let draft: GroupImageUploadDraft?
        switch imageEdit {
        case .unchanged: return true
        case .replaced(let replacement): draft = replacement
        case .removed: draft = nil
        }
        do {
            try await updateGroupImage(draft: draft, using: appState, onProgress: onProgress)
            imageEdit = .unchanged
            return true
        } catch {
            if publishesText, let actionError {
                self.actionError = L10n.formatted("Name and description saved. %@", actionError)
            }
            return false
        }
    }

    @discardableResult
    func updateProfile(using appState: AppState) async -> Bool {
        guard let conversation, let accountRef = appState.activeAccountRef,
              let name = GroupDetailsView.validatedGroupName(renameDraft) else { return false }
        let description = GroupDetailsView.normalizedGroupDescriptionForUpdate(descriptionDraft)
        let currentName = ContentSanitizer.groupName(conversation.group.name) ?? ""
        let currentDescription = GroupDetailsView.normalizedGroupDescriptionForUpdate(
            conversation.group.description
        )
        guard name != currentName || description != currentDescription else { return true }
        guard !membershipActionInFlight else { return false }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        do {
            appState.present(.warning(L10n.string("Updating group info…"), message: L10n.string("Publishing group update.")))
            let summary = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                try await self.marmotCalls.updateGroupProfile(
                    client, accountRef, conversation.group.groupIdHex, name, description
                )
            }
            await refreshGroupManagementAndNotify()
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.success()
            appState.present(.success(L10n.string("Group info updated"), message: publishMessage(for: summary)))
            return true
        } catch {
            guard !(error is CancellationError) else { return false }
            await refreshAfterFailedMutation(using: appState)
            actionError = UserFacingError.message(for: error)
            guard !(error is GroupChangeAdvisoryDeclined) else { return false }
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't update group info"), error: error))
            return false
        }
    }

    func refreshSharedMediaVersion(using appState: AppState) async {
        guard !isLoadingSharedMedia, !localResetCompleted, let conversation,
              let previous = sharedMediaVersion, let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else { return }
        do {
            let current = try await client.marmot.attachmentHistoryVersion(accountRef: account,
                groupIdHex: conversation.group.groupIdHex)
            guard !Task.isCancelled, appState.activeAccountRef == account, appState.client === client else { return }
            if current.changeSince(previous: previous) != .unchanged {
                sharedMediaItems = []
                sharedMediaHasMoreAttachments = false
                sharedMediaAuthoritativeLinkCount = nil
                await loadSharedMedia(using: appState, force: true)
            }
        } catch { /* Explicit refresh exposes failures. */ }
    }

    func loadSharedMedia(using appState: AppState, force: Bool = false) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard !membershipActionInFlight, !localResetCompleted,
              force || (!isLoadingSharedMedia && !didLoadSharedMedia) else { return }
        sharedMediaLoadGeneration &+= 1
        let generation = sharedMediaLoadGeneration
        isLoadingSharedMedia = true
        sharedMediaError = nil
        defer {
            if sharedMediaLoadGeneration == generation {
                isLoadingSharedMedia = false
            }
        }

        let capturedRuntimeGeneration = appState.runtimeGeneration
        var capturedClient: MarmotClient?
        do {
            let client = try appState.currentMarmotClient()
            capturedClient = client
            let preview = try await marmotCalls.sharedMedia(client, accountRef, conversation.group.groupIdHex)
            try Task.checkCancellation()
            guard sharedMediaLoadGeneration == generation,
                  appState.runtimeGeneration == capturedRuntimeGeneration,
                  appState.activeAccountRef == accountRef, appState.client === client,
                  !localResetCompleted, !conversation.isLocallyReset else { return }
            sharedMediaVersion = preview.version
            sharedMediaItems = preview.items
            sharedMediaHasMoreAttachments = preview.hasMoreAttachments
            sharedMediaAuthoritativeLinkCount = preview.authoritativeLinkCount
            didLoadSharedMedia = true
        } catch is CancellationError {
            return
        } catch {
            guard sharedMediaLoadGeneration == generation,
                  appState.runtimeGeneration == capturedRuntimeGeneration,
                  appState.activeAccountRef == accountRef,
                  capturedClient == nil || appState.client === capturedClient else { return }
            sharedMediaError = L10n.string("Couldn't load shared media.")
        }
    }

    func observeProjectionUpdate(_ update: RuntimeProjectionUpdateFfi, using appState: AppState) {
        guard let conversation,
              GroupSharedMediaPresentation.invalidatesLinkSummary(
                update,
                accountIdHex: appState.activeAccount?.accountIdHex,
                accountRef: appState.activeAccountRef,
                groupIdHex: conversation.group.groupIdHex
              ) else { return }
        invalidateLinkSummary(using: appState)
    }

    func invalidateLinkSummary(using appState: AppState) {
        guard !localResetCompleted, let conversation, !conversation.isLocallyReset,
              appState.activeAccountRef != nil else { return }
        let shouldReload = isLoadingSharedMedia || (
            didLoadSharedMedia && GroupSharedMediaPresentation.needsLinkScan(
                items: sharedMediaItems,
                hasMoreAttachments: sharedMediaHasMoreAttachments
            )
        )
        guard shouldReload else { return }
        sharedMediaLoadTask?.cancel()
        sharedMediaLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadSharedMedia(using: appState, force: true)
        }
    }

    func cancelSharedMediaLoad() {
        sharedMediaLoadTask?.cancel()
        sharedMediaLoadTask = nil
    }

    func updateGroupImage(
        draft: GroupImageUploadDraft?,
        using appState: AppState,
        onProgress: (GroupImageProgressPhase?) -> Void = { _ in }
    ) async throws {
        guard let conversation, let accountRef = appState.activeAccountRef else { throw GroupDetailsActionError.noActiveAccount }
        guard !membershipActionInFlight else { throw GroupDetailsActionError.operationInFlight }
        let replacingImageHashHex = conversation.group.imageHashHex
        membershipActionInFlight = true
        onProgress(.updating)
        defer { membershipActionInFlight = false }

        do {
            var summary: SendSummaryFfi?
            var publishedEncryptedImage = false
            if let draft {
                if !pendingLegacyAvatarClearAfterImageMutation {
                    summary = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                        try await self.marmotCalls.updateGroupImage(
                            client, accountRef, conversation.group.groupIdHex, draft.data, draft.mediaType
                        )
                    }
                    publishedEncryptedImage = true
                }
            } else if conversation.group.imageHashHex != nil,
                      !pendingLegacyAvatarClearAfterImageMutation {
                summary = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                    try await self.marmotCalls.clearGroupImage(client, accountRef, conversation.group.groupIdHex)
                }
            }

            onProgress(.finishing)

            // URL avatars win over encrypted Blossom images in Marmot's
            // projection. Clear a legacy URL only after the replacement
            // upload succeeds, so a partial migration keeps the old image.
            if conversation.group.avatarUrl != nil {
                pendingLegacyAvatarClearAfterImageMutation = true
                summary = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                    try await self.marmotCalls.updateGroupAvatarUrl(client, accountRef, conversation.group.groupIdHex, nil)
                }
                pendingLegacyAvatarClearAfterImageMutation = false
            } else if pendingLegacyAvatarClearAfterImageMutation {
                pendingLegacyAvatarClearAfterImageMutation = false
            }

            if let summary {
                if let draft {
                    GroupAvatarImageLoader.seed(
                        data: draft.data,
                        accountRef: accountRef,
                        groupIdHex: conversation.group.groupIdHex,
                        replacingImageHashHex: publishedEncryptedImage ? replacingImageHashHex : nil
                    )
                }
                await refreshGroupManagementAndNotify()
                await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
                Haptics.success()
                onProgress(nil)
                appState.present(.success(
                    draft == nil ? L10n.string("Group image removed") : L10n.string("Group image updated"),
                    message: publishMessage(for: summary)
                ))
            } else {
                onProgress(nil)
            }
        } catch {
            onProgress(.finishing)
            onProgress(nil)
            guard !(error is CancellationError) else { throw error }
            await refreshAfterFailedMutation(using: appState)
            actionError = UserFacingError.message(for: error)
            if !(error is GroupChangeAdvisoryDeclined) {
                Haptics.error()
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't update group image"), error: error))
            }
            throw error
        }
    }

    var retentionPresentation: GroupRetentionControlPresentation {
        guard let conversation else {
            return GroupRetentionControlPresentation.resolve(
                canEditGroup: false,
                isActiveParticipant: false,
                isGroupDisbandingOrDisbanded: false,
                isGroupUnrecoverable: false,
                membershipActionInFlight: membershipActionInFlight,
                disappearingMessageSecs: 0
            )
        }
        return GroupRetentionControlPresentation.resolve(
            canEditGroup: conversation.canEditGroup,
            isActiveParticipant: conversation.isActiveParticipant,
            isGroupDisbandingOrDisbanded: conversation.isGroupDisbandingOrDisbanded,
            isGroupUnrecoverable: conversation.isGroupUnrecoverable,
            membershipActionInFlight: membershipActionInFlight,
            disappearingMessageSecs: conversation.group.disappearingMessageSecs
        )
    }

    var canEditRetention: Bool {
        retentionPresentation.canEdit
    }

    /// Opens the disappearing-messages editor only when the user currently has
    /// edit permission and no other group mutation is in flight.
    @discardableResult
    func openRetentionEditor() -> Bool {
        guard canEditRetention, !membershipActionInFlight else { return false }
        showRetentionEditor = true
        return true
    }

    /// Dismisses an open disappearing-messages editor if the user lost edit
    /// permission (demotion or group disbanding).
    func reconcileRetentionEditorAccess() {
        if !canEditRetention {
            showRetentionEditor = false
        }
    }

    /// Publishes a new disappearing-messages retention. The engine prunes
    /// retroactively on enable/shorten, so the timeline window is reloaded
    /// after the group state refresh to evict any locally pruned rows.
    @discardableResult
    func updateRetention(seconds: UInt64, using appState: AppState) async -> Bool {
        guard let conversation, let accountRef = appState.activeAccountRef else { return false }
        guard canEditRetention else {
            showRetentionEditor = false
            return false
        }
        guard seconds != conversation.group.disappearingMessageSecs else { return true }
        guard !membershipActionInFlight else { return false }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        do {
            appState.present(.warning(
                L10n.string("Updating disappearing messages…"),
                message: L10n.string("Publishing group update.")
            ))
            let groupIdHex = conversation.group.groupIdHex
            let summary = try await performGroupChange(accountRef: accountRef, using: appState) {
                try await self.marmotCalls.updateMessageRetention(
                    appState,
                    accountRef,
                    groupIdHex,
                    seconds
                )
            }
            await refreshGroupManagementAndNotify()
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            await conversation.refreshTimelineWindowAfterLocalPrune()
            invalidateLinkSummary(using: appState)
            Haptics.success()
            appState.present(.success(
                L10n.string("Disappearing messages updated"),
                message: publishMessage(for: summary)
            ))
            return true
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Couldn't update disappearing messages"), using: appState)
            return false
        }
    }

    func enableAccountDevices(using appState: AppState) async {
        guard let conversation, !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        let errorMessage = await conversation.enableAccountDevices(
            prompter: advisoryPrompter,
            onGroupChanged: onGroupChanged
        )
        if let errorMessage {
            actionError = errorMessage
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
        } else {
            actionError = nil
        }
    }

    /// Load the shared and addable groups for this direct peer. The profile
    /// group row excludes direct chats from its presentation.
    func loadSharedGroups(using appState: AppState, force: Bool = false) async {
        guard let conversation, conversation.groupDisplay.isDirectMessage,
              let otherMember = conversation.otherMember
        else {
            groupsLoadState = SharedGroupsLoadState()
            sharedGroups = []
            addableGroups = []
            return
        }
        let accountRef = appState.activeAccountRef
        if groupsLoadState.prepare(accountRef: accountRef, peerAccountIdHex: otherMember) {
            sharedGroups = []
            addableGroups = []
        }
        let runtimeGeneration = appState.runtimeGeneration
        let groupIdHex = conversation.group.groupIdHex
        await recipientDirectory.load(
            using: appState,
            force: force,
            includeAdminMetadata: true
        )
        guard !Task.isCancelled,
              appState.activeAccountRef == accountRef,
              appState.runtimeGeneration == runtimeGeneration,
              self.conversation?.group.groupIdHex == groupIdHex,
              self.conversation?.otherMember == otherMember
        else { return }
        guard recipientDirectory.loadError == nil else { return }
        groupsLoadState.complete(accountRef: accountRef, peerAccountIdHex: otherMember)
        sharedGroups = SharedGroupsProjection.sharedGroups(
            snapshots: recipientDirectory.snapshots,
            targetAccountIdHex: otherMember,
            myAccountIdHex: appState.activeAccount?.accountIdHex
        )
        addableGroups = SharedGroupsProjection.addableGroups(
            snapshots: recipientDirectory.snapshots,
            targetAccountIdHex: otherMember,
            myAccountIdHex: appState.activeAccount?.accountIdHex
        )
    }

    func loadMuteState(using appState: AppState) {
        guard let conversation, let accountIdHex = appState.activeAccount?.accountIdHex else { return }
        mentionsBreakThroughMute = MutedChatMentionsStore.mentionsBreakThroughMute()
        loadMuteState(
            accountIdHex: accountIdHex, groupIdHex: conversation.group.groupIdHex,
            snapshot: ChatMuteStore.notifyModeSnapshot()
        )
    }

    func loadMuteState(
        accountIdHex: String, groupIdHex: String, snapshot: ChatMuteStore.NotifyModeSnapshot?, now: Date = .now
    ) {
        guard let snapshot else {
            isMuteStateLoaded = false
            muteExpiresAt = nil
            notifyModeError = L10n.string("Couldn't load notification settings")
            return
        }
        notifyMode = ChatMuteStore.notifyMode(accountIdHex: accountIdHex, groupIdHex: groupIdHex, in: snapshot, now: now)
        muteExpiresAt = ChatMuteStore.muteExpiry(accountIdHex: accountIdHex, groupIdHex: groupIdHex, in: snapshot, now: now)
        isMuteStateLoaded = true
        notifyModeError = nil
    }

    @discardableResult
    func setNotifyMode(_ mode: ChatNotifyMode, using appState: AppState) -> Bool {
        guard let conversation, let accountIdHex = appState.activeAccount?.accountIdHex else { return false }
        guard let defaults = ChatMuteStore.defaults else {
            notifyModeError = L10n.string("Couldn't update notifications")
            appState.present(.error(L10n.string("Couldn't update notifications")))
            Haptics.error()
            return false
        }
        ChatMuteStore.setNotifyMode(
            mode, accountIdHex: accountIdHex, groupIdHex: conversation.group.groupIdHex, defaults: defaults
        )
        loadMuteState(using: appState)
        Haptics.success()
        return true
    }

    func setMuted(_ muted: Bool, using appState: AppState) {
        guard setNotifyMode(muted ? .nothing : .all, using: appState) else { return }
        guard let conversation,
              appState.activeAccountRef != nil
        else { return }
        let isDirectMessage = conversation.groupDisplay.isDirectMessage
        let mutedTitle = isDirectMessage ? L10n.string("Chat muted") : L10n.string("Group muted")
        let unmutedTitle = isDirectMessage ? L10n.string("Chat unmuted") : L10n.string("Group unmuted")
        appState.present(muted ? .warning(mutedTitle) : .success(unmutedTitle))
    }

    func setArchived(_ archived: Bool, using appState: AppState) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        do {
            let record = try await marmotCalls.setGroupArchived(appState, accountRef, conversation.group.groupIdHex, archived)
            conversation.applyGroupRecord(record)
            onGroupChanged(record)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.success()
            appState.present(archived ? .warning(L10n.string("Group archived")) : .success(L10n.string("Group unarchived")))
        } catch {
            Haptics.error()
            actionError = UserFacingError.message(for: error)
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't update archive"), error: error))
        }
    }

    func leave(using appState: AppState, dismiss: () -> Void) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard GroupManagementPresentation.canLeave(
            state: conversation.managementState,
            fallbackIsLastAdmin: conversation.isLastAdmin
        ) else {
            actionError = GroupManagementPresentation.leaveFooter(
                state: conversation.managementState,
                fallbackIsLastAdmin: conversation.isLastAdmin,
                otherMemberCount: conversation.otherActiveMemberCount
            )
            return
        }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        do {
            let groupIdHex = conversation.group.groupIdHex
            if GroupManagementPresentation.shouldSelfDemoteBeforeLeave(state: conversation.managementState) {
                if let myAccountId = conversation.managementState?.myAccountIdHex {
                    conversation.applyOptimisticAdminStatus(memberIdHex: myAccountId, isAdmin: false)
                }
                appState.present(.warning(L10n.string("Stepping down before leaving…"), message: L10n.string("Publishing group update.")))
                let result = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                    try await client.selfDemoteAdminDetailed(
                        accountRef: accountRef,
                        groupIdHex: conversation.group.groupIdHex
                    )
                }
                conversation.applyGroupMutation(result)
                await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            }
            // A consented step-down may have run on a runtime that replaced an earlier one.
            guard appState.activeAccountRef == accountRef else { return }
            let client = try appState.currentMarmotClient()
            appState.present(.warning(L10n.string("Leaving group…"), message: L10n.string("Publishing group update.")))
            _ = try await marmotCalls.leaveGroup(client, accountRef, groupIdHex)
            appState.attachmentPolicyBridge.refreshContactsIfChanged()
            conversation.markSelfLeft()
            onGroupChanged(conversation.group)
            Haptics.warning()
            appState.present(.warning(L10n.string("You left the group")))
            dismiss()
            onGroupLeft(groupIdHex)
        } catch {
            await refreshAfterFailedMutation(using: appState)
            if conversation.leaveRequestPending || isLeaveAlreadyRequested(error) {
                conversation.markLeaveRequested()
                onGroupChanged(conversation.group)
                Haptics.warning()
                appState.present(.warning(L10n.string("Leaving group…")))
                dismiss()
                onGroupLeft(conversation.group.groupIdHex)
                return
            }
            handleActionError(error, title: L10n.string("Couldn't leave group"), using: appState)
        }
    }

    /// Cancels a leave MDK blocked because this account is the last admin.
    /// Local to this device: nothing is published, so no advisory retry.
    func cancelBlockedLeave(using appState: AppState) async {
        guard let conversation, let accountRef = appState.activeAccountRef,
              BlockedLeavePresentation.offersCancel(conversation.managementState),
              !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }
        let groupIdHex = conversation.group.groupIdHex
        let outcome = await BlockedLeaveCancellation.perform(
            cancelLeave: {
                let client = try appState.currentMarmotClient()
                try await marmotCalls.cancelLeave(client, accountRef, groupIdHex)
            },
            refresh: { await refreshGroupManagementAndNotify() }
        )
        guard appState.activeAccountRef == accountRef else { return }
        switch outcome {
        case .rejoined:
            actionError = nil
            Haptics.success()
        case .noLongerBlocked, .failed:
            Haptics.error()
        case .cancelled:
            break
        }
        if let toast = BlockedLeaveCancellation.toast(for: outcome) {
            appState.present(toast)
        }
    }

    func endGroup(using appState: AppState) async {
        pendingConfirmation = nil
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        guard conversation.canEndGroup else {
            actionError = GroupManagementPresentation.disbandBlockerMessage(
                state: conversation.managementState
            ) ?? L10n.string("This group can't be ended right now.")
            return
        }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }

        let groupIdHex = conversation.group.groupIdHex
        do {
            var state = conversation.managementState
            if state?.canEnableDisbanding == true {
                appState.present(.warning(
                    L10n.string("Preparing to end group…"),
                    message: L10n.string("Publishing group update.")
                ))
                let result = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                    try await self.marmotCalls.enableGroupDisbanding(client, accountRef, groupIdHex)
                }
                conversation.applyGroupMutation(result)
                state = result.managementState
                onGroupChanged(conversation.group)
            }

            guard state?.canDisband == true else {
                actionError = GroupManagementPresentation.disbandBlockerMessage(state: state)
                    ?? L10n.string("This group can't be ended right now.")
                return
            }

            appState.present(.warning(
                L10n.string("Ending group…"),
                message: L10n.string("Removing everyone and publishing the final group update.")
            ))
            let request = try await performGroupChange(accountRef: accountRef, using: appState) { client in
                try await self.marmotCalls.disbandGroup(client, accountRef, groupIdHex)
            }
            conversation.markDisbandRequested(request)
            onGroupChanged(conversation.group)
            await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            Haptics.warning()
            appState.present(.warning(
                L10n.string("Ending group…"),
                message: L10n.string("Messaging is disabled while the request is processed.")
            ))
        } catch {
            await refreshAfterFailedMutation(using: appState)
            handleActionError(error, title: L10n.string("Couldn't end group"), using: appState)
        }
    }

    func acknowledgeDisbandFailure(using appState: AppState) async {
        guard let conversation, let accountRef = appState.activeAccountRef,
              case .some(.failed(_, _)) =
                conversation.group.disbandRequest ?? conversation.managementState?.disbandRequest
        else { return }
        guard !membershipActionInFlight else { return }
        membershipActionInFlight = true
        defer { membershipActionInFlight = false }

        do {
            let acknowledged = try await marmotCalls.acknowledgeDisbandFailure(
                appState, accountRef, conversation.group.groupIdHex
            )
            if acknowledged {
                conversation.clearDisbandFailure()
                onGroupChanged(conversation.group)
            }
            await refreshGroupManagementAndNotify()
        } catch {
            handleActionError(
                error,
                title: L10n.string("Couldn't dismiss group status"),
                using: appState
            )
        }
    }

    func resetLocal(using appState: AppState, dismiss: () -> Void) async {
        guard appState.developerMode, !membershipActionInFlight, !localResetCompleted,
              let conversation, let accountRef = appState.activeAccountRef else { return }
        membershipActionInFlight = true
        actionError = nil
        defer { membershipActionInFlight = false }
        let groupId = conversation.group.groupIdHex
        let accountIdHex = appState.accounts.first(where: { $0.label == accountRef })?.accountIdHex
        let runtimeGeneration = appState.runtimeGeneration
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            await conversation.prepareForLocalGroupReset()
            await appState.conversationDraftStore.pauseForGroupReset(accountRef: accountRef, groupIdHex: groupId)
            _ = try await marmotCalls.forgetGroupLocal(lease.client, accountRef, groupId)
            await appState.notifications.removeNotifications(
                forGroupIdHex: groupId,
                accountRef: accountRef,
                accountIdHex: accountIdHex
            )
            localResetCompleted = true
            clearVisibleDebugState()
            appState.conversationDraftStore.finishGroupReset(accountRef: accountRef, groupIdHex: groupId, succeeded: true)
            sharedMediaLoadGeneration &+= 1
            cancelSharedMediaLoad()
            sharedMediaVersion = nil
            sharedMediaItems = []
            sharedMediaHasMoreAttachments = false
            sharedMediaAuthoritativeLinkCount = nil
            didLoadSharedMedia = false
            cleanupTranscriptExportFile()
            let cacheCleared = await marmotCalls.clearResetMedia()
            guard appState.activeAccountRef == accountRef, appState.runtimeGeneration == runtimeGeneration else { return }
            Haptics.warning()
            dismiss()
            onGroupDeleted(groupId)
            if !cacheCleared {
                appState.present(.warning(L10n.string("Group reset"), message: L10n.string("The group was reset, but some downloaded media could not be cleared.")))
            }
        } catch {
            appState.conversationDraftStore.finishGroupReset(accountRef: accountRef, groupIdHex: groupId, succeeded: false)
            guard appState.activeAccountRef == accountRef, appState.runtimeGeneration == runtimeGeneration else { return }
            if conversation.isLocallyReset { await conversation.resumeAfterFailedLocalGroupReset() }
            handleActionError(error, title: L10n.string("Couldn't reset group"), using: appState)
        }
    }

    func deleteLocal(using appState: AppState, dismiss: () -> Void) async {
        guard let conversation, let accountRef = appState.activeAccountRef else { return }
        // Only a leave the group has not committed yet blocks the local delete.
        // Once membership has ended the departure is already on the wire, and
        // the pending flag may never clear.
        guard conversation.departureStatus != .leaving else {
            actionError = GroupManagementPresentation.leavingGroupComposerMessage
            return
        }
        guard !conversation.isGroupDisbanding else {
            actionError = GroupManagementPresentation.disbandingComposerMessage
            return
        }
        let requiresSoloVerification = conversation.canSendMessages
            || (
                conversation.isActiveParticipant
                    && !conversation.isGroupDisbanded
                    && !conversation.isGroupReinitialized
                    && !conversation.isGroupUnrecoverable
                    && !conversation.group.pendingConfirmation
            )
        if requiresSoloVerification {
            guard GroupManagementPresentation.canDeleteSoloGroup(
                state: conversation.managementState,
                fallbackIsLastAdmin: conversation.isLastAdmin,
                isActiveParticipant: conversation.isActiveParticipant,
                departureStatus: conversation.departureStatus,
                isDisbanding: conversation.isGroupDisbanding,
                otherMemberCount: conversation.otherActiveMemberCount
            ) else {
                actionError = L10n.string("Leave this group before deleting the local copy.")
                return
            }
        }
        guard !membershipActionInFlight else { return }
        let groupIdHex = conversation.group.groupIdHex
        let accountIdHex = appState.accounts.first(where: { $0.label == accountRef })?.accountIdHex
        let runtimeGeneration = appState.runtimeGeneration
        membershipActionInFlight = true
        var preparedForRemoval = false
        defer { membershipActionInFlight = false }
        do {
            await conversation.prepareForLocalGroupRemoval()
            preparedForRemoval = true
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == runtimeGeneration
            else {
                if appState.activeAccountRef == accountRef {
                    await conversation.start()
                }
                return
            }
            if requiresSoloVerification {
                // Re-read authoritative membership after draining conversation
                // subscriptions to narrow the host-side TOCTOU window as far as
                // possible. MDK's `deleteGroupLocal` currently carries no atomic
                // solo-membership precondition.
                let liveState = try await marmotCalls.groupManagementState(appState, accountRef, groupIdHex)
                guard appState.activeAccountRef == accountRef,
                      appState.runtimeGeneration == runtimeGeneration
                else {
                    if appState.activeAccountRef == accountRef {
                        await conversation.start()
                    }
                    return
                }
                if let refusal = GroupManagementPresentation.activeLocalDeleteRefusalMessage(
                    liveState: liveState
                ) {
                    conversation.applyAuthoritativeManagementState(liveState)
                    await conversation.start()
                    await refreshAfterFailedMutation(using: appState)
                    actionError = refusal
                    return
                }
            }
            var preparedStamp: ConversationCleanupStamp?
            _ = try await marmotCalls.deleteGroupLocal(appState, accountRef, groupIdHex) {
                preparedStamp = appState.notifications.beginConversationCleanup(
                    forGroupIdHex: groupIdHex,
                    accountRef: accountRef,
                    accountIdHex: accountIdHex
                )
            }
            await appState.notifications.removeNotifications(
                forGroupIdHex: groupIdHex,
                accountRef: accountRef,
                accountIdHex: accountIdHex,
                preparedStamp: preparedStamp
            )
            appState.attachmentPolicyBridge.refreshContactsIfChanged()
            // Once deletion has committed, complete UI dismissal for the same
            // owning account even if a runtime resume advanced runtimeGeneration.
            guard appState.activeAccountRef == accountRef else { return }
            Haptics.warning()
            dismiss()
            onGroupDeleted(groupIdHex)
        } catch {
            guard appState.activeAccountRef == accountRef else { return }
            if preparedForRemoval {
                await conversation.start()
            }
            handleActionError(error, title: L10n.string("Couldn't delete chat"), using: appState)
        }
    }

    private func handleActionError(_ error: Error, title: String, using appState: AppState) {
        guard !(error is CancellationError) else { return }
        let message = actionMessage(for: error, using: appState)
        actionError = message
        // Choosing Wait is not a failure; the inline note says nothing changed.
        guard !(error is GroupChangeAdvisoryDeclined) else { return }
        Haptics.error()
        appState.present(.error(title, message: message))
    }

    /// Runs one group change, trying a single-group catch-up once on `GroupCatchingUp`
    /// before asking to acknowledge MDK's advisory refusals and retrying.
    private func performGroupChange<Result>(
        accountRef: String,
        isInvite: Bool = false,
        using appState: AppState,
        _ change: (MarmotClient) async throws -> Result
    ) async throws -> Result {
        try await performGroupChange(accountRef: accountRef, isInvite: isInvite, using: appState) {
            try await change(appState.currentMarmotClient())
        }
    }

    private func performGroupChange<Result>(
        accountRef: String,
        isInvite: Bool = false,
        using appState: AppState,
        _ change: () async throws -> Result
    ) async throws -> Result {
        guard let groupIdHex = conversation?.group.groupIdHex else { throw GroupDetailsActionError.noActiveAccount }
        let isCurrent = { [weak self] in
            appState.activeAccountRef == accountRef && self?.conversation?.group.groupIdHex == groupIdHex
        }
        return try await GroupChangeAdvisoryRetry.perform(
            change,
            catchUp: {
                let catchUpGeneration = appState.runtimeGeneration
                let outcome = try await appState.currentMarmotClient().catchUpGroup(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    maxWaitMs: nil
                )
                return appState.runtimeGeneration == catchUpGeneration ? outcome : .cancelled
            },
            isCurrent: isCurrent,
            consent: { advisory in
                await self.advisoryPrompter.requestConsent(for: advisory, isInvite: isInvite)
            },
            acknowledge: { advisory in
                _ = try await appState.currentMarmotClient().acknowledgeGroupChangeAdvisory(
                    advisory,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex
                )
            }
        )
    }

    private func actionMessage(for error: Error, using appState: AppState) -> String {
        if let message = unavailableMembersMessage(error, using: appState) { return message }
        guard let marmotError = error as? MarmotKitError else {
            return UserFacingError.message(for: error)
        }
        switch marmotError {
        case .LeaveAlreadyRequested:
            return GroupManagementPresentation.leavingGroupComposerMessage
        case .NotGroupAdmin:
            return L10n.string("Only admins can manage group members.")
        case .AdminCannotSelfRemove:
            return L10n.string("Step down as admin before leaving the group.")
        case .WouldRemoveLastAdmin:
            if GroupManagementPresentation.isSoloMember(
                state: conversation?.managementState,
                otherMemberCount: conversation?.otherActiveMemberCount
            ) {
                return GroupManagementPresentation.soloLeaveGuidance(
                    state: conversation?.managementState,
                    inGroupDetails: true
                )
            }
            return L10n.string("Make another member an admin before removing the last admin.")
        case .DisbandingUnsupportedMembers(_, let memberIds):
            return L10n.plural(
                "%lld members must update White Noise before you can end this group.",
                Int64(memberIds.count)
            )
        case .DisbandingNotEnabled:
            return L10n.string("Group ending isn't ready yet. Try again.")
        case .GroupDisbanding:
            return GroupManagementPresentation.disbandingComposerMessage
        case .MemberNotInGroup:
            return L10n.string("That member is no longer in this group.")
        case .AlreadyAdmin:
            return L10n.string("That member is already an admin.")
        case .NotAdmin:
            return L10n.string("That member is not an admin.")
        case .MissingKeyPackage(let account, let reason):
            return MissingKeyPackageInvitationPresentation.message(
                accountIdHex: account,
                knownName: appState.knownDisplayName(forAccountIdHex: account),
                reason: reason
            )
        default:
            return UserFacingError.message(for: marmotError)
        }
    }

    private func unavailableMembersMessage(_ error: Error, using appState: AppState) -> String? {
        guard let unavailable = error as? GroupMembersUnavailableError else { return nil }
        return GroupMemberOutcomePresentation.message(
            for: unavailable.skipped, knownName: { appState.knownDisplayName(forAccountIdHex: $0) })
    }

    private func isLeaveAlreadyRequested(_ error: Error) -> Bool {
        guard let error = error as? MarmotKitError else { return false }
        if case .LeaveAlreadyRequested = error { return true }
        return false
    }

    private func publishMessage(for summary: SendSummaryFfi) -> String {
        switch summary.acceptDisposition {
        case .acceptedPending:
            return L10n.string("Saved and waiting to send.")
        case .completionUnknown:
            return L10n.string("Saved; delivery confirmation is pending.")
        case .published:
            break
        }
        guard summary.published > 0 else { return L10n.string("Saved locally.") }
        return L10n.plural("Published %lld updates.", Int64(clamping: summary.published))
    }

    private func refreshAfterFailedMutation(using appState: AppState) async {
        guard let conversation else { return }
        _ = await conversation.refreshGroupManagement()
        await refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
    }

    func refreshGroupManagementAndNotify() async {
        guard let conversation else { return }
        if await conversation.refreshGroupManagement() {
            onGroupChanged(conversation.group)
        }
    }

    func exportConversationTranscript(using appState: AppState) async {
        guard let conversation,
              !isExportingTranscript,
              let accountRef = appState.activeAccountRef
        else { return }

        isExportingTranscript = true
        defer { isExportingTranscript = false }

        cleanupTranscriptExportFile()

        do {
            let client = try appState.currentMarmotClient()
            let url = try await client.exportConversationTranscript(
                accountRef: accountRef,
                group: conversation.group
            )
            transcriptExportURL = url
            showTranscriptShareSheet = true
        } catch is CancellationError {
            // The export can be cancelled while it pages through the history.
        } catch {
            transcriptExportError = UserFacingError.message(for: error)
        }
    }

    /// Copies the member list CSV to the clipboard. Names come from the stored kind 0 profiles (never private
    /// nicknames) and the text is built off the main actor. A tap during a running copy or before the roster
    /// loads is ignored. A failed profile read copies nothing and sets `memberListCopyError`. The clipboard is
    /// left alone when the screen's task was cancelled or the account or runtime changed meanwhile. Returns
    /// whether the clipboard was written.
    func copyMemberList(_ roster: [GroupMemberListMember], using appState: AppState) async -> Bool {
        guard !isCopyingMemberList, !roster.isEmpty, !localResetCompleted,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient()
        else { return false }

        isCopyingMemberList = true
        defer { isCopyingMemberList = false }

        let csv: String
        do {
            csv = try await GroupMemberListCSV.csv(
                members: roster,
                loadProfile: { accountIdHex in
                    try await client.userProfileForEditing(accountIdHex: accountIdHex)
                }
            )
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                memberListCopyError = UserFacingError.message(for: error)
            }
            return false
        }
        guard !Task.isCancelled, !localResetCompleted,
              appState.activeAccountRef == accountRef, appState.client === client
        else { return false }

        UIPasteboard.general.string = csv
        return true
    }

    func cleanupTranscriptExportFile() {
        if let transcriptExportURL {
            try? FileManager.default.removeItem(at: transcriptExportURL)
        }
        transcriptExportURL = nil
    }

    private func clearVisibleDebugState() {
        mlsState = nil
        pushDebugInfo = nil
        pushDebugError = nil
        maintenanceStatus = nil
        maintenanceStatusError = nil
    }

    private func canApplyVisibleDebugState(
        accountRef: String,
        groupID: String,
        runtimeGeneration: Int,
        allowDuringInFlightMutation: Bool,
        using appState: AppState
    ) -> Bool {
        !Task.isCancelled
            && !localResetCompleted
            && (allowDuringInFlightMutation || !membershipActionInFlight)
            && appState.activeAccountRef == accountRef
            && appState.runtimeGeneration == runtimeGeneration
            && conversation?.group.groupIdHex == groupID
    }

    func refreshVisibleDebugState(
        using appState: AppState,
        allowDuringInFlightMutation: Bool = false
    ) async {
        if localResetCompleted {
            clearVisibleDebugState()
            return
        }
        // Keep the last known MLS/debug state while another mutation is in
        // flight so ordinary edits don't blank the encryption status section.
        guard allowDuringInFlightMutation || !membershipActionInFlight else { return }
        guard let conversation, let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else { return }
        let groupID = conversation.group.groupIdHex
        let runtimeGeneration = appState.runtimeGeneration
        if let mls = try? await client.groupMlsState(accountRef: accountRef, groupIdHex: groupID) {
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            mlsState = mls
        } else {
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            if mlsState?.groupIdHex != groupID {
                mlsState = nil
            }
        }
        guard appState.developerMode else {
            pushDebugInfo = nil
            pushDebugError = nil
            maintenanceStatus = nil
            maintenanceStatusError = nil
            return
        }
        async let pushResult = client.groupPushDebugInfo(
            accountRef: accountRef,
            groupIdHex: groupID
        )
        async let maintenanceResult = client.groupMaintenanceStatus(
            accountRef: accountRef,
            groupIdHex: groupID
        )
        do {
            let push = try await pushResult
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            pushDebugInfo = push
            pushDebugError = nil
        } catch {
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            pushDebugInfo = nil
            pushDebugError = UserFacingError.message(for: error)
        }
        do {
            let maintenance = try await maintenanceResult
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            maintenanceStatus = maintenance
            maintenanceStatusError = nil
        } catch {
            guard canApplyVisibleDebugState(
                accountRef: accountRef,
                groupID: groupID,
                runtimeGeneration: runtimeGeneration,
                allowDuringInFlightMutation: allowDuringInFlightMutation,
                using: appState
            ) else { return }
            maintenanceStatus = nil
            maintenanceStatusError = UserFacingError.message(for: error)
        }
    }
}
