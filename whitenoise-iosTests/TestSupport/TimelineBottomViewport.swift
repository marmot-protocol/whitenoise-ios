import CoreGraphics
@testable import whitenoise_ios

/// Where a hosted timeline stands, measured the way the conversation measures it.
struct TimelineBottomViewport: Equatable {
    let contentHeight: CGFloat
    let visibleBottomY: CGFloat
    let bottomContentInset: CGFloat

    var distanceToBottom: CGFloat {
        TimelineBottom.distanceToBottom(
            contentHeight: contentHeight,
            visibleBottomY: visibleBottomY,
            bottomContentInset: bottomContentInset
        )
    }

    var isPinned: Bool { distanceToBottom <= TimelineBottom.pinnedThreshold }
}
