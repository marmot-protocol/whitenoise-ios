import SwiftUI
import MarmotKit

struct GroupRejoinSelection: Identifiable {
    let id = UUID()
    let offer: GroupRejoinInvitationFfi
    let authorName: String
    let authorIdentity: String

    @MainActor
    static func make(for offer: GroupRejoinInvitationFfi, using appState: AppState) -> Self {
        Self(
            offer: offer,
            authorName: appState.displayName(forAccountIdHex: offer.welcomerAccountIdHex),
            authorIdentity: (try? appState.currentMarmotClient())?.npub(accountIdHex: offer.welcomerAccountIdHex)
                ?? offer.welcomerAccountIdHex
        )
    }
}

extension View {
    func groupRejoinInvitationSheet(
        selection: Binding<GroupRejoinSelection?>,
        model: GroupRecoveryModel,
        appState: AppState,
        onRejoined: @escaping () async -> Void
    ) -> some View {
        self
            .onChange(of: appState.activeAccountRef) { selection.wrappedValue = nil }
            .onChange(of: appState.runtimeGeneration) { selection.wrappedValue = nil }
            .sheet(item: selection) { selected in
                NavigationStack {
                    Form {
                        Section("Invited by") {
                            Text(selected.authorName)
                            Text(selected.authorIdentity)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        Section {
                            Text("Rejoining replaces this device’s current group state with the invited copy. Your saved message history is kept.")
                            Text("Only rejoin if you trust this invitation. A newer group version alone does not make it trustworthy.")
                        }
                        Section {
                            Button("Rejoin Group") {
                                Task {
                                    let succeeded = await model.decide(selected.offer, confirm: true, using: appState)
                                    selection.wrappedValue = nil
                                    if succeeded { await onRejoined() }
                                }
                            }
                            Button("Decline Invitation", role: .destructive) {
                                Task {
                                    _ = await model.decide(selected.offer, confirm: false, using: appState)
                                    selection.wrappedValue = nil
                                }
                            }
                        }
                        .disabled(model.isBusy)
                    }
                    .navigationTitle("Rejoin Group?")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { selection.wrappedValue = nil }.disabled(model.isBusy)
                        }
                    }
                    .interactiveDismissDisabled(model.isBusy)
                }
                .appAppearance()
            }
    }
}

struct GroupRecoveryView: View {
    @Environment(AppState.self) private var appState
    let model: GroupRecoveryModel
    let groupID: String
    let onRejoined: () async -> Void
    @State private var selection: GroupRejoinSelection?

