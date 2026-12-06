import MarmotKit
import SwiftUI

/// The seven emoji both devices show while linking. People compare the
/// pictures; MDK's English description is the caption and the spoken label.
struct DeviceLinkCodeView: View {
    let code: [DeviceLinkEmojiFfi]

    @ScaledMetric(relativeTo: .largeTitle) private var emojiSize: CGFloat = 40
    @ScaledMetric(relativeTo: .caption) private var cellWidth: CGFloat = 68

    var body: some View {
        // Always four over three, left to right, as every White Noise app
        // draws it, so two screens can be compared line by line. A narrow
        // screen or larger text shrinks the cells instead of moving emoji
        // to another line.
        DeviceLinkCodeGridLayout(idealCellWidth: cellWidth) {
            ForEach(Array(code.enumerated()), id: \.offset) { index, item in
                VStack(spacing: 4) {
                    Text(verbatim: item.emoji)
                        .font(.system(size: emojiSize))
                        .lineLimit(1)
                        .minimumScaleFactor(0.3)
                    Text(verbatim: item.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: item.description))
                .accessibilityValue(Text(L10n.formatted("%lld of %lld", Int64(index + 1), Int64(code.count))))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .screenCaptureExcluded()
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Emoji to compare"))
    }
}

/// Lays the code out four to a row, with the last row centered, at one cell
/// width shared by every row: the ideal width, or less when four of those do
/// not fit across.
struct DeviceLinkCodeGridLayout: Layout {
    nonisolated static let columns = 4
    nonisolated static let columnSpacing: CGFloat = 8
    nonisolated static let rowSpacing: CGFloat = 16

    var idealCellWidth: CGFloat

    /// The width each cell gets when the grid may be `available` points wide.
    nonisolated static func cellWidth(ideal: CGFloat, available: CGFloat?) -> CGFloat {
        guard let available, available.isFinite else { return ideal }
        let fitted = (available - columnSpacing * CGFloat(columns - 1)) / CGFloat(columns)
        return max(0, min(ideal, fitted))
    }

    /// How many cells each row holds for `count` cells.
    nonisolated static func rowCounts(_ count: Int) -> [Int] {
        stride(from: 0, to: count, by: columns).map { min(columns, count - $0) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = Self.cellWidth(ideal: idealCellWidth, available: proposal.width)
        let heights = rowHeights(subviews, cellWidth: width)
        let rows = CGFloat(heights.count)
        let height = heights.reduce(0, +) + Self.rowSpacing * max(0, rows - 1)
        let columns = CGFloat(min(Self.columns, subviews.count))
        return CGSize(width: width * columns + Self.columnSpacing * max(0, columns - 1), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = Self.cellWidth(ideal: idealCellWidth, available: bounds.width)
        let heights = rowHeights(subviews, cellWidth: width)
        var index = 0
        var y = bounds.minY
        for (row, count) in Self.rowCounts(subviews.count).enumerated() {
            let rowWidth = width * CGFloat(count) + Self.columnSpacing * CGFloat(count - 1)
            var x = bounds.midX - rowWidth / 2
            for _ in 0..<count {
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: heights[row])
                )
                x += width + Self.columnSpacing
                index += 1
            }
            y += heights[row] + Self.rowSpacing
        }
    }

    private func rowHeights(_ subviews: Subviews, cellWidth: CGFloat) -> [CGFloat] {
        let cell = ProposedViewSize(width: cellWidth, height: nil)
        return stride(from: 0, to: subviews.count, by: Self.columns).map { start in
            subviews[start..<min(start + Self.columns, subviews.count)]
                .map { $0.sizeThatFits(cell).height }
                .max() ?? 0
        }
    }
}

/// A large symbol over a title and explanation, for the steps of a link.
struct DeviceLinkStatusHeader: View {
    let systemImage: String
    var tint: Color = .accentColor
    let title: String
    let message: String?
    var showsProgress = false

    var body: some View {
        VStack(spacing: 12) {
            if showsProgress {
                ProgressView()
                    .controlSize(.large)
                    .frame(height: 56)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 48, weight: .regular))
                    .foregroundStyle(tint)
                    .frame(height: 56)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
