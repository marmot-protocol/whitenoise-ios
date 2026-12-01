import MarmotKit
import SwiftUI

/// Shows whether linked devices are on for this chat, why activation is waiting
/// if not, whether this account's own devices hold it back, and (for active
/// admins only) which members need to act.
struct AccountDevicesReadinessSection: View {
    let readiness: AccountDevicesReadinessFfi
    let isDirectMessage: Bool
    let myAccountIdHex: String?
    let isBusy: Bool
    let isAwaitingConfirmation: Bool
    let resolveName: (String) -> String
    let onTurnOn: () -> Void

    private static let inlineBlockerLimit = 3

    private var orderedBlockers: [AccountDevicesBlockerRow] {
        AccountDevicesActivationPresentation.orderedBlockers(
            readiness.blockingAccounts,
            myAccountIdHex: myAccountIdHex,
            resolveName: resolveName
        )
    }

    var body: some View {
        switch readiness.activation {
        case .alreadyEnabled:
            enabledSection
        case .eligible, .notAdmin:
            turningOnSection
        case .membersNeedUpdate, .devicesNeedReplacement, .deviceLimitExceeded, .legacyGroup:
            waitingSection
        }
    }

    private var turningOnSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(AccountDevicesActivationPresentation.statusTitle(for: readiness.activation))
                        .font(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .foregroundStyle(.tint)
                }
                Text(AccountDevicesActivationPresentation.statusDetail(for: readiness.activation, isDirectMessage: isDirectMessage))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

            if readiness.activation == .eligible {
                Button("Turn On Now", action: onTurnOn)
                    .font(.subheadline)
                    .disabled(isBusy || isAwaitingConfirmation)
            }
        } header: {
            Text("Linked Devices")
        } footer: {
            if readiness.activation == .eligible && isAwaitingConfirmation {
                Text("Waiting for the group to confirm. Members’ linked devices can join once it does.")
            }
        }
    }

    private var enabledSection: some View {
        Section {
            LabeledContent {
                Text("On")
                    .foregroundStyle(.secondary)
            } label: {
                Label("Linked Devices", systemImage: "laptopcomputer.and.iphone")
            }
        } footer: {
            Text(AccountDevicesActivationPresentation.statusDetail(for: .alreadyEnabled, isDirectMessage: isDirectMessage))
        }
    }

    private var waitingSection: some View {
        let blockers = orderedBlockers
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(AccountDevicesActivationPresentation.statusTitle(for: readiness.activation))
                        .font(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: statusSymbol)
                        .foregroundStyle(statusTint)
                }
                Text(AccountDevicesActivationPresentation.statusDetail(for: readiness.activation, isDirectMessage: isDirectMessage))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

            if let ownBlock = readiness.ownAccount {
                Label {
                    Text(AccountDevicesActivationPresentation.ownAccountMessage(for: ownBlock))
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            if !blockers.isEmpty {
                if blockers.count <= Self.inlineBlockerLimit {
                    ForEach(blockers) { blocker in
                        AccountDevicesBlockerRowView(blocker: blocker, nameFont: .subheadline)
                    }
                } else {
                    NavigationLink {
                        AccountDevicesBlockersView(blockers: blockers)
                    } label: {
                        LabeledContent {
                            Text(L10n.plural("%lld members", Int64(blockers.count)))
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Waiting On", systemImage: "person.2")
                        }
                    }
                }
            }
        } header: {
            Text("Linked Devices")
        }
    }

    private var statusSymbol: String {
        switch readiness.activation {
        case .legacyGroup: "laptopcomputer.slash"
        default: "laptopcomputer.and.iphone"
        }
    }

    private var statusTint: Color {
        switch readiness.activation {
        case .legacyGroup: .secondary
        default: .orange
        }
    }
}

private struct AccountDevicesBlockerRowView: View {
    let blocker: AccountDevicesBlockerRow
    let nameFont: Font

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(blocker.displayName)
                    .font(nameFont)
                if blocker.isSelf {
                    Text("You")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            Text(AccountDevicesActivationPresentation.memberBlockReason(for: blocker.block))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Full admin-only list of accounts holding back linked-devices activation.
struct AccountDevicesBlockersView: View {
    let blockers: [AccountDevicesBlockerRow]

    var body: some View {
        List {
            Section {
                ForEach(blockers) { blocker in
                    AccountDevicesBlockerRowView(blocker: blocker, nameFont: .body)
                }
            } footer: {
                Text("Once everyone listed here resolves the issue, linked devices will turn on automatically for this chat.")
            }
        }
        .localizedNavigationTitle("Waiting On")
        .navigationBarTitleDisplayMode(.inline)
    }
}
