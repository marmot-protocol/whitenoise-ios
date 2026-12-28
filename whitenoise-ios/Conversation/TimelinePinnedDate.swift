import SwiftUI

struct TimelineDateHeading: Identifiable, Equatable {
    let id: String
    let day: Date
    let label: String
}

private final class PositionBox {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    var value = TimelineDatePinning.Position.offscreenBelow
}

struct TimelineInlineDateHeader: View {
    let heading: TimelineDateHeading
    let isFirst: Bool
    let viewport: TimelineDateViewport
    @State private var isPassed = false
    @State private var lastPosition = PositionBox()

    var body: some View {
        TimelineDateLabel(label: heading.label)
            .foregroundStyle(.secondary)
            .opacity(isPassed ? 0 : 1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TimelineDatePinning.verticalPadding)
            .accessibilityHidden(isPassed)
            .allowsHitTesting(false)
            .onGeometryChange(for: TimelineDatePinning.Position.self) { geometry in
                let frame = geometry.frame(in: .scrollView)
                return TimelineDatePinning.position(
                    minY: frame.minY, height: frame.height,
                    viewportHeight: geometry.bounds(of: .scrollView)?.height ?? .infinity,
                    isFirst: isFirst
                )
            } action: { updated in
                lastPosition.value = updated
                let nextPassed = updated == .passed
                if nextPassed != isPassed {
                    isPassed = nextPassed
                }
                viewport.set(updated, for: heading.id)
            }
            .onAppear { viewport.set(lastPosition.value, for: heading.id) }
            .onDisappear { viewport.set(nil, for: heading.id) }
    }
}

/// The day header owning the topmost visible row. Observed only by the pinned
/// date, so a row scrolling past does not rebuild the conversation.
@MainActor
@Observable
final class TimelineDateViewport {
    var headerID: String?
    private(set) var positions: [String: TimelineDatePinning.Position] = [:]

    // Lazy rows can enter and leave independently. Each heading owns its measurement
    // until disappearance, even when a sibling is the last child to update.
    func set(_ position: TimelineDatePinning.Position?, for id: String) {
        if positions[id] != position { positions[id] = position }
    }
}

struct TimelinePinnedDateModifier: ViewModifier {
    let orderedHeaderIDs: [String]
    let headingsByID: [String: TimelineDateHeading]
    let indexByHeaderID: [String: Int]
    let dimsForSearch: Bool
    let viewport: TimelineDateViewport

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                TimelinePinnedDateOverlay(
                    orderedHeaderIDs: orderedHeaderIDs,
                    headingsByID: headingsByID,
                    indexByHeaderID: indexByHeaderID,
                    dimsForSearch: dimsForSearch,
                    viewport: viewport
                )
            }
    }
}

private struct TimelinePinnedDateOverlay: View {
    let orderedHeaderIDs: [String]
    let headingsByID: [String: TimelineDateHeading]
    let indexByHeaderID: [String: Int]
    let dimsForSearch: Bool
    let viewport: TimelineDateViewport

    var body: some View {
        ZStack(alignment: .top) {
            if let presentation = TimelineDatePinning.presentation(
                orderedHeaderIDs: orderedHeaderIDs,
                positions: viewport.positions,
                topRowHeaderID: viewport.headerID,
                indexByHeaderID: indexByHeaderID,
                dayForHeader: { headingsByID[$0]?.day }
            ), let heading = headingsByID[presentation.headerID] {
                TimelineDateLabel(label: heading.label)
                    .foregroundStyle(.primary)
                    .wnLiftedChrome(in: Capsule())
                    .padding(.vertical, TimelineDatePinning.verticalPadding)
                    .offset(y: presentation.offset)
                    .opacity(presentation.opacity * (dimsForSearch ? ChatBubbleMetrics.dimmedSearchOpacity : 1))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .allowsHitTesting(false)
    }
}

private struct TimelineDateLabel: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .accessibilityAddTraits(.isHeader)
    }
}
