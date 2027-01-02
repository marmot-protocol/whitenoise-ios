import SwiftUI
import UIKit
import MarmotKit

/// Step one of New Group: searchable multi-select over known people, with a
/// removable rail of the current selection. The selection is owned by the
/// flow model, so navigating to setup and back preserves it.
struct NewGroupPickerView: View {
    @Environment(AppState.self) private var appState
    @Bindable var model: NewChatFlowViewModel
    let onScan: () -> Void
    let onCancel: () -> Void
    let onNext: () -> Void

    var body: some View {
        @Bindable var query = model.groupQuery
        List {
            if !model.groupSelection.isEmpty {
                Section {
                    SelectedRecipientRail(members: model.groupSelection.members) { member in
                        model.groupSelection.remove(accountIdHex: member.accountIdHex)
                    }
                    .listRowInsets(EdgeInsets())
                    // The rail rides on the page, not in a card: a card would
                    // read as a third list section between the title and the
                    // people it was selected from.
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } header: {
                    Text("Selected").wnSectionHeader()
                }
            }

            switch RecipientQueryMode.mode(
                isBlank: query.isBlank,
                isIdentifierQuery: query.isIdentifierQuery
            ) {
            case .browse, .search:
                if case .resolved = model.groupQuery.resolution {
                    RecipientResolutionSection(
                        query: model.groupQuery,
                        excludedAccountIds: model.excludedAccountIds(using: appState),
                        isBusy: model.isBusy,
                        selectedAccountIds: selectedAccountIds,
                        onRetry: { model.groupQuery.queryChanged(using: appState) },
                        onSelect: { resolved in
                            Task { await model.selectResolved(resolved, using: appState) }
                        }
                    )
                }
                peopleSection
                RecipientUserSearchStatus(
                    isSearching: model.groupUserSearch.isSearching,
                    isIncomplete: model.groupUserSearch.isIncomplete,
                    didFail: model.groupUserSearch.didFail,
                    onRetry: { model.groupUserSearch.retry(using: appState) }
                )
            case .resolve:
                RecipientResolutionSection(
                    query: model.groupQuery,
                    excludedAccountIds: model.excludedAccountIds(using: appState),
                    isBusy: model.isBusy,
                    selectedAccountIds: selectedAccountIds,
                    onRetry: { model.groupQuery.queryChanged(using: appState) },
                    onSelect: { resolved in
                        Task { await model.selectResolved(resolved, using: appState) }
                    }
                )
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("New Group")
        .navigationBarTitleDisplayMode(.inline)
        .wnBackButton(isDisabled: model.isBusy)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                WNButton(
                    title: "Continue",
                    emphasis: .secondary,
                    size: .compact,
                    action: onNext
                )
                .disabled(model.isBusy || appState.activeAccountRef == nil)
            }
        }
        // The search sits where it does on New Chat, and its ✕ is the way out
        // of the flow — the chevron above only steps back to that screen.
        .safeAreaInset(edge: .bottom) {
            WNSearchBar(
                query: $query.text,
                prompt: "Search People",
                focusesOnAppear: false,
                onPaste: {
                    if let pasted = RecipientPasteboard.profileQuery(
                        from: UIPasteboard.general.string
                    ) {
                        model.groupQuery.text = pasted
                    }
                },
                onScan: onScan,
                onClose: onCancel
            )
            .disabled(model.isBusy)
        }
        .task {
            await model.directory.load(using: appState)
            updateUserSearch()
        }
        .onChange(of: model.groupQuery.text) { _, _ in
            model.groupQuery.queryChanged(using: appState)
            updateUserSearch()
        }
        .onChange(of: model.groupQuery.resolution) { _, resolution in
            guard case .resolved(let resolved) = resolution else { return }
            Task { await autoSelect(resolved) }
        }
        .onChange(of: appState.profileRefreshGeneration) { _, _ in
            model.directory.refreshSearchFields(using: appState)
        }
        .onDisappear {
            model.groupUserSearch.cancel()
        }
    }

    private var selectedAccountIds: Set<String> {
        model.groupSelection.selectedAccountIds
    }

    private var peopleSection: some View {
        let candidates = model.groupBrowseResults(using: appState)
        let hasSearchQuery = RecipientSearch.hasQuery(model.groupQuery.text)
        return RecipientPeopleSection(
            state: .resolve(
                candidateCount: candidates.count,
                isLoadingDirectory: model.directory.isLoading,
                directoryLoadError: model.directory.loadError,
                isSearchingNetwork: model.groupUserSearch.isSearching,
                trimmedQuery: model.groupQuery.trimmedText
            ),
            candidates: candidates,
            emptyDescription: "Paste an npub or scan a QR code to add someone you haven't chatted with yet.",
            onRetryLoad: {
                Task { await model.directory.load(using: appState, force: true) }
            },
            row: { memberRow($0, hasSearchQuery: hasSearchQuery) }
        )
    }

    private func memberRow(_ candidate: RecipientCandidate, hasSearchQuery: Bool) -> some View {
        let isSelected = model.groupSelection.isSelected(accountIdHex: candidate.accountIdHex)
        return Button {
            model.toggleSelection(of: candidate, using: appState)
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
        .disabled(model.isBusy)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func autoSelect(_ resolved: ResolvedRecipient) async {
        guard NewChatFlowViewModel.shouldAutoSelectResolved(
            accountIdHex: resolved.accountIdHex,
            isBusy: model.isBusy,
            excludedAccountIds: model.excludedAccountIds(using: appState),
            selectedAccountIds: selectedAccountIds
        ) else { return }
        await model.selectResolved(resolved, using: appState)
    }

    private func updateUserSearch() {
        model.groupUserSearch.update(
            query: model.groupQuery.text,
            isIdentifierQuery: model.groupQuery.isIdentifierQuery,
            using: appState
        )
    }
}
