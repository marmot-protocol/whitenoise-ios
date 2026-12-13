import MarmotKit
import SwiftUI

/// Localized copy and matching helpers for MDK's peer post-quantum key-change
/// alerts (`PeerPqKeyAlertFfi`). MDK owns pinning and enforcement; the host
/// renders the alert and forwards explicit user confirmations or dismissals.
nonisolated enum PeerPqKeyAlertPresentation {
    static func alertID(_ alert: PeerPqKeyAlertFfi) -> String {
        [
            alert.accountIdHex.lowercased(),
            alert.observedPqKeyHashHex?.lowercased() ?? "none",
            alert.groupIdHex?.lowercased() ?? "",
            alert.leafIndex.map(String.init) ?? "",
            sourceKey(alert.source)
        ].joined(separator: ":")
    }

    private static func sourceKey(_ source: PeerPqKeyAlertSourceFfi) -> String {
        switch source {
        case .keyPackage: "kp"
        case .welcome: "welcome"
        case .commit: "commit"
        }
    }

    static func title(for alert: PeerPqKeyAlertFfi, peerName: String) -> String {
        if alert.observedPqKeyHashHex == nil {
            return L10n.formatted("%@’s post-quantum key is missing", peerName)
        }
        return L10n.formatted("%@’s security key changed", peerName)
    }

    static func message(for alert: PeerPqKeyAlertFfi, peerName: String) -> String {
        let base: String = if alert.observedPqKeyHashHex == nil {
            L10n.formatted(
                "%@ appeared without their post-quantum security key. Check with them to make sure this was expected.",
                peerName
            )
        } else {
            L10n.formatted(
                "%@ is using a different post-quantum security key. Someone else may have their key, or they may have reset their device. Check with them before confirming.",
                peerName
            )
        }
        switch alert.source {
        case .welcome:
            return "\(base) \(L10n.string("This invitation is paused until you confirm."))"
        case .keyPackage:
            return "\(base) \(L10n.string("Inviting this contact is paused until you confirm."))"
        case .commit:
            return base
        }
    }

    static func confirmActionTitle(for alert: PeerPqKeyAlertFfi) -> String {
        if alert.observedPqKeyHashHex == nil {
            return L10n.string("Confirm Without Key")
        }
        return L10n.string("Confirm New Key")
    }

    static func confirmDialogMessage(for alert: PeerPqKeyAlertFfi, peerName: String) -> String {
        if alert.observedPqKeyHashHex == nil {
            return L10n.formatted(
                "Only confirm if you verified with %@ that they no longer have their previous post-quantum key.",
                peerName
            )
        }
        return L10n.formatted(
            "Only confirm if you verified with %@ that their security key changed.",
            peerName
        )
    }

    static func shortKeyFingerprint(_ hashHex: String?) -> String? {
        guard let hashHex = hashHex?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hashHex.isEmpty
        else { return nil }
        return IdentityFormatter.short(hashHex)
    }

    static func alerts(
        in all: [PeerPqKeyAlertFfi],
        forPeerAccountIdHex peerAccountIdHex: String
    ) -> [PeerPqKeyAlertFfi] {
        let normalized = peerAccountIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        return all.filter { $0.accountIdHex.lowercased() == normalized }
    }

    /// Alerts relevant to a conversation: alerts explicitly tied to `groupIdHex`
    /// plus any `keyPackage` alerts for members in the chat.
    static func alerts(
        in all: [PeerPqKeyAlertFfi],
        forGroupIdHex groupIdHex: String,
        memberAccountIds: Set<String> = []
    ) -> [PeerPqKeyAlertFfi] {
        let normalizedGroup = groupIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedMembers = Set(memberAccountIds.map { $0.lowercased() })
        return all.filter { alert in
            if let alertGroup = alert.groupIdHex?.lowercased(), alertGroup == normalizedGroup {
                return true
            }
            if alert.source == .keyPackage, normalizedMembers.contains(alert.accountIdHex.lowercased()) {
                return true
            }
            return false
        }
    }
}

