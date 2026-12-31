import SwiftUI
import MarmotKit

/// One navigation row on the profile; the full group list lives one level down.
struct GroupsInCommonRow: View {
    private let groups: [SharedGroupsProjection.SharedGroup]
    let hasLoaded: Bool
    let loadError: String?
    let onRetry: () -> Void
    let onOpenChat: (String) -> Void
    var onAddToGroup: () -> Void
    let canAddToGroup: Bool

    init(
        sharedGroups: [SharedGroupsProjection.SharedGroup],
        hasLoaded: Bool,
        loadError: String?,
        onRetry: @escaping () -> Void,
        onOpenChat: @escaping (String) -> Void,
        onAddToGroup: @escaping () -> Void,
        canAddToGroup: Bool
    ) {
        groups = sharedGroups.filter { !$0.isDirectMessage }
        self.hasLoaded = hasLoaded
        self.loadError = loadError
        self.onRetry = onRetry
        self.onOpenChat = onOpenChat
        self.onAddToGroup = onAddToGroup
        self.canAddToGroup = canAddToGroup
    }

    var body: some View {
        if !hasLoaded {
            if loadError != nil {
                Button(action: onRetry) {
                    Label("Couldn't load groups", systemImage: "arrow.clockwise")
                }
                .accessibilityHint("Retry")
            } else {
                HStack {
                    Label("Groups in Common", systemImage: "person.2")
                    Spacer()
                    ProgressView().controlSize(.small)
                }
                .foregroundStyle(.secondary)
            }
        } else if groups.isEmpty {
            LabeledContent {
                Text("None")
            } label: {
                Label("Groups in Common", systemImage: "person.2")
            }
        } else {
            NavigationLink {
                GroupsInCommonView(
                    groups: groups,
                    onOpenChat: onOpenChat,
                    onAddToGroup: onAddToGroup,
                    canAddToGroup: canAddToGroup
                )
            } label: {
                HStack {
                    HStack(spacing: -10) {
                        ForEach(groups.prefix(3)) { group in
                            NativeAvatarBubble(group.avatar, title: group.title)
                                .frame(width: 32, height: 32)
                                .background(Color(uiColor: .systemGray5), in: Circle())
                                .overlay { Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2) }
                        }
                        if groups.count > 3 {
                            Text("+\(groups.count - 3)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .frame(width: 32, height: 32)
                                .background(Color(uiColor: .systemGray5), in: Circle())
                                .overlay { Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2) }
                        }
                    }
                    .accessibilityHidden(true)
                    Text("Groups in Common")
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityValue(L10n.plural("%lld groups in common", Int64(groups.count)))
            }
        }
        Button("Add to Group", systemImage: "person.2.badge.plus", action: onAddToGroup)
            .disabled(!canAddToGroup)
    }
}

private struct GroupsInCommonView: View {
    let groups: [SharedGroupsProjection.SharedGroup]
    let onOpenChat: (String) -> Void
    let onAddToGroup: () -> Void
    let canAddToGroup: Bool

