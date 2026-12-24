import MarmotKit
import SwiftUI

/// Consent-gated confirmation sheet for MDK's `RelayRepairProposalFfi`.
///
/// Never applies automatically: `.applicable` displays MDK's exact lossless
/// per-list tag diff (`inboxChanges`, `nip65Changes`, raw fields, and
/// per-relay reasons) and requires an explicit tap on Apply Fix. `.manualReview`
/// explains why manual editing is needed and routes back to `RelaysView`
/// without calling `applyRelayRepair`.
struct RelayRepairConfirmationSheet: View {
    let presentation: RelayRepairProposalPresentation
    let staleNotice: String?
    let errorMessage: String?
    let isApplying: Bool
    let isBusyWithSave: Bool
    let onApply: () -> Void
    let onEditManually: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                if let staleNotice {
                    Section {
                        Label {
                            Text(verbatim: staleNotice)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if presentation.canApply {
                    applicableSections
                } else {
                    manualReviewSections
                }

                if let errorMessage {
                    Section {
                        Label {
                            Text(verbatim: errorMessage)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .localizedNavigationTitle(
                presentation.canApply ? "Suggested Relay Fix" : "Manual Review Needed"
            )
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isApplying)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(presentation.canApply ? "Cancel" : "Close") {
                        onCancel()
                    }
                    .disabled(isApplying)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if presentation.canApply {
                        WNButton(
                            title: "Apply Fix",
                            emphasis: .primary,
                            size: .standard,
                            isLoading: isApplying
                        ) {
                            onApply()
                        }
                        .disabled(isApplying || isBusyWithSave)
                        .accessibilityIdentifier("relays.repair.applyButton")
                    } else {
                        WNButton(
                            title: "Edit Relays Manually",
                            emphasis: .primary,
                            size: .standard
                        ) {
                            onEditManually()
                        }
                        .accessibilityIdentifier("relays.repair.editManuallyButton")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.bar)
            }
        }
    }

    @ViewBuilder
    private var applicableSections: some View {
        Section {
            Text("Review the relay changes below before applying. Nothing is published until you tap Apply Fix.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        if !presentation.inboxRows.isEmpty {
            diffSection(title: "Inbox Relays", rows: presentation.inboxRows)
        }
        if !presentation.nip65Rows.isEmpty {
            diffSection(title: "Account Relays", rows: presentation.nip65Rows)
        }
    }

    @ViewBuilder
    private var manualReviewSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("Automatic fix isn’t available", systemImage: "wrench.and.screwdriver")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Your relay lists include custom or malformed entries, or lack enough default relays for a safe automatic fix. Edit your relays manually instead. Nothing has been published.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if !presentation.inboxRows.isEmpty {
            diffSection(title: "Inbox Relays", rows: presentation.inboxRows)
        }
        if !presentation.nip65Rows.isEmpty {
            diffSection(title: "Account Relays", rows: presentation.nip65Rows)
        }
    }

    private func diffSection(
        title: LocalizedStringKey,
        rows: [RelayRepairProposalPresentation.ChangeRow]
    ) -> some View {
        Section {
            ForEach(rows) { row in
                RelayRepairDiffRowView(row: row)
            }
        } header: {
            Text(title)
        }
    }
}

private struct RelayRepairDiffRowView: View {
    let row: RelayRepairProposalPresentation.ChangeRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(symbolColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: row.title)
                    .font(.body)
                    .strikethrough(row.kind == .removed)
                if let detail = row.detail {
                    Text(verbatim: detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let rawTagDetail = row.rawTagDetail {
                    Text(verbatim: rawTagDetail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !row.roleLabels.isEmpty {
                    Text(verbatim: row.roleLabels.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let reasonText = row.reasonText {
                    Text(verbatim: reasonText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(changeAccessibilityLabel)
    }

    private var symbol: String {
        switch row.kind {
        case .added: "plus.circle.fill"
        case .removed: "minus.circle.fill"
        case .retained: "equal.circle"
        }
    }

    private var symbolColor: Color {
        switch row.kind {
        case .added: QuantumSafePalette.accent
        case .removed: .red
        case .retained: .secondary
        }
    }

    private var changeAccessibilityLabel: Text {
        switch row.kind {
        case .added: Text("Will be added")
        case .removed: Text("Will be removed")
        case .retained: Text("Unchanged")
        }
    }
}
