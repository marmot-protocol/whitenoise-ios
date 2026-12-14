import Foundation
import MarmotKit

/// Flow store for the New Message experience. Owns the person directory, the
/// direct-chat starter, and the group-creation selection — the selection
/// lives here (not in the picker screen) so it survives navigating between
/// the picker and setup steps. Each searchable screen owns its own query
/// model so typed text never leaks between steps.
@MainActor
@Observable
final class NewChatFlowViewModel {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    let directory = RecipientDirectory()
    let starter: DirectChatStarter
    let groupSelection = RecipientSelection()
    let messageQuery = RecipientQueryModel()
    let groupQuery = RecipientQueryModel()
    let messageUserSearch = RecipientUserSearch()
    let groupUserSearch = RecipientUserSearch()

    var startPrompt: StartChatPrompt?
    var conversationChooser: ConversationChooserPresentation?
    private(set) var choosingAccountIdHex: String?
    private(set) var isCreatingGroup = false
    var groupCreateError: String?
    private var retryStartMode = RetryStartMode.canonicalLookup

    /// Looks up the existing two-person conversation with `peerAccountId`.
    typealias FindExistingDirectChat = @MainActor (
        _ appState: AppState,
        _ accountRef: String,
        _ peerAccountId: String
    ) async throws -> ExistingDirectConversationFfi?

    /// Creates a group for `accountRef` with `memberRefs`.
    typealias CreateGroup = @MainActor (
        _ appState: AppState,
        _ accountRef: String,
        _ name: String,
        _ memberRefs: [String],
        _ options: CreateGroupOptionsFfi
    ) async throws -> DetailedGroupCreationResultFfi

    @ObservationIgnored private let keyPackagePrewarmer = MemberKeyPackagePrewarmer()
    @ObservationIgnored private let messageBrowseCache = RecipientBrowseCache()
    @ObservationIgnored private let groupBrowseCache = RecipientBrowseCache()
    @ObservationIgnored private let findExistingDirectChat: FindExistingDirectChat
    @ObservationIgnored private let createGroupOperation: CreateGroup

    init(
        starter: DirectChatStarter? = nil,
        findExistingDirectChat: @escaping FindExistingDirectChat = NewChatFlowViewModel.existingDirectChatInMarmot,
        createGroup: @escaping CreateGroup = NewChatFlowViewModel.createGroupInMarmot
    ) {
        self.starter = starter ?? DirectChatStarter()
        self.findExistingDirectChat = findExistingDirectChat
        self.createGroupOperation = createGroup
    }

    private static func existingDirectChatInMarmot(
        appState: AppState,
        accountRef: String,
        peerAccountId: String
    ) async throws -> ExistingDirectConversationFfi? {
        try await appState.currentMarmotClient().existingDirectConversation(
            accountRef: accountRef,
            peerAccountId: peerAccountId
        )
    }

    private static func createGroupInMarmot(
        appState: AppState,
        accountRef: String,
        name: String,
        memberRefs: [String],
        options: CreateGroupOptionsFfi
    ) async throws -> DetailedGroupCreationResultFfi {
        try await appState.currentMarmotClient().createGroupWithOptionsDetailed(
            accountRef: accountRef,
            name: name,
            memberRefs: memberRefs,
            options: options
        )
    }

    var isBusy: Bool {
        choosingAccountIdHex != nil || starter.isCreating || isCreatingGroup
    }

    /// Excludes the active account from every people list in this flow.
    func excludedAccountIds(using appState: AppState) -> Set<String> {
        AddMembersPresentation.excludedNewChatAccountIds(
            activeAccountIdHex: appState.activeAccount?.accountIdHex
        )
    }

    func messageBrowseResults(using appState: AppState) -> [RecipientCandidate] {
        messageBrowseCache.results(
            directory: directory,
            query: messageQuery.text,
            excludedAccountIds: excludedAccountIds(using: appState),
            userSearch: messageUserSearch
        )
    }

    func groupBrowseResults(using appState: AppState) -> [RecipientCandidate] {
        groupBrowseCache.results(
            directory: directory,
            query: groupQuery.text,
            excludedAccountIds: excludedAccountIds(using: appState),
            userSearch: groupUserSearch
        )
    }

    // MARK: - Direct chat

