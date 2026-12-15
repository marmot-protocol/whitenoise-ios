import SwiftUI

/// Marks an avatar in an unaccepted invite whose picture loads only on tap.
struct AvatarRevealBadge: View {
    @Environment(\.layoutDirection) private var layoutDirection
    var diameter: CGFloat = 18

    var body: some View {
        Image(systemName: "hand.tap.fill")
            .font(.system(size: diameter * 0.55, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: diameter, height: diameter)
            .background(Color(uiColor: .systemBackground), in: Circle())
            .overlay {
                Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
            }
            .offset(x: layoutDirection == .rightToLeft ? -2 : 2, y: 2)
            .accessibilityHidden(true)
    }
}
