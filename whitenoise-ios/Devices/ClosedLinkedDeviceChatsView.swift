import MarmotKit
import SwiftUI

/// Lists this device's chats that can't add linked devices yet, grouped by
/// whether this account can turn them on now, whether they wait on an admin or
/// member updates, or whether they hit the device limit / relay constraints.
struct ClosedLinkedDeviceChatsView: View {
    @Environment(AppState.self) private var appState
    @State private var presentedRows: [PresentedChatRowFfi] = []
    @State private var enablingGroupId: String?
    @State private var enableTask: Task<Void, Never>?
    @State private var pendingTurnOnRow: ClosedLinkedDeviceChatRow?
    @State private var errorMessage: String?
    @State private var showHowItWorks = false
    @State private var advisoryPrompter = GroupChangeAdvisoryPrompter()

    private var store: DeviceLinkStore { appState.deviceLinks }

    private var sections: [ClosedLinkedDeviceChatSection] {
        let metadata = ClosedLinkedDeviceChatPresentation.chatMetadata(from: presentedRows) {
            appState.contactNickname(forAccountIdHex: $0)
        }
        return ClosedLinkedDeviceChatPresentation.sections(
            from: store.closedLinkedDeviceChats,
            titlesByGroupId: metadata.titlesByGroupId,
            archivedGroupIds: metadata.archivedGroupIds
        )
    }

    var body: some View {
        let sections = self.sections
        return Group {
            if sections.isEmpty {
                ContentUnavailableView(
                    "All Chats Ready",
                    systemImage: "checkmark.circle",
                    description: Text("All of your chats on this device can add your linked devices.")
                )
            } else {
                Form {
                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    }

                    ForEach(sections) { section in
                        Section {
                            ForEach(section.rows) { row in
                                chatRow(row)
                            }
                        } header: {
                            Text(section.bucket.header)
                        } footer: {
                            Text(section.bucket.footer)
                        }
                    }
                }
            }
        }
        .localizedNavigationTitle("Chats Not Syncing")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showHowItWorks = true
                } label: {
                    Image(systemName: "info.circle")
                }
                .accessibilityLabel(Text("How Multi-Device Chats Work"))
            }
        }
        .refreshable {
            await store.refresh(using: appState)
            await loadChatTitles()
        }
        .task(id: "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(store.closedLinkedDeviceChats.map(\.groupIdHex).joined(separator: ","))") {
            await loadChatTitles()
        }
        .sheet(isPresented: $showHowItWorks) {
            LinkedDevicesChatSyncInfoSheet(closedChats: store.chatsClosedToLinkedDevices)
                .appAppearance()
        }
        .alert(
            "Turn On Linked Devices Now?",
            isPresented: Binding(
                get: { pendingTurnOnRow != nil },
                set: { if !$0 { pendingTurnOnRow = nil } }
            ),
            presenting: pendingTurnOnRow
        ) { row in
            Button("Turn On Now") {
                enableTask?.cancel()
                enableTask = Task { await enableAccountDevices(for: row) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(L10n.formatted(
                "Linked devices will turn on automatically in %@ soon, or you can turn them on right now. This can’t be turned off.",
                row.title
            ))
        }
        .groupChangeAdvisoryAlert(advisoryPrompter)
        .onDisappear {
            enableTask?.cancel()
            enableTask = nil
            advisoryPrompter.cancelPending()
        }
    }

    private func chatRow(_ row: ClosedLinkedDeviceChatRow) -> some View {
        HStack(spacing: 12) {
            Button {
                appState.presentChat(groupIdHex: row.groupIdHex)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.title)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if row.isArchived {
                            Text("Archived")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(row.subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if row.canTurnOnDirectly {
                Button {
                    pendingTurnOnRow = row
                } label: {
                    if enablingGroupId == row.groupIdHex {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Turn On Now")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(enablingGroupId != nil)
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func loadChatTitles() async {
        guard let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            return
        }
        let generation = appState.runtimeGeneration
        guard let snapshot = try? await client.presentedChatList(accountRef: accountRef, includeArchived: true) else {
            return
        }
        guard appState.activeAccountRef == accountRef, appState.runtimeGeneration == generation else {
            return
        }
        let closedIDs = Set(store.closedLinkedDeviceChats.map(\.groupIdHex))
        presentedRows = snapshot.rows.filter { closedIDs.contains($0.row.groupIdHex) }
    }

    private func enableAccountDevices(for row: ClosedLinkedDeviceChatRow) async {
        guard enablingGroupId == nil,
              let accountRef = appState.activeAccountRef else { return }
        enablingGroupId = row.groupIdHex
        errorMessage = nil
        var generation = appState.runtimeGeneration
        defer { enablingGroupId = nil }
        do {
            appState.present(.warning(
                L10n.string("Turning on linked devices…"),
                message: L10n.string("Publishing group update.")
            ))
            let result = try await GroupChangeAdvisoryRetry.perform(
                prompter: advisoryPrompter,
                isCurrent: { appState.activeAccountRef == accountRef },
                runtimeGeneration: { appState.runtimeGeneration },
                client: {
                    generation = appState.runtimeGeneration
                    return try appState.currentMarmotClient()
                },
                accountRef: accountRef,
                groupIdHex: row.groupIdHex
            ) { client in
                try await client.marmot.enableAccountDevices(
                    accountRef: accountRef,
                    groupIdHex: row.groupIdHex
                )
            }
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return }
            let refreshedActivation = try? await appState.currentMarmotClient()
                .marmot
                .accountDevicesActivation(accountRef: accountRef, groupIdHex: row.groupIdHex)
                .activation
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return }
            await store.refresh(using: appState)
            await loadChatTitles()
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return }
            let outcome = AccountDevicesActivationPresentation.enableOutcome(
                disposition: result.summary.acceptDisposition,
                refreshedActivation: refreshedActivation
            )
            if outcome == .confirmed {
                Haptics.success()
            } else {
                Haptics.warning()
            }
            appState.present(outcome.toast)
        } catch {
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return }
            await store.refresh(using: appState)
            guard appState.activeAccountRef == accountRef,
                  appState.runtimeGeneration == generation,
                  !Task.isCancelled else { return }
            if error is GroupChangeAdvisoryDeclined || error is CancellationError { return }
            let message = AccountDevicesActivationPresentation.errorMessage(for: error)
            errorMessage = message
            Haptics.error()
            appState.present(.error(
                L10n.string("Couldn’t turn on linked devices"),
                message: message
            ))
        }
    }
}
