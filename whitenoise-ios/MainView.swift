import SwiftUI

/// Main app shell once at least one identity exists. A single Chats stack;
/// Settings and account switching are reached from the top-left avatar,
/// matching the Messages-app shape (no bottom tab bar).
struct MainView: View {
    @Environment(AppState.self) private var appState
    @State private var presentedCompromiseModal: DeviceLinkStore.CompromiseWarningModal?

    var body: some View {
        // ChatsListView owns its own NavigationStack so it can drive
        // programmatic navigation (e.g. into a freshly created chat).
        ChatsListView()
            .sheet(item: Binding(
                get: { appState.pendingProfile },
                set: { if $0 == nil { appState.clearPendingProfile() } }
            )) { link in
                ProfileView(npub: link.npub)
                    .appAppearance()
            }
            // Link requests present themselves here, over any pushed screen.
            .sheet(item: Binding(
                get: { appState.deviceLinks.sheet },
                set: { if $0 == nil { appState.deviceLinks.sheetDismissed() } }
            ), onDismiss: {
                appState.deviceLinks.presentPendingLinkStoppedAlert()
            }) { sheet in
                Group {
                    switch sheet {
                    case .approve(let promptID): DeviceLinkApprovalView(promptID: promptID)
                    case .linkThisDevice: NewDeviceLinkView()
                    case .addDevice: AddDeviceView()
                    }
                }
                .appAppearance()
            }
            .sheet(item: Binding<DeviceLinkStore.CompromiseWarningModal?>(
                get: {
                    guard !appState.blocksAccountWork, appState.pendingProfile == nil else { return nil }
                    return appState.deviceLinks.pendingCompromiseModal(for: appState)
                },
                set: { next in
                    if next == nil, let dismissed = presentedCompromiseModal {
                        appState.deviceLinks.markCompromiseModalSeen(
                            accountIdHex: dismissed.accountIdHex,
                            itemKeys: dismissed.itemKeys
                        )
                        presentedCompromiseModal = nil
                    }
                }
            ), onDismiss: {
                presentedCompromiseModal = nil
            }) { modal in
                CompromiseWarningSheet(modal: modal)
                    .onAppear { presentedCompromiseModal = modal }
                    .appAppearance()
            }
            .alert("Link Stopped", isPresented: Binding(
                get: { appState.deviceLinks.showsLinkStoppedAlert },
                set: { if !$0 { appState.deviceLinks.dismissLinkStoppedAlert() } }
            )) {
                Button("OK") { appState.deviceLinks.dismissLinkStoppedAlert() }
            } message: {
                Text("The link was stopped. If you didn’t start it, someone else may have your private key. Review sign-ins in Settings → Devices.")
            }
            .task(id: "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntime)") {
                await appState.deviceLinks.refresh(using: appState)
            }
    }
}
