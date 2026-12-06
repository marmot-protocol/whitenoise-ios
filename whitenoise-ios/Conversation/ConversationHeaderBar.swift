import SwiftUI

enum ConversationHeaderMetrics {
    static let controlGap: CGFloat = 16
    static let trailingControlGap: CGFloat = 8
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 6
    static let titleMaximumDynamicType: DynamicTypeSize = .accessibility1

    /// Room the centered title gives up on *both* sides, so it stays on the
    /// bar's midline whichever edge controls are showing and truncates before
    /// it can reach one.
    static func titleInset(controlDiameter: CGFloat, trailingControlCount: Int = 1) -> CGFloat {
        let edgeControls = max(1, trailingControlCount)
        let edgeWidth = CGFloat(edgeControls) * controlDiameter
            + CGFloat(edgeControls - 1) * trailingControlGap
        return edgeWidth + controlGap
    }
}

/// The conversation's in-content top bar: edge controls with the identity
/// cluster on the bar's own midline, the way a navigation bar centers a
/// principal item rather than butting it against the back chevron.
struct ConversationHeaderBar<Title: View>: View {
    let isSelectingMessages: Bool
    let onBack: () -> Void
    let onClose: () -> Void
    var onAgentControls: (() -> Void)? = nil
    var onSelectMessages: (() -> Void)? = nil
    @ViewBuilder var title: Title

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// The edge controls' diameter, capped as `WNIconButton` caps them.
    private var controlDiameter: CGFloat {
        WNChromeDynamicType.scaled(WNSecondaryButtonStyle.Metrics.circleDiameter, at: dynamicTypeSize)
    }

    private var trailingControlCount: Int {
        if isSelectingMessages { return 1 }
        var count = 0
        if onAgentControls != nil { count += 1 }
        if onSelectMessages != nil { count += 1 }
        return max(1, count)
    }

    var body: some View {
        ZStack {
            title
                // A bar title stops growing before the text below it does, so a
                // short name stays whole beside the capped controls.
                .dynamicTypeSize(...ConversationHeaderMetrics.titleMaximumDynamicType)
                .padding(
                    .horizontal,
                    ConversationHeaderMetrics.titleInset(
                        controlDiameter: controlDiameter,
                        trailingControlCount: trailingControlCount
                    )
                )

            // Above the title in z-order: wherever the two still meet, the
            // control keeps the tap.
            HStack(spacing: ConversationHeaderMetrics.controlGap) {
                // Selection owns the header; its only exit is the close button.
                if !isSelectingMessages {
                    WNIconButton(title: "Back", systemImage: "chevron.backward", action: onBack)
                }

                Spacer(minLength: 0)

                if isSelectingMessages {
                    WNIconButton(title: "Close", systemImage: "xmark", action: onClose)
                } else {
                    HStack(spacing: ConversationHeaderMetrics.trailingControlGap) {
                        if let onAgentControls {
                            WNIconButton(
                                title: "Agent controls",
                                systemImage: "slider.horizontal.3",
                                action: onAgentControls
                            )
                        }
                        if let onSelectMessages {
                            Menu {
                                Button(action: onSelectMessages) {
                                    Label("Select Messages", systemImage: "checkmark.circle")
                                }
                                .accessibilityLabel(L10n.string("Select Messages"))
                                .accessibilityHint(L10n.string("Select multiple messages to copy, forward, or delete"))
                            } label: {
                                WNIconMenuLabel(title: "More", systemImage: "ellipsis")
                            }
                            .buttonStyle(.plain)
                            .tint(Color.primary)
                            .accessibilityLabel(L10n.string("More"))
                            .accessibilityHint(L10n.string("Opens conversation options"))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, ConversationHeaderMetrics.horizontalPadding)
        .padding(.vertical, ConversationHeaderMetrics.verticalPadding)
        .frame(maxWidth: .infinity)
    }
}