    var body: some View {
        let peerAlerts = appState.peerPqKeyAlerts.alerts(forGroupIdHex: groupID)
        let showsContent = model.hasContent || !peerAlerts.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            if model.reinitSuccessorNotReceived {
                ReinitSuccessorNotReceivedBanner(
                    isDismissing: model.isDismissingReinitNotice,
                    error: model.reinitDismissError
                ) {
                    Task {
                        await model.dismissReinitSuccessorNotice(using: appState, groupID: groupID)
                        await onRejoined()
                    }
                }
            }
            ForEach(peerAlerts, id: \.self) { alert in
                let alertID = PeerPqKeyAlertPresentation.alertID(alert)
                PeerPqKeyAlertBanner(
                    alert: alert,
                    peerName: appState.displayName(forAccountIdHex: alert.accountIdHex),
                    isBusy: appState.peerPqKeyAlerts.busyAlertIDs.contains(alertID),
                    onConfirm: {
                        Task { _ = await appState.peerPqKeyAlerts.confirm(alert, using: appState) }
                    },
                    onDismiss: {
                        Task { _ = await appState.peerPqKeyAlerts.dismiss(alert, using: appState) }
                    }
                )
            }
            if let arriving = HistoryImportPresentation.arrivingNotice(appState.deviceLinks.historyImports[groupID]) {
                HistoryImportArrivingBanner(message: arriving)
            }
            if let reason = model.setAsideReason {
                SetAsideChatBanner(reason: reason, isRepairing: model.isRepairing, error: model.repairError) {
                    Task {
                        if await model.repair(using: appState, groupID: groupID) { await onRejoined() }
                    }
                }
            }
            if model.syncParked {
                GroupSyncParkedBanner(isRetrying: model.isRetryingSync, error: model.syncRetryError) {
                    Task { await model.retrySync(using: appState, groupID: groupID) }
                }
            }
            if !model.refusedRelays.isEmpty {
                GroupCommitRefusalBanner(
                    message: GroupCommitRefusalPresentation.message(for: model.refusedRelays),
                    isDismissing: model.isDismissingRefusal,
                    error: model.refusalDismissError
                ) {
                    Task { await model.dismissRefusal(using: appState, groupID: groupID) }
                }
            }
            if model.showsSiblingRecoveryBanner {
                SiblingChatRecoveryBanner(
                    status: model.status?.siblingRecovery,
                    activeAction: model.activeSiblingResyncAction,
                    error: model.siblingResyncError,
                    errorAction: model.siblingResyncErrorAction,
                    onConfirm: {
                        Task { _ = await model.confirmSiblingResync(using: appState, groupID: groupID) }
                    },
                    onCancel: {
                        Task { _ = await model.cancelSiblingResync(using: appState, groupID: groupID) }
                    }
                )
            }
            if let status = model.status {
                if status.historyMayBeIncomplete, !status.historyNoticeIds.isEmpty {
                    HistoryNoticeBanner(
                        message: HistoryNoticePresentation.groupMessage(
                            noticeIDs: status.historyNoticeIds,
                            notices: appState.historyNotices.notices
                        ),
                        isDismissing: !appState.historyNotices.dismissing.isDisjoint(with: status.historyNoticeIds)
                    ) {
                        Task {
                            _ = await appState.historyNotices.dismiss(status.historyNoticeIds, using: appState)
                            await model.refresh(using: appState, groupID: groupID)
                        }
                    }
                }
                if status.automaticRecoveryFailed {
                    Label("Unable to restore group synchronization.", systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                        .foregroundStyle(.orange)
                }
                if status.pendingReinvites > 0 {
                    Text("Some invitations are being retried automatically.")
                }
                if status.failedReinvites > 0 {
                    Text("Some invitations could not be restored. Invite those people again from Group Details.")
                        .foregroundStyle(.orange)
                }
                ForEach(status.rejoinInvitations, id: \.welcomeIdHex) { offer in
                    Button {
                        selection = GroupRejoinSelection.make(for: offer, using: appState)
                    } label: {
                        Label("Review Rejoin Invitation", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.secondary)
                Button("Retry") { Task { await model.refresh(using: appState, groupID: groupID) } }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(showsContent ? 12 : 0)
        .groupRejoinInvitationSheet(
            selection: $selection,
            model: model,
            appState: appState,
            onRejoined: onRejoined
        )
    }
}

/// Progress or result of repairing this chat from another linked device.
struct SiblingChatRecoveryStatusContent: View {
    let status: SiblingChatRecoveryStatusFfi?
    let activeAction: SiblingChatRecoveryPresentation.Action?
    let error: String?
    let errorAction: SiblingChatRecoveryPresentation.Action?

    var body: some View {
        if let content = SiblingChatRecoveryPresentation.content(
            status: status,
            activeAction: activeAction,
            error: error,
            errorAction: errorAction
        ) {
            HStack(alignment: .top, spacing: 10) {
                leadingIcon(content: content)
                VStack(alignment: .leading, spacing: 4) {
                    Text(content.title)
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(content.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = content.missingOwnMessagesNote {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func leadingIcon(content: SiblingChatRecoveryPresentation.Content) -> some View {
        if content.isError {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        } else if content.isInProgress {
            ProgressView()
                .controlSize(.small)
                .padding(.top, 2)
                .accessibilityHidden(true)
        } else {
            switch content.tone {
            case .success:
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            case .neutral:
                Image(systemName: status?.state == .cancelled ? "xmark.circle" : "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            case .warning:
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            case .inProgress:
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct SiblingChatRecoveryBanner: View {
    @Environment(AppState.self) private var appState
    let status: SiblingChatRecoveryStatusFfi?
    let activeAction: SiblingChatRecoveryPresentation.Action?
    let error: String?
    let errorAction: SiblingChatRecoveryPresentation.Action?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var showingGrantConfirmation = false

    private var showsGrantActions: Bool {
        status.map(SiblingChatRecoveryPresentation.display(for:))?.leadsToGrantConfirmation == true
    }

    private var isBusy: Bool { activeAction != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SiblingChatRecoveryStatusContent(
                status: status,
                activeAction: activeAction,
                error: error,
                errorAction: errorAction
            )
            if showsGrantActions {
                HStack(spacing: 12) {
                    Button(SiblingChatRecoveryPresentation.confirmActionTitle) {
                        showingGrantConfirmation = true
                    }
                    .font(.footnote.weight(.semibold))
                    .disabled(isBusy)
                    Button("Cancel", action: onCancel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .disabled(isBusy)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .onChange(of: status?.state) { _, next in
            if next != .awaitingGrantConfirmation { showingGrantConfirmation = false }
        }
        .onChange(of: appState.activeAccountRef) { showingGrantConfirmation = false }
        .onChange(of: appState.runtimeGeneration) { showingGrantConfirmation = false }
        .alert(
            SiblingChatRecoveryPresentation.grantConfirmationTitle,
            isPresented: $showingGrantConfirmation
        ) {
            Button(SiblingChatRecoveryPresentation.confirmActionTitle, action: onConfirm)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                SiblingChatRecoveryPresentation.grantConfirmationMessage(
                    deliveryUnverified: status?.deliveryUnverified == true
                )
            )
        }
    }
}

/// A chat MDK set aside because it couldn't load it. New messages are kept but
/// not shown until Retry, or a restart, brings the chat back.
struct SetAsideChatBanner: View {
    let reason: AppGroupHydrationQuarantineReasonFfi
    let isRepairing: Bool
    let error: String?
    let onRetry: () -> Void

    private var offersRetry: Bool { QuarantinedGroupPresentation.reason(reason).allowsRetry }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(offersRetry ? L10n.string("New messages can’t be shown yet") : L10n.string("Restart White Noise"))
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(error ?? message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if offersRetry {
                Button(action: onRetry) {
                    if isRepairing {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(Text("Retrying"))
                    } else {
                        Text("Retry")
                    }
                }
                .font(.footnote.weight(.semibold))
                .disabled(isRepairing)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var message: String {
        offersRetry
            ? L10n.string("This device couldn’t load the chat. New messages are being kept and will appear once it’s repaired.")
            : L10n.string("A chat couldn't return to its latest state. Restart the app to restore it.")
    }
}

/// A chat whose sync MDK stopped retrying. Sends stay queued until it resumes,
/// either on new activity from another member or an explicit Retry.
struct GroupSyncParkedBanner: View {
    let isRetrying: Bool
    let error: String?
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("This chat stopped syncing")
                    .font(.subheadline.weight(.semibold))
                Text(error ?? L10n.string("Messages you send will wait until it catches up."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action: onRetry) {
                if isRetrying {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Retrying"))
                } else {
                    Text("Retry")
                }
            }
            .font(.footnote.weight(.semibold))
            .disabled(isRetrying)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Wording for relays that refused one of this device's confirmed group
/// changes for good. MDK won't deliver the change there.
nonisolated enum GroupCommitRefusalPresentation {
    static func message(for refused: [GroupCommitRefusedRelayFfi]) -> String {
        let tooLarge = !refused.isEmpty && refused.allSatisfy { $0.cause == .tooLarge }
        if refused.count == 1, let host = AccountSetupRelayFindingPresentation.host(refused[0].relayUrl) {
            return tooLarge
                ? L10n.formatted("%@ refused a group change you made because it was too large. Members who use only that relay may not get it.", host)
                : L10n.formatted("%@ refused a group change you made. Members who use only that relay may not get it.", host)
        }
        let count = Int64(refused.count)
        return tooLarge
            ? L10n.plural("%lld relays refused a group change you made because it was too large. Members who use only those relays may not get it.", count)
            : L10n.plural("%lld relays refused a group change you made. Members who use only those relays may not get it.", count)
    }
}

/// A group relay refused one of this device's confirmed changes for good.
/// Dismissing acknowledges it in MDK, which then allows group changes again.
struct GroupCommitRefusalBanner: View {
    let message: String
    let isDismissing: Bool
    let error: String?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Group change refused")
                    .font(.subheadline.weight(.semibold))
                Text(error ?? message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                if isDismissing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Dismiss"))
                } else {
                    Text("Dismiss")
                }
            }
            .font(.footnote.weight(.semibold))
            .disabled(isDismissing)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Banner shown when a chat upgraded to post-quantum encryption (ReInit),
/// but the successor group did not arrive in time.
struct ReinitSuccessorNotReceivedBanner: View {
    let isDismissing: Bool
    let error: String?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Upgraded chat didn’t arrive")
                    .font(.subheadline.weight(.semibold))
                Text(
                    error ?? L10n.string(
                        "This chat upgraded to quantum-safe encryption, but the updated chat didn’t arrive. Your saved history stays read-only."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                if isDismissing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Dismiss"))
                } else {
                    Text("Dismiss")
                }
            }
            .font(.footnote.weight(.semibold))
            .disabled(isDismissing)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

#Preview("Group change refused") {
    VStack(spacing: 12) {
        GroupCommitRefusalBanner(
            message: "relay.example refused a group change you made because it was too large. Members who use only that relay may not get it.",
            isDismissing: false, error: nil
        ) {}
        GroupCommitRefusalBanner(message: "", isDismissing: true, error: nil) {}
    }
    .padding()
}

#Preview("Set aside") {
    VStack(spacing: 12) {
        SetAsideChatBanner(reason: .openMlsLoadFailed, isRepairing: false, error: nil) {}
        SetAsideChatBanner(reason: .openMlsLoadFailed, isRepairing: true, error: nil) {}
        SetAsideChatBanner(reason: .openMlsLoadFailed, isRepairing: false,
                           error: "The repair didn’t work. New messages are still being kept.") {}
        SetAsideChatBanner(reason: .rewindRestoreFailed, isRepairing: false, error: nil) {}
    }
    .padding()
}

#Preview("Stopped syncing") {
    VStack(spacing: 12) {
        GroupSyncParkedBanner(isRetrying: false, error: nil) {}
        GroupSyncParkedBanner(isRetrying: true, error: nil) {}
        GroupSyncParkedBanner(isRetrying: false, error: "Couldn’t retry syncing. Try again.") {}
    }
    .padding()
}
