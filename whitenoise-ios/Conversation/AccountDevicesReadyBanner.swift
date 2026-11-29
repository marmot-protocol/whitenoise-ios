import SwiftUI

/// Persistent admin nudge pinned below the conversation header once every
/// member's app supports linked devices. Dismissing hides it for a cooldown
/// period while keeping the option available in Group Info.
struct AccountDevicesReadyBanner: View {
    let isDirectMessage: Bool
    let isEnabling: Bool
    let onTurnOn: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "laptopcomputer.and.iphone")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ready for linked devices")
                        .font(.subheadline.weight(.semibold))
                    Text(
                        isDirectMessage
                            ? "Both of you updated. Turn it on to sync this chat across your devices."
                            : "Everyone updated. Turn it on so members can add their other devices."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: onTurnOn) {
                    if isEnabling {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(Text("Turning on linked devices…"))
                    } else {
                        Text("Turn On")
                            .font(.footnote.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isEnabling)
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.top, -10)
            .padding(.trailing, -10)
            .disabled(isEnabling)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