    /// Person-selection entry point. Existing exact two-person conversations
    /// are offered explicitly; otherwise the first conversation is created.
    func chooseConversation(
        accountIdHex: String,
        memberRef: String,
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        guard choosingAccountIdHex == nil else { return }
        retryStartMode = .conversationChoiceLookup
        startPrompt = nil
        conversationChooser = nil
        choosingAccountIdHex = accountIdHex
        defer { choosingAccountIdHex = nil }

        guard let myAccountIdHex = appState.activeAccount?.accountIdHex else {
            presentChoiceLookupError(
                L10n.string("No active account is selected."),
                accountIdHex: accountIdHex,
                memberRef: memberRef,
                using: appState
            )
            return
        }

        await directory.load(using: appState)
        guard !Task.isCancelled else { return }
        if let loadError = directory.loadError {
            presentChoiceLookupError(
                loadError,
                accountIdHex: accountIdHex,
                memberRef: memberRef,
                using: appState
            )
            return
        }

        let choices = ConversationChoiceProjection.choices(
            in: directory.snapshots,
            targetAccountIdHex: accountIdHex,
            myAccountIdHex: myAccountIdHex
        )
        guard !choices.isEmpty else {
            await runStart(
                accountIdHex: accountIdHex,
                memberRef: memberRef,
                existingGroupIdHex: nil,
                startsSeparateChat: false,
                failureRetryMode: .exact,
                using: appState,
                onOpen: onOpen
            )
            return
        }

        conversationChooser = ConversationChooserPresentation(
            targetAccountIdHex: accountIdHex,
            memberRef: memberRef,
            recipientName: IdentityPresentation.text(
                accountIdHex: accountIdHex,
                knownName: appState.knownDisplayName(forAccountIdHex: accountIdHex)
            ),
            choices: choices
        )
        Haptics.selection()
    }

    func openConversation(
        _ choice: ConversationChoice,
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        guard let chooser = conversationChooser else { return }
        conversationChooser = nil
        await runStart(
            accountIdHex: chooser.targetAccountIdHex,
            memberRef: chooser.memberRef,
            existingGroupIdHex: choice.groupIdHex,
            startsSeparateChat: false,
            failureRetryMode: .exact,
            using: appState,
            onOpen: onOpen
        )
    }

    func startNewConversation(
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        guard let chooser = conversationChooser else { return }
        conversationChooser = nil
        await runStart(
            accountIdHex: chooser.targetAccountIdHex,
            memberRef: chooser.memberRef,
            existingGroupIdHex: nil,
            startsSeparateChat: true,
            failureRetryMode: .exact,
            using: appState,
            onOpen: onOpen
        )
    }

    /// Canonical single-chat entry point retained for surfaces such as White
    /// Noise Support, where opening the existing chat is always the intent.
    func startChat(
        accountIdHex: String,
        memberRef: String,
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        retryStartMode = .canonicalLookup
        startPrompt = nil
        let existing: String?
        do {
            existing = try await existingDirectChatGroupIdHex(
                accountIdHex: accountIdHex,
                using: appState
            )
        } catch is CancellationError {
            return
        } catch {
            Haptics.error()
            startPrompt = StartChatPrompt(
                kind: .error(message: UserFacingError.message(for: error)),
                recipientName: appState.knownDisplayName(forAccountIdHex: accountIdHex),
                accountIdHex: accountIdHex,
                memberRef: memberRef,
                existingGroupIdHex: nil
            )
            return
        }
        guard !Task.isCancelled else { return }
        await runStart(
            accountIdHex: accountIdHex,
            memberRef: memberRef,
            existingGroupIdHex: existing,
            startsSeparateChat: false,
            failureRetryMode: .canonicalLookup,
            using: appState,
            onOpen: onOpen
        )
    }

    private func presentChoiceLookupError(
        _ message: String,
        accountIdHex: String,
        memberRef: String,
        using appState: AppState
    ) {
        Haptics.error()
        startPrompt = StartChatPrompt(
            kind: .error(message: message),
            recipientName: appState.knownDisplayName(forAccountIdHex: accountIdHex),
            accountIdHex: accountIdHex,
            memberRef: memberRef,
            existingGroupIdHex: nil
        )
    }

