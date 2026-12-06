import Foundation

/// Pure visibility and scroll-action policy for the chat-list jump-to-top button (#805).
/// Mirrors Android's show-at-5 / hide-at-2 hysteresis (`ChatsScreen.kt`, Android #413)
/// and short-motion deep-scroll snap while honoring windowed MDK chat lists.
nonisolated enum ChatListJumpToTopPresentation {
    static let showThresholdIndex = 5
    static let hideThresholdIndex = 2
    static let snapBeforeAnimateIndex = 10

    enum Action: Equatable, Sendable {
        case none
        case returnWindowToTop
        case scrollToTop(snapIndex: Int?, animated: Bool)
    }

    static func isVisible(
        previous: Bool,
        firstVisibleIndex: Int?,
        hasMoreBefore: Bool,
        selectionActive: Bool,
        rowCount: Int
    ) -> Bool {
        guard !selectionActive, rowCount > 0 else { return false }
        if hasMoreBefore { return true }
        guard let firstVisibleIndex else { return previous }
        if firstVisibleIndex >= showThresholdIndex { return true }
        if firstVisibleIndex <= hideThresholdIndex { return false }
        return previous
    }

    static func action(
        firstVisibleIndex: Int?,
        hasMoreBefore: Bool,
        rowCount: Int,
        reduceMotion: Bool
    ) -> Action {
        guard rowCount > 0 else { return .none }
        if hasMoreBefore { return .returnWindowToTop }
        guard !reduceMotion else {
            return .scrollToTop(snapIndex: nil, animated: false)
        }
        let shouldSnap = (firstVisibleIndex ?? 0) > snapBeforeAnimateIndex
            && rowCount > snapBeforeAnimateIndex
        return .scrollToTop(
            snapIndex: shouldSnap ? snapBeforeAnimateIndex : nil,
            animated: true
        )
    }

    static func firstVisibleIndex(anchorID: String?, in rowIDs: [String]) -> Int? {
        guard let anchorID else { return nil }
        return rowIDs.firstIndex(of: anchorID)
    }
}
