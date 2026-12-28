import MarmotKit
import SwiftUI

// When the conversation's timeline scrolls by itself, and where it opens.

enum TimelineBottom {
    static let pinnedThreshold: CGFloat = 44

    static func isPinned(bottomY: CGFloat, viewportBottomY: CGFloat) -> Bool {
        bottomY <= viewportBottomY + pinnedThreshold
    }

    static func distanceToBottom(
        contentHeight: CGFloat,
        visibleBottomY: CGFloat,
        bottomContentInset: CGFloat = 0
    ) -> CGFloat {
        max(0, contentHeight + bottomContentInset - visibleBottomY)
    }

    static func pinnedStateAfterScrollButtonTap(currentIsPinned: Bool) -> Bool {
        true
    }

    /// The button is a position affordance, so unloaded newer rows only
    /// justify it while the viewport is not already sitting at the tail. A
    /// forward edge left open by a bounded refresh must not strand the button
    /// on a bottomed-out timeline.
    /// Read tail state only when it affects visibility, so leaving the
    /// bottom of a fully loaded window doesn't invalidate the timeline.
    static func shouldShowScrollToBottomControl(
        userMovedAwayFromBottom: Bool,
        hasMoreAfter: Bool,
        isAtBottom: @autoclosure () -> Bool
    ) -> Bool {
        userMovedAwayFromBottom || (hasMoreAfter && !isAtBottom())
    }

    static func overscrollPastBottom(
        contentHeight: CGFloat,
        visibleBottomY: CGFloat,
        bottomContentInset: CGFloat = 0
    ) -> CGFloat {
        max(0, visibleBottomY - (contentHeight + bottomContentInset))
    }

    static func userMovedAwayState(
        previous: Bool,
        viewportIsPinned: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool = false
    ) -> Bool {
        if viewportIsPinned, !hasMoreAfter { return false }
        if isUserScrolling { return true }
        return previous
    }
}

enum TimelineTailVisibility {
    static func isTailOnScreen(
        visibleTargetIDs: Set<String>,
        bottomSentinelID: String,
        hasMoreAfter: Bool
    ) -> Bool {
        !hasMoreAfter && visibleTargetIDs.contains(bottomSentinelID)
    }
}

enum TimelineBottomScrollReason: Equatable {
    case timelineChange
    case layoutChange
    case buttonTap
    /// The user's own send. User-initiated so it wins coalescing against
    /// automatic follow-ups and is exempt from initial-position suppression,
    /// the same way a scroll-to-bottom tap is.
    case send

    var isUserInitiated: Bool {
        self == .buttonTap || self == .send
    }

}

struct TimelineBottomScrollRequest: Equatable {
    let animated: Bool
    let reason: TimelineBottomScrollReason
    let targetID: String?

    func coalesced(with next: TimelineBottomScrollRequest) -> TimelineBottomScrollRequest {
        if next.reason.isUserInitiated {
            return next
        }
        if reason.isUserInitiated {
            return self
        }
        return TimelineBottomScrollRequest(
            animated: animated && next.animated,
            reason: next.reason,
            targetID: next.targetID ?? targetID
        )
    }
}

enum TimelineBottomScrollCoordinator {
    static func isUserDriven(_ phase: ScrollPhase) -> Bool {
        switch phase {
        case .tracking, .interacting, .decelerating: true
        case .idle, .animating: false
        }
    }

    static func coalesced(
        _ current: TimelineBottomScrollRequest?,
        with next: TimelineBottomScrollRequest
    ) -> TimelineBottomScrollRequest {
        guard let current else { return next }
        return current.coalesced(with: next)
    }

    static func shouldSkipTimelineChangeScroll(
        lastAutomaticTargetID: String?,
        nextTargetID: String?
    ) -> Bool {
        guard let nextTargetID else { return false }
        return nextTargetID == lastAutomaticTargetID
    }

    static func shouldExecute(
        reason: TimelineBottomScrollReason,
        isUserScrolling: Bool,
        userMovedAwayFromBottom: Bool = false,
        hasMoreAfter: Bool = false,
        isPaging: Bool = false
    ) -> Bool {
        if reason.isUserInitiated { return true }
        return !isUserScrolling && !userMovedAwayFromBottom && !hasMoreAfter && !isPaging
    }

    static func sizeChangeAnchor(
        didFinishInitialPositioning: Bool,
        userMovedAwayFromBottom: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool,
        isPaging: Bool
    ) -> UnitPoint? {
        didFinishInitialPositioning && shouldExecute(
            reason: .layoutChange, isUserScrolling: isUserScrolling,
            userMovedAwayFromBottom: userMovedAwayFromBottom,
            hasMoreAfter: hasMoreAfter, isPaging: isPaging
        ) ? .bottom : nil
    }

    /// Sub-point drift from rounding is not overscroll.
    static let overscrollTolerance: CGFloat = 1

    /// A window that drops its oldest row as a new one lands shrinks the
    /// content above the viewport, and the size-change anchor can push a
    /// keyboard-inset viewport further past the end. A pinned viewport resting
    /// below the content is never what the reader chose, so return it.
    static func shouldReturnFromOverscroll(
        overscrollPastBottom: CGFloat,
        didFinishInitialPositioning: Bool,
        userMovedAwayFromBottom: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool,
        isPaging: Bool
    ) -> Bool {
        overscrollPastBottom > overscrollTolerance && sizeChangeAnchor(
            didFinishInitialPositioning: didFinishInitialPositioning,
            userMovedAwayFromBottom: userMovedAwayFromBottom,
            isUserScrolling: isUserScrolling,
            hasMoreAfter: hasMoreAfter,
            isPaging: isPaging
        ) != nil
    }
}