    func retryStart(using appState: AppState, onOpen: (String) -> Void) async {
        guard let prompt = startPrompt else { return }
        switch retryStartMode {
        case .canonicalLookup:
            await startChat(
                accountIdHex: prompt.accountIdHex,
                memberRef: prompt.memberRef,
                using: appState,
                onOpen: onOpen
            )
        case .conversationChoiceLookup:
            await chooseConversation(
                accountIdHex: prompt.accountIdHex,
                memberRef: prompt.memberRef,
                using: appState,
                onOpen: onOpen
            )
        case .exact:
            startPrompt = nil
            await runStart(
                accountIdHex: prompt.accountIdHex,
                memberRef: prompt.memberRef,
                existingGroupIdHex: prompt.existingGroupIdHex,
                startsSeparateChat: prompt.startsSeparateChat,
                failureRetryMode: .exact,
                using: appState,
                onOpen: onOpen
            )
        }
    }

    private func runStart(
        accountIdHex: String,
        memberRef: String,
        existingGroupIdHex: String?,
        startsSeparateChat: Bool,
        failureRetryMode: RetryStartMode,
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        let outcome = await starter.startMapped(
            accountIdHex: accountIdHex,
            memberRef: memberRef,
            existingGroupIdHex: existingGroupIdHex,
            startsSeparateChat: startsSeparateChat,
            using: appState
        )
        switch outcome {
        case .open(let groupIdHex):
            onOpen(groupIdHex)
        case .prompt(let prompt):
            retryStartMode = failureRetryMode
            startPrompt = prompt
        case .ignored:
            break
        }
    }

    private enum RetryStartMode {
        case canonicalLookup
        case conversationChoiceLookup
        case exact
    }

    /// Read-only lookup; callers must keep chat creation behind an explicit action.
    func existingDirectChatGroupIdHex(
        accountIdHex: String,
        using appState: AppState
    ) async throws -> String? {
        let normalized = accountIdHex.lowercased()
        guard let accountRef = appState.activeAccountRef else {
            throw DirectChatLookupError.noActiveAccount
        }
        let existing = try await findExistingDirectChat(appState, accountRef, normalized)
        return existing?.reusable == true ? existing?.groupIdHex : nil
    }

    // MARK: - Group selection

    nonisolated static func shouldAutoSelectResolved(
        accountIdHex: String,
        isBusy: Bool,
        excludedAccountIds: Set<String>,
        selectedAccountIds: Set<String>
    ) -> Bool {
        let normalized = accountIdHex.lowercased()
        return !isBusy
            && !excludedAccountIds.contains(normalized)
            && !selectedAccountIds.contains(normalized)
    }

    func toggleSelection(of candidate: RecipientCandidate, using appState: AppState) {
        groupSelection.toggle(
            RecipientSelection.member(for: candidate),
            excludedAccountIds: excludedAccountIds(using: appState)
        )
        if groupSelection.isSelected(accountIdHex: candidate.accountIdHex) {
            groupQuery.clear()
        }
    }

    func prewarmSelectedGroupMembers(using appState: AppState) {
        let accountRef = appState.activeAccountRef
        let generation = appState.runtimeGeneration
        keyPackagePrewarmer.schedule(
            memberRefs: groupSelection.memberRefs, accountRef: accountRef,
            runtimeGeneration: generation
        ) { [weak appState] memberRefs in
            guard let appState, appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation else { return }
            _ = try? await appState.prewarmGroupMemberKeyPackages(memberRefs: memberRefs)
        }
    }

    func cancelGroupMemberPrewarm() {
        keyPackagePrewarmer.cancel()
    }

    /// Normalizes a resolved identifier through Marmot before selecting it so
    /// the staged member carries the validated reference form.
    func selectResolved(_ resolved: ResolvedRecipient, using appState: AppState) async {
        do {
            let client = try appState.currentMarmotClient()
            let member = try await client.normalizeMemberRef(memberRef: resolved.memberRef)
            if groupSelection.add(member, excludedAccountIds: excludedAccountIds(using: appState)) {
                Haptics.selection()
                groupQuery.clear()
            }
        } catch {
            Haptics.error()
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't add this person"), error: error))
        }
    }

    // MARK: - Group creation

