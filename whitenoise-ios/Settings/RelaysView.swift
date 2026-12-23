import SwiftUI
import MarmotKit

/// Account relay configuration, per-relay health diagnostics (NIP-11 +
/// reachability), warning dismissal, and consent-gated 1-tap repair.
///
/// Marmot owns the account relay lists and health observations. This screen
/// reads the current projection and sends edits/checks/repairs back through
/// `RelaysViewModel`; this view is pure rendering.
struct RelaysView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.editMode) private var editMode
    @State private var model = RelaysViewModel()
    @State private var addRelayTarget: RelayListTarget?

    var body: some View {
        Form {
            relayHealthSection
            relayStatusSection
            accountRelaysSection
            inboxRelaysSection
            publishedListsSection
        }
        .localizedNavigationTitle("Relays")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.isSaving {
                ProgressView().controlSize(.small)
            } else {
                EditButton()
            }
        }
        .task(id: appState.activeAccountRef) { await model.reload(using: appState) }
        .onChange(of: appState.activeAccountRef) { _, newAccount in
            model.resetForAccountChangeIfNeeded(to: newAccount)
        }
        .onChange(of: appState.relayHealth.externalChangeRevision) { _, _ in
            Task { await model.reloadHealth(using: appState) }
        }
        .refreshable { await model.reload(using: appState) }
        .sheet(item: $addRelayTarget) { target in
            AddRelaySettingsSheet(existingRelays: model.relays(for: target)) { url in
                model.pendingUrl = url
                model.addPending(to: target, using: appState)
            }
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(
            isPresented: Binding(
                get: { model.repairProposal != nil },
                set: { isPresented in
                    if !isPresented {
                        model.dismissRepairProposal()
                    }
                }
            )
        ) {
            if let proposal = model.repairProposal {
                RelayRepairConfirmationSheet(
                    presentation: proposal,
                    staleNotice: model.staleProposalNotice,
                    errorMessage: model.repairError,
                    isApplying: model.isApplyingRepair,
                    onApply: { model.triggerApplyConfirmedRepair(using: appState) },
                    onEditManually: {
                        model.dismissRepairProposal()
                        editMode?.wrappedValue = .active
                    },
                    onCancel: { model.dismissRepairProposal() }
                )
                .appAppearance()
            }
        }
    }

    // MARK: - Relay Health, Warnings & Repair Actions

    @ViewBuilder
    private var relayHealthSection: some View {
        if model.lists != nil {
            Section {
                if let outcome = model.repairOutcome {
                    repairOutcomeRow(outcome)
                }

                if model.activeWarnings.isEmpty {
                    Label {
                        Text(
                            model.health == nil
                                ? "Run a relay check to verify reachability and capabilities."
                                : "No active relay warnings."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: model.health == nil ? "antenna.radiowaves.left.and.right" : "checkmark.circle.fill")
                            .foregroundStyle(model.health == nil ? Color.secondary : QuantumSafePalette.accent)
                    }
                } else {
                    ForEach(model.activeWarnings) { warning in
                        RelayWarningRowView(
                            warning: warning,
                            isDismissing: model.dismissingWarningIDs.contains(warning.id),
                            onDismiss: {
                                model.triggerDismissWarning(warning, using: appState)
                            }
                        )
                    }
                }

                if let repairNotice = model.repairNotice {
                    Label {
                        Text(verbatim: repairNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                }

                if let checkStatusMessage = model.checkStatusMessage {
                    Label {
                        Text(verbatim: checkStatusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(spacing: 10) {
                    if !model.activeWarnings.isEmpty {
                        WNButton(
                            title: "Suggest a Fix",
                            systemImage: "wand.and.stars",
                            emphasis: .primary,
                            size: .standard,
                            isLoading: model.isProposingRepair
                        ) {
                            model.triggerProposeRepair(scope: .all, using: appState)
                        }
                        .disabled(!model.canSuggestFix)
                        .accessibilityIdentifier("relays.suggestFixButton")

                        WNButton(
                            title: "Check Relays",
                            systemImage: "arrow.clockwise",
                            emphasis: .secondary,
                            size: .standard,
                            isLoading: model.isCheckingRelays
                        ) {
                            model.triggerCheckRelays(using: appState)
                        }
                        .disabled(!model.canCheckRelays)
                        .accessibilityIdentifier("relays.checkRelaysButton")
                    } else {
                        WNButton(
                            title: "Check Relays",
                            systemImage: "arrow.clockwise",
                            emphasis: .primary,
                            size: .standard,
                            isLoading: model.isCheckingRelays
                        ) {
                            model.triggerCheckRelays(using: appState)
                        }
                        .disabled(!model.canCheckRelays)
                        .accessibilityIdentifier("relays.checkRelaysButton")

                        WNButton(
                            title: "Suggest a Fix",
                            systemImage: "wand.and.stars",
                            emphasis: .secondary,
                            size: .standard,
                            isLoading: model.isProposingRepair
                        ) {
                            model.triggerProposeRepair(scope: .all, using: appState)
                        }
                        .disabled(!model.canSuggestFix)
                        .accessibilityIdentifier("relays.suggestFixButton")
                    }
                }
                .padding(.vertical, 4)

                if !model.dismissedWarnings.isEmpty {
                    Button {
                        model.triggerClearDismissedWarnings(using: appState)
                    } label: {
                        HStack {
                            Label(
                                L10n.plural(
                                    "Restore %lld Dismissed Warnings",
                                    Int64(model.dismissedWarnings.count)
                                ),
                                systemImage: "arrow.uturn.backward.circle"
                            )
                            Spacer()
                            if model.isClearingDismissedWarnings {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(model.isClearingDismissedWarnings)
                    .accessibilityIdentifier("relays.restoreDismissedWarningsButton")
                }
            } header: {
                Text("Relay Health")
            } footer: {
                Text("Non-critical warnings can be snoozed for 14 days. Suggested fixes are always shown for review before publishing.")
                    .font(.footnote)
            }
        }
    }

    private func repairOutcomeRow(_ outcome: RelayRepairApplyOutcomePresentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(outcome.kind == .partialFailure ? .orange : .red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: outcome.title)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: outcome.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let inboxError = outcome.inboxError {
                    Text(verbatim: L10n.formatted("Inbox: %@", inboxError))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let nip65Error = outcome.nip65Error {
                    Text(verbatim: L10n.formatted("Account relays: %@", nip65Error))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Button {
                model.repairOutcome = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }

    // MARK: - Per-Relay Health & NIP-11 Capabilities

    @ViewBuilder
    private var relayStatusSection: some View {
        if !model.healthRows.isEmpty {
            Section {
                ForEach(model.healthRows) { row in
                    RelayHealthRowView(row: row)
                }
            } header: {
                Text("Relay Status")
            } footer: {
                Text("Reachability and NIP-11 relay capabilities cached from checks.")
                    .font(.footnote)
            }
        }
    }

    // MARK: - Account relays

    private var accountRelaysSection: some View {
        Section {
            if model.lists == nil {
                if model.loadError != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Couldn't load this screen", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                        Button("Retry") {
                            Task { await model.reload(using: appState) }
                        }
                    }
                } else {
                    ProgressView("Loading relays")
                }
            } else {
                if model.currentRelays.isEmpty {
                    Text("No relays published")
                        .foregroundStyle(.secondary)
                }

                editableRelayRows(.nip65)
            }

            keepOneRelayError(.nip65)
        } header: {
            Text("Account Relays")
        } footer: {
            Text("Other Nostr apps find your posts and profile on these relays. Edits are published as your NIP-65 relay list.")
                .font(.footnote)
        }
    }

    // MARK: - Inbox relays

    @ViewBuilder
    private var inboxRelaysSection: some View {
        if model.lists != nil {
            Section {
                if model.currentInboxRelays.isEmpty {
                    Text("No relays published")
                        .foregroundStyle(.secondary)
                }

                editableRelayRows(.inbox)
                keepOneRelayError(.inbox)
            } header: {
                Text("Inbox Relays")
            } footer: {
                Text("People send you chat invitations on these relays. Edits are published as your inbox relay list.")
                    .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private func editableRelayRows(_ target: RelayListTarget) -> some View {
        ForEach(Array(model.relays(for: target).enumerated()), id: \.offset) { _, url in
            Text(RelaySettings.editableRelayDisplay(url))
                .font(.system(.body, design: .monospaced))
        }
        .onDelete { model.deleteRelays(at: $0, from: target, using: appState) }

        Button {
            addRelayTarget = target
        } label: {
            Label("Add Relay", systemImage: "plus.circle")
        }
        .disabled(model.isSaving || model.lists == nil)
    }

    @ViewBuilder
    private func keepOneRelayError(_ target: RelayListTarget) -> some View {
        if model.saveErrorTarget == target,
           model.saveError == L10n.string("Keep at least one relay."),
           let saveError = model.saveError {
            Label(saveError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
        }
    }

    // MARK: - Published lists

    @ViewBuilder
    private var publishedListsSection: some View {
        if let lists = model.lists {
            Section {
                relayListRow("NIP-65", systemImage: "list.bullet", list: lists.nip65)
                relayListRow("Inbox", systemImage: "tray.and.arrow.down", list: lists.inbox)
            } header: {
                Text("Published Relay Lists")
            } footer: {
                if lists.complete {
                    Text("All relay lists are published.").font(.footnote)
                } else {
                    Text(
                        L10n.formatted(
                            "Missing: %@. Add a relay to publish them.",
                            RelaySettings.missingRelayLabels(lists.missing).joined(separator: ", ")
                        )
                    )
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func relayListRow(_ title: LocalizedStringKey, systemImage: String, list: RelayListFfi) -> some View {
        DisclosureGroup {
            // Stable per-row identity by position. Sanitized display strings can
            // collide (distinct raw relays sanitize to the same line), so id: \.self
            // would produce duplicate SwiftUI identities on hostile relay input.
            ForEach(Array(RelaySettings.publishedRelayRows(list.relays).enumerated()), id: \.offset) { _, relay in
                Text(relay)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(relay == RelaySettings.notPublishedMessage ? .secondary : .primary)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.caption)
                    .foregroundStyle(.tint)
                    .frame(width: 18)
                Text(title).font(.callout)
                Spacer()
                Text(L10n.formatted("%lld", Int64(list.relays.count)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
    }
}

private struct RelayWarningRowView: View {
    let warning: RelayHealthPresentation.WarningItem
    let isDismissing: Bool
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: severitySymbol)
                    .foregroundStyle(severityColor)
                    .accessibilityHidden(true)
                Text(verbatim: warning.title)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(verbatim: warning.severityLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(severityColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(severityColor.opacity(0.14), in: Capsule())
            }

            Text(verbatim: warning.message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !warning.affectedRelays.isEmpty {
                Text(verbatim: warning.affectedRelays.joined(separator: ", "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if warning.isDismissible {
                HStack {
                    Spacer()
                    Button {
                        onDismiss()
                    } label: {
                        if isDismissing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("Dismiss")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(isDismissing)
                    .accessibilityHint("Snoozes this warning for 14 days")
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    private var severitySymbol: String {
        switch warning.severity {
        case .critical: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .notice: "info.circle.fill"
        }
    }

    private var severityColor: Color {
        switch warning.severity {
        case .critical: .red
        case .warning: .orange
        case .notice: .secondary
        }
    }
}

private struct RelayHealthRowView: View {
    let row: RelayHealthPresentation.RowPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: row.displayURL)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                statusLabel
            }

            if let operatorName = row.operatorName {
                Text(verbatim: operatorName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !row.roleLabels.isEmpty || row.faultDetail != nil || row.nip11StatusLabel != nil {
                HStack(spacing: 6) {
                    if !row.roleLabels.isEmpty {
                        Text(verbatim: row.roleLabels.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let fault = row.faultDetail {
                        Text(verbatim: "· \(fault)")
                            .font(.caption)
                            .foregroundStyle(statusColor)
                    }
                    if let nip11Status = row.nip11StatusLabel {
                        Text(verbatim: "· \(nip11Status)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if !row.capabilityBadges.isEmpty {
                capabilityMetadata
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusLabel: some View {
        HStack(spacing: 4) {
            if row.isChecking {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: row.statusSymbol)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)
            }
            Text(verbatim: row.statusLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(statusColor)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusColor: Color {
        switch row.statusTone {
        case .healthy: QuantumSafePalette.accent
        case .neutral: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private var capabilityMetadata: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(row.capabilityBadges) { badge in
                Text(verbatim: badge.text)
                    .font(.caption2.weight(badge.isWarning ? .semibold : .regular))
                    .foregroundStyle(badge.isWarning ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AddRelaySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    let existingRelays: [String]
    let onAdd: (String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("wss://relay.example.com", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.body.monospaced())
                } header: {
                    Text("Relay URL")
                } footer: {
                    Text("Use a secure WebSocket relay URL beginning with wss://.")
                }
            }
            .localizedNavigationTitle("Add Relay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(url)
                        dismiss()
                    }
                    .wnPrimaryButtonStyle()
                    .disabled(!canAdd)
                }
            }
        }
    }

    private var canAdd: Bool {
        guard let normalized = RelaySettings.normalizedRelayURL(url) else {
            return false
        }
        return !existingRelays.contains(normalized)
    }
}
