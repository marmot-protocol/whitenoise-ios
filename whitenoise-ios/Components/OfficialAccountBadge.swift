import SwiftUI

/// High-contrast monochrome capsule identifying canonical official White Noise
/// accounts (White Noise and White Noise Support). Distinct from the muted
/// secondary NIP-05 address verification indicator in both visual treatment
/// (inverted accent capsule with "Official" label) and VoiceOver wording.
struct OfficialAccountBadge: View {
    nonisolated enum Style: Equatable {
        case regular
        case compact

        var horizontalPadding: CGFloat {
            switch self {
            case .regular: 8
            case .compact: 6
            }
        }

        var verticalPadding: CGFloat {
            switch self {
            case .regular: 3
            case .compact: 2
            }
        }

        var contentSpacing: CGFloat {
            switch self {
            case .regular: 4
            case .compact: 3
            }
        }

        var font: Font {
            switch self {
            case .regular: .caption.weight(.semibold)
            case .compact: .caption2.weight(.semibold)
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .regular: "officialAccount.badge"
            case .compact: "officialAccount.badge.compact"
            }
        }
    }

    nonisolated static let systemImageName = "checkmark.seal.fill"
    /// Caps pill growth so longer localized labels (e.g. `Официальный`, `Offiziell`)
    /// stay readable without overflowing narrow rows alongside avatars at AX5.
    nonisolated static let maximumDynamicType: DynamicTypeSize = .accessibility2

    nonisolated static var label: String {
        L10n.string("Official")
    }

    nonisolated static var accessibilityLabel: String {
        L10n.string("Official verified account")
    }

    nonisolated static func background(for colorScheme: ColorScheme) -> Color {
        WNBadge.Metrics.accent(for: colorScheme)
    }

    @Environment(\.colorScheme) private var colorScheme
    var style: Style = .regular

    var body: some View {
        HStack(spacing: style.contentSpacing) {
            Image(systemName: Self.systemImageName)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(Self.label)
                .lineLimit(1)
        }
        .font(style.font)
        .foregroundStyle(WNNeutralAccent.foreground)
        .padding(.horizontal, style.horizontalPadding)
        .padding(.vertical, style.verticalPadding)
        .background(Capsule().fill(Self.background(for: colorScheme)))
        .dynamicTypeSize(...Self.maximumDynamicType)
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel)
        .accessibilityIdentifier(style.accessibilityIdentifier)
    }
}

#Preview("OfficialAccountBadge — Light") {
    VStack(spacing: 12) {
        OfficialAccountBadge(style: .regular)
        OfficialAccountBadge(style: .compact)
    }
    .padding()
    .background(Color(uiColor: .systemBackground))
}

#Preview("OfficialAccountBadge — Dark") {
    VStack(spacing: 12) {
        OfficialAccountBadge(style: .regular)
        OfficialAccountBadge(style: .compact)
    }
    .padding()
    .background(Color(uiColor: .systemBackground))
    .preferredColorScheme(.dark)
}
