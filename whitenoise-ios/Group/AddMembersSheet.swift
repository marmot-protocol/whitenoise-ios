import SwiftUI
import MarmotKit

/// Membership extension for an existing group, built on the same searchable
/// people picker as group creation so the two never drift. People already in
/// the group are excluded; a pasted or scanned identifier auto-selects since
/// it names an unambiguous target.
struct AddMembersSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let normalize: (String) async throws -> MemberRefFfi
    let onSubmit: (GroupInviteSubmission) async throws -> Void
    var excludedAccountIds: Set<String> = []
    var excludedMemberMessage = AddMembersPresentation.existingMemberMessage

    @State private var model = AddMembersSheetViewModel()
    @State private var showScanner = false

    var body: some View {
        @Bindable var query = model.query
        NavigationStack {
            List {
                Section {
                    RecipientSearchField(text: $query.text, onScan: { showScanner = true })
                        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 4, trailing: 4))
                        .listRowBackground(Color.clear)
                }

                if !model.selection.isEmpty {
                    Section {
                        SelectedRecipientRail(members: model.selection.members) { member in
                            if model.remove(accountIdHex: member.accountIdHex) {
                                scheduleMemberKeyPackagePrewarm()
                            }
                        }
                        .listRowInsets(EdgeInsets())
                    }
                }

                switch RecipientQueryMode.mode(
                    isBlank: query.isBlank,
                    isIdentifierQuery: query.isIdentifierQuery
                ) {
                case .resolve:
                    RecipientResolutionSection(
                        query: model.query,
                        excludedAccountIds: excludedAccountIds,
                        isBusy: model.isInviting,
                        selectedAccountIds: selectedAccountIds,
                        excludedMessage: { excludedMessage(for: $0) },
                        onRetry: { model.query.queryChanged(using: appState) },
                        onSelect: { resolved in
                            Task { await selectResolved(resolved) }
                        }
                    )
                case .browse, .search:
                    if case .resolved = model.query.resolution {
                        RecipientResolutionSection(
                            query: model.query,
                            excludedAccountIds: excludedAccountIds,
                            isBusy: model.isInviting,
                            selectedAccountIds: selectedAccountIds,
                            excludedMessage: { excludedMessage(for: $0) },
                            onRetry: { model.query.queryChanged(using: appState) },
                            onSelect: { resolved in
                                Task { await selectResolved(resolved) }
                            }
                        )
                    }
                    peopleSection
                    RecipientUserSearchStatus(
                        isSearching: model.userSearch.isSearching,
                        isIncomplete: model.userSearch.isIncomplete,
                        didFail: model.userSearch.didFail,
                        onRetry: { model.userSearch.retry(using: appState) }
                    )
                }

                if let error = model.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Add Members")
                            .font(.headline)
                        Text(L10n.plural("%lld selected", Int64(model.selection.count)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(model.isInviting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") {
                        model.beginReview()
                    }
                    .disabled(!AddMembersPresentation.canInvite(
                        stagedCount: model.selection.count,
                        isInviting: model.isInviting
                    ))
                }
            }
            .navigationDestination(isPresented: $model.isReviewing) {
                reviewView
            }
            .task {
                await model.directory.load(using: appState)
                updateUserSearch()
            }
            .onChange(of: model.query.text) { _, _ in
                model.query.queryChanged(using: appState)
                updateUserSearch()
            }
            .onChange(of: model.query.resolution) { _, resolution in
                guard case .resolved(let resolved) = resolution else { return }
                Task { await autoSelect(resolved) }
            }
            .onChange(of: appState.profileRefreshGeneration) { _, _ in
                model.directory.refreshSearchFields(using: appState)
            }
            .fullScreenCover(isPresented: $showScanner) {
                ScannerSheet { raw in
                    showScanner = false
                    handleScan(raw)
                }
                .appAppearance()
            }
        }
        .interactiveDismissDisabled(model.isInviting)
        .onDisappear {
            model.userSearch.cancel()
            model.cancelMemberKeyPackagePrewarm()
        }
    }

    private var selectedAccountIds: Set<String> {
        model.selection.selectedAccountIds
    }

    private var reviewView: some View {
        List {
            Section {
                ForEach(model.selection.members, id: \.accountIdHex) { member in
                    reviewRow(for: member)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !model.isInviting {
                                Button("Remove", role: .destructive) {
                                    if model.remove(accountIdHex: member.accountIdHex) {
                                        scheduleMemberKeyPackagePrewarm()
                                    }
                                }
                            }
                        }
                }
            } header: {
                Text("Invitees")
            } footer: {
                Text("Invited admins can manage members, edit group info, and change group settings.")
            }

            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Review Invite")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.isInviting)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(model.isInviting ? L10n.string("Inviting…") : L10n.string("Invite")) {
                    Task {
                        await model.invite(onSubmit: onSubmit, dismiss: { dismiss() })
                    }
                }
                .disabled(!AddMembersPresentation.canInvite(
                    stagedCount: model.selection.count,
                    isInviting: model.isInviting
                ))
            }
        }
    }

    @ViewBuilder
    private func reviewRow(for member: MemberRefFfi) -> some View {
        let roleBinding = Binding(
            get: { model.role(for: member.accountIdHex) },
            set: { model.setRole($0, for: member.accountIdHex) }
        )
        let rolePicker = Picker(L10n.string("Role"), selection: roleBinding) {
            ForEach(GroupInviteRole.allCases, id: \.self) { role in
                Text(role.label).tag(role)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .disabled(model.isInviting)
        .accessibilityLabel(L10n.string("Role"))

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                RecipientRow(accountIdHex: member.accountIdHex) { EmptyView() }
                HStack {
                    Text("Role")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    rolePicker
                }
            }
            .padding(.vertical, 2)
        } else {
            RecipientRow(accountIdHex: member.accountIdHex) {
                rolePicker
            }
        }
    }

    private func excludedMessage(for accountIdHex: String) -> String {
        let selfIds = AddMembersPresentation.excludedNewChatAccountIds(
            activeAccountIdHex: appState.activeAccount?.accountIdHex
        )
        return selfIds.contains(accountIdHex)
            ? AddMembersPresentation.selfRecipientMessage
            : excludedMemberMessage
    }

    private var peopleSection: some View {
        let candidates = model.browseResults(excludedAccountIds: excludedAccountIds)
        let hasSearchQuery = RecipientSearch.hasQuery(model.query.text)
        return RecipientPeopleSection(
            state: .resolve(
                candidateCount: candidates.count,
                isLoadingDirectory: model.directory.isLoading,
                directoryLoadError: model.directory.loadError,
                isSearchingNetwork: model.userSearch.isSearching,
                trimmedQuery: model.query.trimmedText
            ),
            candidates: candidates,
            header: model.query.isBlank ? "People" : nil,
            emptyDescription: "Paste an npub or scan a QR code to add someone you haven't chatted with yet.",
            onRetryLoad: {
                Task { await model.directory.load(using: appState, force: true) }
            },
            row: { memberRow($0, hasSearchQuery: hasSearchQuery) }
        )
    }

    private func memberRow(_ candidate: RecipientCandidate, hasSearchQuery: Bool) -> some View {
        let isSelected = model.selection.isSelected(accountIdHex: candidate.accountIdHex)
        return Button {
            if model.toggle(candidate, excludedAccountIds: excludedAccountIds) {
                scheduleMemberKeyPackagePrewarm()
            }
        } label: {
            RecipientRow(
                accountIdHex: candidate.accountIdHex,
                profileOverride: candidate.searchProfile,
                searchContext: RecipientSearch.resultContext(
                    for: candidate,
                    hasQuery: hasSearchQuery
                )
            ) {
                RecipientSelectionIndicator(isSelected: isSelected)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.isInviting)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Explicit tap on a resolved row; shares the normalize-then-stage path
    /// with the automatic selection below.
    private func selectResolved(_ resolved: ResolvedRecipient) async {
        let didSelect = await model.selectResolved(
            resolved,
            excludedAccountIds: excludedAccountIds,
            normalize: normalize
        )
        if didSelect {
            scheduleMemberKeyPackagePrewarm()
        }
    }

    /// A pasted/scanned identifier is an unambiguous target, so it selects
    /// itself once resolved — unless it's excluded, already selected, or an
    /// invite is in flight.
    private func autoSelect(_ resolved: ResolvedRecipient) async {
        let normalized = resolved.accountIdHex.lowercased()
        guard !model.isInviting,
              !excludedAccountIds.contains(normalized),
              !model.selection.isSelected(accountIdHex: normalized)
        else { return }
        await selectResolved(resolved)
    }

    private func handleScan(_ raw: String) {
        guard AddMembersPresentation.memberRef(fromScannedPayload: raw) != nil else {
            Haptics.error()
            appState.present(.error(L10n.string("That QR code isn't a White Noise profile.")))
            return
        }
        Haptics.success()
        // The sheet observes the text and runs the resolution itself.
        model.query.text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateUserSearch() {
        model.userSearch.update(
            query: model.query.text,
            isIdentifierQuery: model.query.isIdentifierQuery,
            using: appState
        )
    }

    private func scheduleMemberKeyPackagePrewarm() {
        let accountRef = appState.activeAccountRef
        let generation = appState.runtimeGeneration
        model.scheduleMemberKeyPackagePrewarm(
            accountRef: accountRef, runtimeGeneration: generation
        ) { [weak appState] memberRefs in
            guard let appState, appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation else { return }
            _ = try? await appState.prewarmGroupMemberKeyPackages(memberRefs: memberRefs)
        }
    }
}