    var body: some View {
        List {
            Section {
                ForEach(groups) { group in
                    Button {
                        onOpenChat(group.groupIdHex)
                    } label: {
                        HStack {
                            ProfileGroupSummaryRow(group: group)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                Button("Add to Another Group", systemImage: "person.2.badge.plus", action: onAddToGroup)
                    .disabled(!canAddToGroup)
            }
        }
        .navigationTitle("Groups in Common")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ProfileGroupSummaryRow: View {
    let group: SharedGroupsProjection.SharedGroup

    var body: some View {
        HStack(spacing: 12) {
            NativeAvatarBubble(group.avatar, title: group.title)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(L10n.plural("%lld members", Int64(group.memberCount)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
    }
}

/// Marmot operations for inviting one contact from their profile into an
/// existing group. Revalidates live invite permission before every attempt.
nonisolated struct AddToGroupInviteCalls: Sendable {
    var canInvite: @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> Bool
    var invite: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ memberRef: String, _ initialAdminRefs: [String]
    ) async throws -> GroupInviteResultFfi
    var catchUp: @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> GroupCatchUpOutcomeFfi

    init(
        canInvite: @escaping @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> Bool,
        invite: @escaping @MainActor (
            AppState, _ accountRef: String, _ groupIdHex: String, _ memberRef: String, _ initialAdminRefs: [String]
        ) async throws -> GroupInviteResultFfi,
        catchUp: @escaping @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> GroupCatchUpOutcomeFfi = {
            appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().catchUpGroup(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                maxWaitMs: nil
            )
        }
    ) {
        self.canInvite = canInvite
        self.invite = invite
        self.catchUp = catchUp
    }

    static let live = AddToGroupInviteCalls(
        canInvite: { appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().groupManagementState(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            ).canInvite
        },
        invite: { appState, accountRef, groupIdHex, memberRef, initialAdminRefs in
            try await appState.currentMarmotClient().inviteMembersDetailed(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                memberRefs: [memberRef],
                initialAdminRefs: initialAdminRefs
            )
        }
    )

    @MainActor
    static func perform(
        accountRef: String,
        groupIdHex: String,
        contactNpub: String,
        role: GroupInviteRole,
        prompter: GroupChangeAdvisoryPrompter,
        using appState: AppState,
        calls: AddToGroupInviteCalls = .live,
        onAttempt: @MainActor () -> Void = {}
    ) async throws -> SendSummaryFfi {
        let initialAdminRefs = role == .admin ? [contactNpub] : []
        return try await GroupChangeAdvisoryRetry.perform(
            {
                onAttempt()
                let attemptGeneration = appState.runtimeGeneration
                guard try await calls.canInvite(appState, accountRef, groupIdHex) else {
                    throw MarmotKitError.NotGroupAdmin(groupIdHex: groupIdHex)
                }
                guard !Task.isCancelled,
                      appState.activeAccountRef == accountRef,
                      appState.runtimeGeneration == attemptGeneration else {
                    throw CancellationError()
                }
                // One contact: no summary means they couldn't be added and nothing changed.
                return try await calls.invite(
                    appState,
                    accountRef,
                    groupIdHex,
                    contactNpub,
                    initialAdminRefs
                ).invite.requireSummary()
            },
            catchUp: {
                let catchUpGeneration = appState.runtimeGeneration
                let outcome = try await calls.catchUp(appState, accountRef, groupIdHex)
                return appState.runtimeGeneration == catchUpGeneration ? outcome : .cancelled
            },
            isCurrent: { appState.activeAccountRef == accountRef },
            consent: { advisory in
                await prompter.requestConsent(for: advisory, isInvite: true)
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
}

/// Picker over the groups the viewer administers that don't yet include the
/// contact. Selecting a group pushes a review step where the admin chooses
/// Member (default) or Admin before publishing the invite.
struct AddToGroupSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let contactNpub: String
    let contactName: String
    let groups: [SharedGroupsProjection.SharedGroup]
    var isLoading = false
    var loadError: String?
    var onReload: @MainActor () async -> Void
    var onAdded: @MainActor () async -> Void = {}
    var inviteCalls: AddToGroupInviteCalls = .live

    @State private var loadedKey: String?
    @State private var selectedGroup: SharedGroupsProjection.SharedGroup?
    @State private var selectedRole: GroupInviteRole = .member
    @State private var busyGroupIdHex: String?
    @State private var error: String?
    @State private var advisoryPrompter = GroupChangeAdvisoryPrompter()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(isRefreshing || loadError != nil ? [] : groups) { group in
                        Button {
                            selectedRole = .member
                            error = nil
                            selectedGroup = group
                        } label: {
                            HStack {
                                ProfileGroupSummaryRow(group: group)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(busyGroupIdHex != nil)
                    }
                } footer: {
                    if !groups.isEmpty, !isRefreshing, loadError == nil {
                        Text(L10n.formatted("Adds %@ to the group you pick.", contactName))
                    }
                }

                if let error, !isRefreshing, selectedGroup == nil {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .overlay {
                if isRefreshing {
                    ProgressView()
                } else if let loadError {
                    ContentUnavailableView {
                        Label("Couldn't load groups", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("Retry") { Task { await reload() } }
                    }
                } else if groups.isEmpty, error == nil {
                    ContentUnavailableView {
                        Label("No Available Groups", systemImage: "person.3")
                    } description: {
                        Text("You can add people to groups you administer that they haven't joined.")
                    }
                }
            }
            .navigationTitle("Add to Group")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $selectedGroup) { group in
                reviewView(for: group)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busyGroupIdHex != nil)
                }
            }
        }
        .task(id: reloadKey) { await reload() }
        .onChange(of: loadedKey) { _, _ in reconcileSelectedGroup() }
        .onChange(of: groups) { _, _ in reconcileSelectedGroup() }
        .interactiveDismissDisabled(busyGroupIdHex != nil)
        .groupChangeAdvisoryAlert(advisoryPrompter)
        .onDisappear { advisoryPrompter.cancelPending() }
    }

    private func reviewView(for group: SharedGroupsProjection.SharedGroup) -> some View {
        List {
            Section {
                ProfileGroupSummaryRow(group: group)
                LabeledContent("Invitee", value: contactName)
            }

            Section {
                ForEach(GroupInviteRole.allCases, id: \.self) { role in
                    Button {
                        selectedRole = role
                    } label: {
                        HStack {
                            Text(role.label)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if selectedRole == role {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(busyGroupIdHex != nil)
                    .accessibilityAddTraits(selectedRole == role ? .isSelected : [])
                }
            } header: {
                Text("Role")
            } footer: {
                Text("Invited admins can manage members, edit group info, and change group settings.")
            }

            if let loadError, !isRefreshing {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Button("Retry") { Task { await reload() } }
                }
            }

            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Review Invite")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busyGroupIdHex != nil)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(busyGroupIdHex != nil ? L10n.string("Inviting…") : L10n.string("Invite")) {
                    Task { await add(to: group, role: selectedRole) }
                }
                .disabled(busyGroupIdHex != nil || isRefreshing || loadError != nil)
            }
        }
    }

    private var reloadKey: String {
        "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseRuntimeForForegroundWork)/\(contactNpub)"
    }

    private var isRefreshing: Bool { isLoading || loadedKey != reloadKey }

    private func reload() async {
        let key = reloadKey
        loadedKey = nil
        error = nil
        await onReload()
        guard !Task.isCancelled, reloadKey == key else { return }
        loadedKey = key
    }

    private func reconcileSelectedGroup() {
        guard !isRefreshing, loadError == nil, busyGroupIdHex == nil,
              let selectedGroup,
              !groups.contains(where: { $0.groupIdHex == selectedGroup.groupIdHex }) else {
            return
        }
        self.selectedGroup = nil
    }

    private func add(to group: SharedGroupsProjection.SharedGroup, role: GroupInviteRole) async {
        guard !isRefreshing, loadError == nil,
              busyGroupIdHex == nil, let accountRef = appState.activeAccountRef else { return }
        // Advanced to the runtime each attempt ran on, so a consented retry after a
        // runtime restart is judged against its own runtime.
        var runtimeGeneration = appState.runtimeGeneration
        busyGroupIdHex = group.groupIdHex
        defer {
            busyGroupIdHex = nil
            reconcileSelectedGroup()
        }
        error = nil
        do {
            _ = try await AddToGroupInviteCalls.perform(
                accountRef: accountRef,
                groupIdHex: group.groupIdHex,
                contactNpub: contactNpub,
                role: role,
                prompter: advisoryPrompter,
                using: appState,
                calls: inviteCalls,
                onAttempt: { runtimeGeneration = appState.runtimeGeneration }
            )
            guard isCurrent(accountRef: accountRef, runtimeGeneration: runtimeGeneration) else { return }
            await onAdded()
            guard isCurrent(accountRef: accountRef, runtimeGeneration: runtimeGeneration) else { return }
            Haptics.success()
            appState.present(.success(L10n.string("Added to group"), message: group.title))
            dismiss()
        } catch {
            guard isCurrent(accountRef: accountRef, runtimeGeneration: runtimeGeneration),
                  !(error is CancellationError) else { return }
            if error is GroupChangeAdvisoryDeclined {
                self.error = UserFacingError.message(for: error)
                return
            }
            Haptics.error()
            let title = L10n.string("Invite failed")
            if let unavailable = error as? GroupMembersUnavailableError {
                let message = GroupMemberOutcomePresentation.message(
                    for: unavailable.skipped,
                    knownName: { appState.knownDisplayName(forAccountIdHex: $0) }
                )
                self.error = message
                appState.present(.error(title, message: message))
            } else if let recipient = MissingKeyPackageInvitationPresentation.recipient(for: error) {
                let message = MissingKeyPackageInvitationPresentation.message(
                    for: recipient,
                    knownName: appState.knownDisplayName(forAccountIdHex: recipient.accountIdHex)
                )
                self.error = message
                appState.present(.error(title, message: message))
            } else {
                self.error = UserFacingError.message(for: error)
                appState.present(UserFacingError.toast(title: title, error: error))
            }
        }
    }

    private func isCurrent(accountRef: String, runtimeGeneration: Int) -> Bool {
        !Task.isCancelled
            && appState.activeAccountRef == accountRef
            && appState.runtimeGeneration == runtimeGeneration
    }

}
