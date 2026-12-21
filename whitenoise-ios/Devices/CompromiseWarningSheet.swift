import MarmotKit
import SwiftUI

/// One-time interrupting guidance modal shown over the main shell when MDK
/// reports a new key-compromise warning item for the active account.
/// "Not Now" closes the modal while keeping the red Chats banner and Devices
/// warning intact; "Hide on This Device" calls MDK's `dismissCompromiseWarning`.
struct CompromiseWarningSheet: View {
    let modal: DeviceLinkStore.CompromiseWarningModal

    @Environment(AppState.self) private var appState
    @State private var isHiding = false
    @State private var errorMessage: String?

    private var store: DeviceLinkStore { appState.deviceLinks }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)

                    Text("Someone else may have your private key")
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(modal.items.enumerated()), id: \.offset) { _, item in
                            Text(CompromiseWarningPresentation.detail(item))
                                .font(.body)
                        }
                    }

                    Text(CompromiseWarningPresentation.explainer)
                        .font(.body)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(CompromiseWarningPresentation.stepsTitle)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(CompromiseWarningPresentation.steps.enumerated()), id: \.offset) { _, step in
                            Text(step)
                                .font(.body)
                        }
                    }

                    Text(CompromiseWarningPresentation.hideFootnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    VStack(spacing: 10) {
                        WNButton(title: "Review Devices", emphasis: .primary, size: .large) {
                            store.markCompromiseModalSeen(
                                accountIdHex: modal.accountIdHex,
                                itemKeys: modal.itemKeys
                            )
                            if appState.activeAccount?.accountIdHex == modal.accountIdHex,
                               appState.runtimeGeneration == modal.runtimeGeneration {
                                appState.presentDevicesForActiveAccount()
                            }
                        }
                        .disabled(isHiding)

                        WNButton(
                            title: "Hide on This Device",
                            emphasis: .secondary,
                            size: .large,
                            isLoading: isHiding
                        ) {
                            hideOnThisDevice()
                        }
                        .disabled(isHiding)
                    }
                    .padding(.top, 4)
                }
                .padding(20)
            }
            .localizedNavigationTitle("Security Warning")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now") {
                        store.markCompromiseModalSeen(
                            accountIdHex: modal.accountIdHex,
                            itemKeys: modal.itemKeys
                        )
                    }
                    .disabled(isHiding)
                }
            }
        }
    }

    private func hideOnThisDevice() {
        guard !isHiding else { return }
        let expectedAccountIdHex = modal.accountIdHex
        let expectedRuntimeGeneration = modal.runtimeGeneration
        let displayedItemKeys = modal.itemKeys
        isHiding = true
        errorMessage = nil
        Task {
            defer { isHiding = false }
            do {
                try await store.dismissCompromiseWarning(
                    expectedAccountIdHex: expectedAccountIdHex,
                    expectedRuntimeGeneration: expectedRuntimeGeneration,
                    itemKeys: displayedItemKeys,
                    using: appState
                )
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }
}
