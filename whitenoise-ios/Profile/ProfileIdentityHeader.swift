import SwiftUI

/// Shared identity layout for public profiles, Chat Info, and Share & Connect.
struct ProfileIdentityHeader<Avatar: View>: View {
    let name: String
    let npub: String?
    var profileName: String?
    var nostrAddress: String?
    var isAddressVerified = false
    var isOfficialAccount = false
    var bottomPadding: CGFloat = 14
    var showsIdentityValues = true
    var compactPublicKey = false
    var publicKeyUsesFilledStyle = false
    var avatarDiameter: CGFloat?
    @ViewBuilder let avatar: (CGFloat) -> Avatar

    var body: some View {
        VStack(spacing: 8) {
            profileAvatar
                .accessibilityHidden(true)

            VStack(spacing: 3) {
                nameHeader

                if let profileName {
                    Text(L10n.formatted("Name from profile: %@", profileName))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if showsIdentityValues, let nostrAddress {
                    ProfileAddressValue(address: nostrAddress, isVerified: isAddressVerified)
                }
            }

            if showsIdentityValues {
                ProfilePublicKeyValue(
                    npub: npub, compact: compactPublicKey, usesFilledStyle: publicKeyUsesFilledStyle
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top)
        .padding(.bottom, bottomPadding)
    }

    @ViewBuilder private var nameHeader: some View {
        if isOfficialAccount {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                    OfficialAccountBadge(style: .regular)
                }
                VStack(spacing: 4) {
                    Text(name)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    OfficialAccountBadge(style: .regular)
                }
            }
        } else {
            Text(name)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private var profileAvatar: some View {
        if let avatarDiameter {
            avatar(avatarDiameter)
                .frame(width: avatarDiameter, height: avatarDiameter)
        } else {
            GeometryReader { geometry in
                avatar(geometry.size.width)
            }
            .aspectRatio(1, contentMode: .fit)
            .containerRelativeFrame(.horizontal, count: 3, span: 1, spacing: 0)
        }
    }
}

struct ProfileIdentityValues: View {
    let npub: String?
    var nostrAddress: String?
    var isAddressVerified = false

    var body: some View {
        VStack(spacing: 8) {
            if let nostrAddress {
                ProfileAddressValue(address: nostrAddress, isVerified: isAddressVerified)
            }
            ProfilePublicKeyValue(npub: npub)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ProfilePublicKeyValue: View {
    let npub: String?
    var compact = false
    var usesFilledStyle = false

    var body: some View {
        if let npub {
            CopyableValueChip(
                display: IdentityFormatter.short(npub, head: 14, tail: 4),
                copyValue: npub,
                valueName: L10n.string("npub"),
                compact: compact,
                usesFilledStyle: usesFilledStyle
            )
        }
    }
}

nonisolated enum ProfileAddressDisplay {
    /// Displays root NIP-05 addresses (`_@example.com`) as just the domain
    /// (`example.com`), leaving all other addresses unchanged.
    static func text(for address: String) -> String {
        if address.hasPrefix("_@") {
            let domain = address.dropFirst(2)
            if !domain.isEmpty {
                return String(domain)
            }
        }
        return address
    }
}

private struct ProfileAddressValue: View {
    let address: String
    let isVerified: Bool

    private var displayAddress: String {
        ProfileAddressDisplay.text(for: address)
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(
                displayAddress.count > 38
                    ? "\(displayAddress.prefix(18))…\(displayAddress.suffix(19))"
                    : displayAddress
            )
                .lineLimit(1)
                .truncationMode(.middle)
            if isVerified {
                Image(systemName: "checkmark.seal.fill")
                    .font(.caption.weight(.medium))
                    .accessibilityLabel("Verified address")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(displayAddress)
        .accessibilityValue(isVerified ? Text("Verified address") : Text("Not verified"))
    }
}
