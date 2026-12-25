import SwiftUI

// What the timeline knows about its scrolling, kept where a change doesn't
// rebuild the whole conversation.

/// Tracks only visibility edge changes so scrolling does not publish every
/// row's frame through SwiftUI preferences on each display refresh.
final class TimelineVisibilityStore {
    private(set) var visibleRowKeys: Set<String> = []

    @discardableResult
    func set(_ rowKey: String, isVisible: Bool) -> Bool {
        if isVisible {
            return visibleRowKeys.insert(rowKey).inserted
        }
        return visibleRowKeys.remove(rowKey) != nil
    }
}

struct TimelineRowVisibilityModifier: ViewModifier {
    let rowKey: String
    let store: TimelineVisibilityStore
    let onBecameVisible: () -> Void
    var onBecameHidden: () -> Void = {}
    /// Every row-level visibility flip, including ones the shared store
    /// doesn't report (relative timestamps track their own rows).
    var onVisibilityChange: (Bool) -> Void = { _ in }

    // Only media views that read this object need a new body when visibility changes.
    @State private var visibility = TimelineRowVisibility()

    func body(content: Content) -> some View {
        content
            .environment(\.timelineRowVisibility, visibility)
            .onScrollVisibilityChange(
                threshold: TimelineViewportVisibility.minimumVisibleFraction
            ) { nextIsVisible in
                guard nextIsVisible != visibility.isVisible else { return }
                visibility.isVisible = nextIsVisible
                onVisibilityChange(nextIsVisible)
                guard store.set(rowKey, isVisible: nextIsVisible) else { return }
                if nextIsVisible {
                    onBecameVisible()
                } else {
                    onBecameHidden()
                }
            }
            // A lazy timeline can drop a row in a jump, before it is seen leaving.
            .onDisappear {
                guard visibility.isVisible else { return }
                visibility.isVisible = false
                onVisibilityChange(false)
                if store.set(rowKey, isVisible: false) { onBecameHidden() }
            }
    }
}

/// Keeps scroll-target visibility out of SwiftUI state invalidation. The
/// values are consumed only by the scroll callbacks that drive initial
/// positioning, so publishing each row-edge transition would needlessly
/// rebuild the whole conversation while the user drags.
final class TimelineTargetVisibilityStore {
    private(set) var visibleTargetIDs: Set<String> = []

    func replace(with visibleTargetIDs: Set<String>) {
        guard self.visibleTargetIDs != visibleTargetIDs else { return }
        self.visibleTargetIDs = visibleTargetIDs
    }
}

// Only the positioning task needs to restart when the target is re-aimed.
@Observable
@MainActor
final class TimelinePositionRequest {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    var generation = 0
}

struct TimelinePositionTask: ViewModifier {
    let request: TimelinePositionRequest
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content.task(id: request.generation) { await action() }
    }
}

/// Whether a finger or its momentum moves the timeline. The conversation reads it
/// only in callbacks, so a scroll that starts or stops doesn't rebuild it.
@Observable
@MainActor
final class TimelineScrollState {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    var isUserScrolling = false
}

/// Keeps the timeline at its end when its size changes. The only view that
/// updates with the scroll state.
struct TimelineSizeChangeAnchor: ViewModifier {
    let scroll: TimelineScrollState
    let didFinishInitialPositioning: Bool
    let userMovedAwayFromBottom: Bool
    let hasMoreAfter: Bool
    let isPaging: Bool

    func body(content: Content) -> some View {
        content.defaultScrollAnchor(TimelineBottomScrollCoordinator.sizeChangeAnchor(
            didFinishInitialPositioning: didFinishInitialPositioning,
            userMovedAwayFromBottom: userMovedAwayFromBottom,
            isUserScrolling: scroll.isUserScrolling,
            hasMoreAfter: hasMoreAfter,
            isPaging: isPaging
        ), for: .sizeChanges)
    }
}

/// The latest overscroll past the bottom, read when the opening position
/// settles. Kept out of SwiftUI state for the same reason as target visibility.
final class TimelineOverscrollStore {
    var pastBottom: CGFloat = 0
}