    func createGroup(
        name: String,
        description: String,
        retentionSeconds: UInt64,
        image: GroupImageUploadDraft? = nil,
        using appState: AppState,
        onOpen: (String) -> Void
    ) async {
        // The in-flight guard is taken synchronously before the first await
        // so a fast double-tap can't start two concurrent creates.
        guard !isCreatingGroup else { return }
        let normalizedName = NewGroupPresentation.normalizedName(name)
        guard let accountRef = appState.activeAccountRef,
              !groupSelection.isEmpty || !normalizedName.isEmpty
        else { return }
        isCreatingGroup = true
        defer { isCreatingGroup = false }
        groupCreateError = nil
        let performance = HostActionPerformance.begin()
        do {
            let normalizedDescription = NewGroupPresentation.normalizedDescription(description)
            let options = CreateGroupOptionsFfi(
                description: normalizedDescription,
                initialImage: image?.initialImage,
                disappearingMessageSecs: retentionSeconds
            )
            let result = try await createGroupOperation(
                appState,
                accountRef,
                normalizedName,
                groupSelection.memberRefs,
                options
            )
            let created = try result.requireCreated()
            openCreatedGroup(
                groupIdHex: created.groupIdHex, row: created.chatListRow, image: image,
                accountRef: accountRef, performance: performance, using: appState, onOpen: onOpen
            )
            let skipped = GroupMemberOutcomePresentation.skipped(result.memberOutcomes)
            if let notice = GroupMemberOutcomePresentation.notice(
                for: skipped, knownName: { appState.knownDisplayName(forAccountIdHex: $0) }
            ) {
                appState.present(.warning(notice.title, message: notice.message))
            }
        } catch let unavailable as GroupMembersUnavailableError {
            Haptics.error()
            let message = GroupMemberOutcomePresentation.message(
                for: unavailable.skipped, knownName: { appState.knownDisplayName(forAccountIdHex: $0) }
            )
            groupCreateError = message
            appState.present(.error(L10n.string("Couldn't create chat"), message: message))
        } catch MarmotKitError.CreatedGroupMemberReportUnavailable(let groupIdHex) {
            // A retried image create found the group an earlier upload made but
            // kept no member report for it. Open that group; never create another.
            openCreatedGroup(
                groupIdHex: groupIdHex, row: nil, image: image,
                accountRef: accountRef, performance: performance, using: appState, onOpen: onOpen
            )
        } catch let marmotError as MarmotKitError {
            Haptics.error()
            if let recipient = MissingKeyPackageInvitationPresentation.recipient(for: marmotError) {
                let message = MissingKeyPackageInvitationPresentation.message(
                    for: recipient,
                    knownName: appState.knownDisplayName(forAccountIdHex: recipient.accountIdHex)
                )
                groupCreateError = message
                appState.present(.error(L10n.string("Couldn't create chat"), message: message))
            } else {
                groupCreateError = UserFacingError.message(for: marmotError)
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't create chat"), error: marmotError))
            }
        } catch {
            Haptics.error()
            groupCreateError = UserFacingError.message(for: error)
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't create chat"), error: error))
        }
    }

    private func openCreatedGroup(
        groupIdHex: String,
        row: ChatListRowFfi?,
        image: GroupImageUploadDraft?,
        accountRef: String,
        performance: HostActionPerformance.Token,
        using appState: AppState,
        onOpen: (String) -> Void
    ) {
        if let image {
            GroupAvatarImageLoader.seed(
                data: image.data,
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                replacingImageHashHex: nil
            )
        }
        if let row {
            appState.noteCreatedChatListRow(accountRef: accountRef, row: row)
        }
        HostActionPerformance.groupBecameCanonical(groupIdHex: groupIdHex, since: performance)
        Haptics.success()
        onOpen(groupIdHex)
    }

}

private nonisolated enum DirectChatLookupError: LocalizedError {
    case noActiveAccount

    var errorDescription: String? {
        L10n.string("No active account is selected.")
    }
}

/// Group metadata normalization shared by the setup step and its tests.
/// An empty name is MarmotKit's unnamed-group sentinel — a one-person unnamed
/// group renders as a direct message, which is the preserved semantic.
nonisolated enum NewGroupPresentation {
    static func normalizedName(_ raw: String) -> String {
        ContentSanitizer.groupName(raw) ?? ""
    }

    static func normalizedDescription(_ raw: String) -> String? {
        ContentSanitizer.multilineText(raw, maxLength: ContentSanitizer.maxGroupDescriptionLength)
    }
}
