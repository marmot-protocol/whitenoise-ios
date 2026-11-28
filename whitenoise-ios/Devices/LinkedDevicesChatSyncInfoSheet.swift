import SwiftUI

/// Explains why older chats may not appear on a newly linked device yet,
/// without protocol jargon. Reused from Chats banners, the linked empty state,
/// and Settings → Devices.
struct LinkedDevicesChatSyncInfoSheet: View {
    let closedChats: UInt32

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if closedChats > 0 {
                    Section {
                        Label {
                            Text(L10n.plural(
                                "%lld chats on this device can’t add linked devices yet.",
                                Int64(closedChats)
                            ))
                            .font(.subheadline)
                        } icon: {
                            Image(systemName: "laptopcomputer.and.iphone")
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    reasonRow(
                        systemImage: "arrow.down.circle",
                        title: L10n.string("Everyone needs an updated app"),
                        detail: L10n.string("Older chats can’t add linked devices until every member updates to a version of White Noise that supports them.")
                    )
                    reasonRow(
                        systemImage: "person.badge.key",
                        title: L10n.string("A chat admin turns it on"),
                        detail: L10n.string("Once everyone updates, chat admins see a prompt to turn on linked devices. After that, your other devices join automatically.")
                    )
                    reasonRow(
                        systemImage: "bubble.left.and.bubble.right",
                        title: L10n.string("New chats sync right away"),
                        detail: L10n.string("Any new chat you start with updated contacts works across your linked devices from the start.")
                    )
                } header: {
                    Text("How Multi-Device Chats Work")
                }
            }
            .localizedNavigationTitle("Why Aren’t All Chats Here?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func reasonRow(systemImage: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
