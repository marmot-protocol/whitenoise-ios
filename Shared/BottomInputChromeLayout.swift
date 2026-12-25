import CoreGraphics

/// Shared edge insets and field metrics for bottom-anchored input chrome.
enum BottomInputChromeLayout {
    /// Inset from the screen sides so pills follow the bottom corner radius.
    static let horizontalInset: CGFloat = 24
    /// Extra breathing room between bottom input chrome and the keyboard.
    static let keyboardInset: CGFloat = 10
    /// Keeps the final timeline row visually separate from the composer chrome.
    static let timelineComposerSpacing: CGFloat = 10

    /// Side circles (attach, mic, compose) and minimum pill height.
    static let controlSize: CGFloat = 40
    /// Spacing between side controls and the pill.
    static let rowSpacing: CGFloat = 6
    /// Lifts the attachment menu anchor above the paperclip so the popover clears the button.
    static let attachmentMenuAnchorLift: CGFloat = 8
    static let fieldFontSize: CGFloat = 18
    static let fieldLeadingPadding: CGFloat = 13
    static let fieldVerticalPadding: CGFloat = 9
    static let fieldTrailingPadding: CGFloat = 4
    static let inlineSendIconSize: CGFloat = 16
    static let sideControlIconSize: CGFloat = 19
}
