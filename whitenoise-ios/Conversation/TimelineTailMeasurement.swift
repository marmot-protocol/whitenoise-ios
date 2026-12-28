import Foundation

/// Geometry belongs to a particular rendered page, not whichever page arrives next.
struct TimelineTailMeasurement: Equatable {
    let lastRowID: String?
    let isPinned: Bool
    private let isAtEnd: Bool

    init(lastRowID: String? = nil, distanceToBottom: CGFloat = .infinity, isRestoringPlace: Bool = false) {
        self.lastRowID = lastRowID
        isPinned = !isRestoringPlace && distanceToBottom <= TimelineBottom.pinnedThreshold
        isAtEnd = distanceToBottom < 2
    }

    /// Whether nothing is left to scroll. A pinned list can still have a little to go.
    func isAtEnd(of currentLastRowID: String?) -> Bool {
        isAtEnd && lastRowID == currentLastRowID
    }

    func isConversationTail(currentLastRowID: String?, hasMoreAfter: Bool, isPaging: Bool) -> Bool {
        guard let lastRowID, lastRowID == currentLastRowID else { return false }
        return !hasMoreAfter && !isPaging && isPinned
    }
}