enum TimelineInitialScroll {
    static func destination(
        hasItems: Bool,
        didPerformInitialScroll: Bool,
        targetMessageIdHex: String?,
        targetItemId: String?,
        latestItemId: String?,
        unreadMessageIdHex: String?
    ) -> TimelineInitialDestination {
        guard hasItems, !didPerformInitialScroll else { return .none }
        if targetMessageIdHex?.isEmpty == false {
            guard let targetItemId, !targetItemId.isEmpty else { return .none }
            let anchor: TimelineInitialPositionAnchor =
                targetMessageIdHex == unreadMessageIdHex ? .top : .center
            return .target(.item(id: targetItemId, anchor: anchor))
        }
        guard let latestItemId, !latestItemId.isEmpty else { return .none }
        return .target(.latest(id: latestItemId))
    }

    static func shouldConcealContent(
        hasItems: Bool,
        didFinishInitialPositioning: Bool
    ) -> Bool {
        hasItems && !didFinishInitialPositioning
    }

}

enum TimelineInitialDestination: Equatable {
    case none
    case target(TimelineInitialPositionTarget)
}

enum TimelineInitialPositionTarget: Equatable {
    case item(id: String, anchor: TimelineInitialPositionAnchor)
    case latest(id: String)

    var isBottom: Bool {
        if case .latest = self {
            return true
        }
        return false
    }
}

enum TimelineInitialPositionAnchor: Equatable {
    case top
    case center

    var unitPoint: UnitPoint {
        switch self {
        case .top: .top
        case .center: .center
        }
    }
}

enum TimelineInitialTargetScrollPolicy {
    static func isPositioning(hasPositionIntent: Bool, didFinishPositioning: Bool) -> Bool {
        hasPositionIntent && !didFinishPositioning
    }

    static func shouldSuppressBottomScroll(
        hasPositionIntent: Bool,
        didFinishPositioning: Bool,
        reason: TimelineBottomScrollReason
    ) -> Bool {
        isPositioning(
            hasPositionIntent: hasPositionIntent,
            didFinishPositioning: didFinishPositioning
        ) && !reason.isUserInitiated
    }

    /// A lazy timeline does not report its scroll targets again after a
    /// layout-only change, so a visible row and the measured tail are equal
    /// evidence that a target is on screen.
    static func onScreenTargetIDs(
        scrollTargetIDs: Set<String>,
        visibleRowKeys: Set<String>,
        isMeasuredTail: Bool,
        bottomSentinelID: String
    ) -> Set<String> {
        var ids = scrollTargetIDs.union(visibleRowKeys)
        if isMeasuredTail { ids.insert(bottomSentinelID) }
        return ids
    }

    static func shouldSettle(
        target: TimelineInitialPositionTarget?,
        visibleTargetIDs: Set<String>,
        didApplyRequestedPosition: Bool
    ) -> Bool {
        guard didApplyRequestedPosition, let target else { return false }
        switch target {
        case .item(let id, _), .latest(let id):
            return visibleTargetIDs.contains(id)
        }
    }

    /// A window replacement can drop the row the opening scroll aims at.
    /// Scrolling to a missing row does nothing, so nothing would ever settle.
    static func isTargetInTimeline(
        _ target: TimelineInitialPositionTarget,
        timelineIDs: some Sequence<String>
    ) -> Bool {
        switch target {
        case .latest: true
        case .item(let id, _): timelineIDs.contains(id)
        }
    }

    /// Restoring the reader's place across a window replacement moves the
    /// offset away from the opening scroll's target. Before the opening
    /// position settles there is no place to keep; the opening scroll re-aims.
    static func restoresPlaceAcrossWindowReplacement(
        isFollowingLatest: Bool,
        didFinishPositioning: Bool
    ) -> Bool {
        !isFollowingLatest && didFinishPositioning
    }

    /// How long the opening scroll may go without re-aiming or settling before
    /// the timeline is shown where it is. Every re-aim restarts it, so it only
    /// fires once the scroll callbacks have stopped arriving.
    static let unsettledRevealDelay: Duration = .seconds(1)

    /// Settling reveals the timeline. A viewport left below the end of the
    /// content (rows above it measured shorter while positioning) still shows
    /// the bottom sentinel, so it settles there and must be brought back.
    static func shouldReturnFromOverscrollOnSettle(
        overscrollPastBottom: CGFloat,
        isUserScrolling: Bool
    ) -> Bool {
        overscrollPastBottom > TimelineBottomScrollCoordinator.overscrollTolerance && !isUserScrolling
    }

}

enum TimelineViewportVisibility {
    static let minimumVisibleFraction = 0.001
}

enum TimelineUnreadDivider {
    /// The divider marks where to resume reading, so it earns its place only
    /// when the first unread row needs scrolling to reach. A row already on
    /// screen at the settled initial position needs no marker. Navigating to
    /// the divider itself is the exception: that target was requested.
    static func shouldSuppressForVisibleFirstUnread(
        firstUnreadRowKey: String?,
        visibleRowKeys: Set<String>,
        didScrollToUnreadTarget: Bool
    ) -> Bool {
        guard !didScrollToUnreadTarget, let firstUnreadRowKey else { return false }
        return visibleRowKeys.contains(firstUnreadRowKey)
    }

    static func shouldShow(
        before item: TimelineItem,
        firstUnreadMessageIdHex: String?
    ) -> Bool {
        guard let firstUnreadMessageIdHex,
              !firstUnreadMessageIdHex.isEmpty,
              case .message(let record, _) = item.kind
        else { return false }
        return record.messageIdHex == firstUnreadMessageIdHex
    }
}