/// The active account's open peer post-quantum key alerts. MDK owns the pin
/// store and enforcement; this mirrors it for presentation and forwards explicit
/// confirm and dismiss actions.
@MainActor @Observable
final class PeerPqKeyAlertStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var alerts: [PeerPqKeyAlertFfi] = []
    private(set) var busyAlertIDs: Set<String> = []
    private var accountRef: String?
    private var runtimeGeneration: Int?
    private var readTicket = UUID()

    func alerts(forPeerAccountIdHex peerAccountIdHex: String) -> [PeerPqKeyAlertFfi] {
        PeerPqKeyAlertPresentation.alerts(in: alerts, forPeerAccountIdHex: peerAccountIdHex)
    }

    func alerts(forGroupIdHex groupIdHex: String, memberAccountIds: Set<String> = []) -> [PeerPqKeyAlertFfi] {
        PeerPqKeyAlertPresentation.alerts(
            in: alerts,
            forGroupIdHex: groupIdHex,
            memberAccountIds: memberAccountIds
        )
    }

    func refresh(using appState: AppState) async {
        guard appState.canUseLiveRuntime, let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            clear()
            return
        }
        if accountRef != account || runtimeGeneration != appState.runtimeGeneration {
            clear()
            accountRef = account
            runtimeGeneration = appState.runtimeGeneration
        }
        let ticket = UUID()
        readTicket = ticket
        guard let next = try? await client.peerPqKeyAlerts(accountRef: account),
              readTicket == ticket, matches(appState) else { return }
        alerts = next
    }

    func confirm(_ alert: PeerPqKeyAlertFfi, using appState: AppState) async -> Bool {
        await mutate(alert, using: appState) { client, account in
            try await client.confirmPeerPqKey(
                accountRef: account,
                peerAccountIdHex: alert.accountIdHex,
                observedPqKeyHashHex: alert.observedPqKeyHashHex
            )
        }
    }

    func dismiss(_ alert: PeerPqKeyAlertFfi, using appState: AppState) async -> Bool {
        await mutate(alert, using: appState) { client, account in
            try await client.dismissPeerPqKeyAlert(
                accountRef: account,
                peerAccountIdHex: alert.accountIdHex,
                observedPqKeyHashHex: alert.observedPqKeyHashHex
            )
        }
    }

    /// Pure scope check ensuring a queued confirm/dismiss only executes when
    /// the alert still belongs to the currently loaded account/runtime and is
    /// still present in the displayed list.
    nonisolated static func canMutate(
        alert: PeerPqKeyAlertFfi,
        in alerts: [PeerPqKeyAlertFfi],
        capturedAccountRef: String?,
        capturedRuntimeGeneration: Int?,
        activeAccountRef: String?,
        currentRuntimeGeneration: Int,
        canUseLiveRuntime: Bool
    ) -> Bool {
        guard canUseLiveRuntime,
              let capturedAccountRef,
              capturedAccountRef == activeAccountRef,
              capturedRuntimeGeneration == currentRuntimeGeneration
        else { return false }
        return alerts.contains(alert)
    }

    private func mutate(
        _ alert: PeerPqKeyAlertFfi,
        using appState: AppState,
        operation: @MainActor (MarmotClient, String) async throws -> Void
    ) async -> Bool {
        guard Self.canMutate(
            alert: alert,
            in: alerts,
            capturedAccountRef: accountRef,
            capturedRuntimeGeneration: runtimeGeneration,
            activeAccountRef: appState.activeAccountRef,
            currentRuntimeGeneration: appState.runtimeGeneration,
            canUseLiveRuntime: appState.canUseLiveRuntime
        ), let account = accountRef else { return false }
        let id = PeerPqKeyAlertPresentation.alertID(alert)
        guard !busyAlertIDs.contains(id) else { return false }
        busyAlertIDs.insert(id)
        defer { busyAlertIDs.remove(id) }
        do {
            let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            try await operation(lease.client, account)
        } catch {
            if matches(appState) {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn’t update key alert"), error: error))
            }
            return false
        }
        guard matches(appState) else { return true }
        await refresh(using: appState)
        return true
    }

    func clear() {
        alerts = []
        accountRef = nil
        runtimeGeneration = nil
        readTicket = UUID()
    }

    private func matches(_ appState: AppState) -> Bool {
        appState.canUseLiveRuntime && appState.activeAccountRef == accountRef
            && appState.runtimeGeneration == runtimeGeneration
    }
}

/// One peer post-quantum key-change banner shown in a conversation's recovery
/// area, with explicit confirmation and dismissal actions.
struct PeerPqKeyAlertBanner: View {
    let alert: PeerPqKeyAlertFfi
    let peerName: String
    let isBusy: Bool
    let onConfirm: () -> Void
    let onDismiss: () -> Void

    @State private var showingConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "key.slash")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(PeerPqKeyAlertPresentation.title(for: alert, peerName: peerName))
                        .font(.subheadline.weight(.semibold))
                    Text(PeerPqKeyAlertPresentation.message(for: alert, peerName: peerName))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fingerprint = PeerPqKeyAlertPresentation.shortKeyFingerprint(alert.observedPqKeyHashHex) {
                        Text(L10n.formatted("Observed key: %@", fingerprint))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 12) {
                Button(PeerPqKeyAlertPresentation.confirmActionTitle(for: alert)) {
                    showingConfirmation = true
                }
                .font(.footnote.weight(.semibold))
                .disabled(isBusy)
                Button("Dismiss", action: onDismiss)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .disabled(isBusy)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .alert(
            PeerPqKeyAlertPresentation.title(for: alert, peerName: peerName),
            isPresented: $showingConfirmation
        ) {
            Button(PeerPqKeyAlertPresentation.confirmActionTitle(for: alert), action: onConfirm)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(PeerPqKeyAlertPresentation.confirmDialogMessage(for: alert, peerName: peerName))
        }
    }
}
