/// Pure visibility hysteresis policy for the chat-list jump-to-top button (#805).
nonisolated enum ChatListJumpToTopPresentation {
    /// Show the button once the user has scrolled at least five rows down.
    static let showThresholdIndex = 5
    /// Hide the button once the user returns within the first two rows.
    static let hideThresholdIndex = 2

    /// Evaluates whether the jump-to-top button should be visible using a
    /// dead band (`3...4`) between show (`>= 5`) and hide (`<= 2`) thresholds
    /// to prevent flickering during small scrolls.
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
}
