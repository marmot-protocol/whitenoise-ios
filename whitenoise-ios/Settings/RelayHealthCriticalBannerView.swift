import SwiftUI

/// Compact critical-only relay health banner shown at the top of
/// `ChatsListView`. Matches `DeviceAttentionBannerView` and routes directly
/// to Settings → Relays.
struct RelayHealthCriticalBannerView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let banner: RelayHealthCriticalBannerPresentation
    let onOpenRelays: () -> Void

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    header
                    Button(banner.actionTitle, action: onOpenRelays)
                        .font(.footnote.weight(.semibold))
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    header
                    Button(banner.actionTitle, action: onOpenRelays)
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chats.relayHealthCriticalBanner")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: banner.title)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: banner.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
