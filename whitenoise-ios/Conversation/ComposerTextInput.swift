import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Hold-to-dictate on the message field while the keyboard is down.
struct ComposerDictationGesture {
    /// The hold began. Receives the language of the keyboard last used here
    /// and where the finger is, in window coordinates.
    var onBegan: (_ keyboardLanguage: String?, _ location: CGPoint) -> Void
    /// The finger moved, measured from where the hold began.
    var onChanged: (CGSize) -> Void
    var onEnded: () -> Void
    /// The system took the touch (a call, an alert): discard, never send.
    var onCancelled: () -> Void
    /// VoiceOver's Dictate action, which starts hands-free dictation.
    var onAccessibilityDictate: (_ keyboardLanguage: String?) -> Void
}

nonisolated enum ComposerDictationGesturePolicy {
    static let minimumPressDuration: TimeInterval = 0.3

    enum Event: Equatable {
        case began
        case changed
        case ended
        case cancelled
    }

    /// Only a lifted finger finishes; a hold UIKit cancels is discarded.
    static func event(for state: UIGestureRecognizer.State) -> Event? {
        switch state {
        case .began: .began
        case .changed: .changed
        case .ended: .ended
        case .cancelled: .cancelled
        default: nil
        }
    }

    /// A focused field keeps the system's hold-to-move-the-cursor gesture.
    static func admitsHold(isAvailable: Bool, isEditing: Bool) -> Bool {
        isAvailable && !isEditing
    }
}

/// The message field: the text view, plus a surface over it while the
/// keyboard is down that owns hold-to-dictate and tap-to-type. The surface
/// keeps the touch away from the text view, whose own tap and drag gestures
/// would otherwise hold a dictation hold back until the finger moved.
final class ComposerTextInputContainer: UIView {
    let textView = ImagePasteTextView()
    let restingSurface = ComposerRestingSurface()

    override init(frame: CGRect) {
        super.init(frame: frame)
        textView.frame = bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(textView)
        restingSurface.frame = bounds
        restingSurface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        restingSurface.isHidden = true
        addSubview(restingSurface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// A control, so the window's tap-to-dismiss-keyboard gesture leaves it alone.
final class ComposerRestingSurface: UIControl {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Hardware keyboard keys intercepted only while an autocomplete popup is active.
enum ComposerHardwareKey: Equatable {
    case upArrow
    case downArrow
    case tab
    case enter
    case escape
}

struct ComposerTextInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let fontSize: CGFloat
    let focusRequest: Int
    var customEmojiImages: [CustomEmojiShortcode: UIImage] = [:]
    let onPasteImage: (UIImage) -> Void
    var onPasteFiles: (([ComposerPastedFileItem]) -> Void)? = nil
    var onBeginEditing: () -> Void = {}
    var onSelectionChange: (NSRange) -> Void = { _ in }
    var selectionOverride: (id: Int, location: Int)? = nil
    var onHardwareKey: ((ComposerHardwareKey) -> Bool)? = nil
    var dictation: ComposerDictationGesture?
    /// Dictation owns the field; a tap must not raise the keyboard under it.
    var blocksEditing = false

    private let minimumHeight: CGFloat = BottomInputChromeLayout.controlSize
    private let maximumHeight: CGFloat = 112

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ComposerTextInputContainer {
        let container = ComposerTextInputContainer()
        let textView = container.textView
        textView.maximumComposerHeight = maximumHeight
        textView.delegate = context.coordinator
        textView.onPasteImage = onPasteImage
        textView.onPasteFiles = onPasteFiles
        textView.onHardwareKey = onHardwareKey
        textView.backgroundColor = .clear
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = .label
        textView.typingAttributes = CustomEmojiComposerAttributedText.baseAttributes(
            font: textView.font ?? .systemFont(ofSize: fontSize)
        )
        textView.tintColor = UIColor(named: "AccentColor")
        textView.textContainerInset = UIEdgeInsets(
            top: BottomInputChromeLayout.fieldVerticalPadding,
            left: 0,
            bottom: BottomInputChromeLayout.fieldVerticalPadding,
            right: 0
        )
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.autocorrectionType = .default
        textView.autocapitalizationType = .sentences
        textView.keyboardDismissMode = .interactive
        textView.returnKeyType = .default
        textView.accessibilityLabel = L10n.string("Message")
        textView.isScrollEnabled = false
        context.coordinator.install(on: container)
        return container
    }

    func updateUIView(_ container: ComposerTextInputContainer, context: Context) {
        let uiView = container.textView
        context.coordinator.parent = self
        uiView.onPasteImage = onPasteImage
        uiView.onPasteFiles = onPasteFiles
        uiView.onHardwareKey = onHardwareKey
        context.coordinator.updateDictationAvailability()
        let activeFont = UIFont.systemFont(ofSize: fontSize)
        if uiView.font?.pointSize != activeFont.pointSize {
            uiView.font = activeFont
            uiView.typingAttributes = CustomEmojiComposerAttributedText.baseAttributes(font: activeFont)
            uiView.invalidateNaturalContentHeightCache()
        }
        let currentAttributed = uiView.attributedText ?? NSAttributedString()
        let currentPlainText = CustomEmojiComposerAttributedText.plainText(from: currentAttributed)
        let isExternalDraftChange = currentPlainText != text
        if isExternalDraftChange, uiView.markedTextRange != nil {
            uiView.unmarkText()
        }
        if isExternalDraftChange || (uiView.markedTextRange == nil && !CustomEmojiComposerAttributedText.matches(
            attributedText: currentAttributed,
            draft: text,
            images: customEmojiImages,
            font: activeFont
        )) {
            context.coordinator.applyCustomEmoji(
                for: text,
                images: customEmojiImages,
                font: activeFont,
                in: uiView,
                maximumHeight: maximumHeight
            )
        }
        if let override = selectionOverride,
           override.id != context.coordinator.lastSelectionOverrideId {
            context.coordinator.lastSelectionOverrideId = override.id
            let currentAttributed = uiView.attributedText ?? NSAttributedString()
            let displayLocation = CustomEmojiComposerAttributedText.displayLocation(
                fromDraftLocation: override.location,
                in: currentAttributed
            )
            let clamped = min(max(0, displayLocation), currentAttributed.length)
            let range = NSRange(location: clamped, length: 0)
            if uiView.selectedRange != range {
                uiView.selectedRange = range
            }
        }

        let receivedFocusRequest = focusRequest > context.coordinator.lastFocusRequest
        if receivedFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
        }

        if isFocused || receivedFocusRequest {
            if !uiView.isFirstResponder {
                context.coordinator.scheduleFocus(
                    for: uiView,
                    promoteBinding: receivedFocusRequest
                )
            }
        } else {
            context.coordinator.cancelPendingFocus()
            if !isFocused, uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
        }
    }

    static func dismantleUIView(_ container: ComposerTextInputContainer, coordinator: Coordinator) {
        coordinator.cancelPendingFocus()
        container.textView.resignFirstResponder()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView container: ComposerTextInputContainer,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let fittingHeight = container.textView.naturalContentHeight(fittingWidth: width)
        let height = min(maximumHeight, max(minimumHeight, fittingHeight))
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ComposerTextInput
        var lastFocusRequest: Int
        var lastSelectionOverrideId: Int = 0
        private weak var container: ComposerTextInputContainer?
        private weak var dictationPress: UILongPressGestureRecognizer?
        private var pendingFocusTask: Task<Void, Never>?
        private var lastKeyboardLanguage: String?
        private var dictationPressOrigin: CGPoint = .zero
        private var dictationActionInstalled = false

        private var isReconcilingCustomEmoji = false

        init(parent: ComposerTextInput) {
            self.parent = parent
            self.lastFocusRequest = 0
        }

        func install(on container: ComposerTextInputContainer) {
            self.container = container
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleDictationPress(_:)))
            press.minimumPressDuration = ComposerDictationGesturePolicy.minimumPressDuration
            press.delegate = self
            container.restingSurface.addGestureRecognizer(press)
            dictationPress = press
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleRestingTap(_:)))
            container.restingSurface.addGestureRecognizer(tap)
            updateDictationAvailability()
        }

        func scheduleFocus(
            for textView: ImagePasteTextView,
            promoteBinding: Bool = false
        ) {
            guard pendingFocusTask == nil else { return }
            pendingFocusTask = Task { @MainActor [weak self, weak textView] in
                guard let self else { return }
                defer { pendingFocusTask = nil }
                if promoteBinding, !parent.isFocused {
                    parent.isFocused = true
                    await Task.yield()
                }
                guard !Task.isCancelled,
                      parent.isFocused,
                      let textView,
                      !textView.isFirstResponder
                else { return }
                textView.becomeFirstResponder()
            }
        }

        func cancelPendingFocus() {
            pendingFocusTask?.cancel()
            pendingFocusTask = nil
        }

        /// The surface covers the field only while the keyboard is down and
        /// dictation is offered, and stays for a hold already under way.
        func updateDictationAvailability() {
            guard let container else { return }
            let textView = container.textView
            let holding = dictationPress?.state == .began || dictationPress?.state == .changed
            container.restingSurface.isHidden = !(holding || ComposerDictationGesturePolicy.admitsHold(
                isAvailable: parent.dictation != nil,
                isEditing: textView.isFirstResponder
            ))
            let wantsAction = parent.dictation != nil
            guard wantsAction != dictationActionInstalled else { return }
            dictationActionInstalled = wantsAction
            textView.accessibilityCustomActions = wantsAction
                ? [UIAccessibilityCustomAction(name: L10n.string("Dictate")) { [weak self] _ in
                    guard let self, let dictation = self.parent.dictation else { return false }
                    dictation.onAccessibilityDictate(self.lastKeyboardLanguage)
                    return true
                }]
                : nil
        }

        @objc private func handleDictationPress(_ recognizer: UILongPressGestureRecognizer) {
            let location = recognizer.location(in: nil)
            switch ComposerDictationGesturePolicy.event(for: recognizer.state) {
            case .began:
                dictationPressOrigin = location
                parent.dictation?.onBegan(lastKeyboardLanguage, location)
            case .changed:
                parent.dictation?.onChanged(CGSize(
                    width: location.x - dictationPressOrigin.x,
                    height: location.y - dictationPressOrigin.y
                ))
            case .ended:
                // A fast slide can land past the cancel point only on release.
                parent.dictation?.onChanged(CGSize(
                    width: location.x - dictationPressOrigin.x,
                    height: location.y - dictationPressOrigin.y
                ))
                parent.dictation?.onEnded()
                updateDictationAvailability()
            case .cancelled:
                parent.dictation?.onCancelled()
                updateDictationAvailability()
            case nil:
                break
            }
        }

        /// A tap types, with the caret where the finger landed, as the text
        /// view itself would.
        @objc private func handleRestingTap(_ recognizer: UITapGestureRecognizer) {
            guard let textView = container?.textView,
                  recognizer.state == .ended,
                  textView.becomeFirstResponder()
            else { return }
            let point = recognizer.location(in: textView)
            if let position = textView.closestPosition(to: point) {
                textView.selectedTextRange = textView.textRange(from: position, to: position)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dictationPress, let textView = container?.textView else { return true }
            return ComposerDictationGesturePolicy.admitsHold(
                isAvailable: parent.dictation != nil,
                isEditing: textView.isFirstResponder
            )
        }

        func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
            !parent.blocksEditing
        }

        private func rememberKeyboardLanguage(of textView: UITextView) {
            if let language = textView.textInputMode?.primaryLanguage {
                lastKeyboardLanguage = language
            }
        }

        func applyCustomEmoji(
            for draft: String,
            images: [CustomEmojiShortcode: UIImage],
            font: UIFont,
            in textView: ImagePasteTextView,
            maximumHeight: CGFloat
        ) {
            guard !isReconcilingCustomEmoji else { return }
            isReconcilingCustomEmoji = true
            defer { isReconcilingCustomEmoji = false }
            let currentAttributed = textView.attributedText ?? NSAttributedString()
            let wasAtEnd = textView.selectedRange.length == 0
                && textView.selectedRange.location == currentAttributed.length
            let previousDraftSelection = CustomEmojiComposerAttributedText.draftRange(
                fromDisplayRange: textView.selectedRange,
                in: currentAttributed
            )
            let previousPlainText = CustomEmojiComposerAttributedText.plainText(from: currentAttributed)

            if previousPlainText == draft {
                CustomEmojiComposerAttributedText.applyInlineAttachments(
                    to: textView.textStorage,
                    images: images,
                    font: font
                )
            } else {
                textView.attributedText = CustomEmojiComposerAttributedText.attributedString(
                    for: draft,
                    images: images,
                    font: font
                )
            }
            textView.typingAttributes = CustomEmojiComposerAttributedText.baseAttributes(font: font)

            let updatedAttributed = textView.attributedText ?? NSAttributedString()
            if draft.isEmpty {
                textView.selectedRange = NSRange(location: 0, length: 0)
            } else if wasAtEnd
                || (previousPlainText != draft && previousDraftSelection.location == (previousPlainText as NSString).length) {
                textView.selectedRange = NSRange(location: updatedAttributed.length, length: 0)
            } else {
                let draftLength = (draft as NSString).length
                let start = min(max(0, previousDraftSelection.location), draftLength)
                let end = min(max(start, previousDraftSelection.location + previousDraftSelection.length), draftLength)
                let targetDraftRange = NSRange(location: start, length: end - start)
                textView.selectedRange = CustomEmojiComposerAttributedText.displayRange(
                    fromDraftRange: targetDraftRange,
                    in: updatedAttributed
                )
            }
            textView.invalidateIntrinsicContentSize()
            textView.invalidateNaturalContentHeightCache()
            textView.updateScrollability(
                maximumHeight: maximumHeight,
                fittingWidth: textView.bounds.width,
                revealSelection: textView.isFirstResponder
            )
        }

        func textViewDidChange(_ textView: UITextView) {
            rememberKeyboardLanguage(of: textView)
            let currentAttributed = textView.attributedText ?? NSAttributedString()
            let extractedDraft = CustomEmojiComposerAttributedText.plainText(from: currentAttributed)
            parent.text = extractedDraft
            parent.onSelectionChange(
                CustomEmojiComposerAttributedText.draftRange(
                    fromDisplayRange: textView.selectedRange,
                    in: currentAttributed
                )
            )
            if textView.typingAttributes[.attachment] != nil, let font = textView.font {
                textView.typingAttributes = CustomEmojiComposerAttributedText.baseAttributes(font: font)
            }
            guard let textView = textView as? ImagePasteTextView else {
                textView.invalidateIntrinsicContentSize()
                return
            }
            let activeFont = textView.font ?? .systemFont(ofSize: parent.fontSize)
            if textView.markedTextRange == nil,
               !CustomEmojiComposerAttributedText.matches(
                   attributedText: currentAttributed,
                   draft: extractedDraft,
                   images: parent.customEmojiImages,
                   font: activeFont
               ) {
                applyCustomEmoji(
                    for: extractedDraft,
                    images: parent.customEmojiImages,
                    font: activeFont,
                    in: textView,
                    maximumHeight: parent.maximumHeight
                )
            } else {
                textView.invalidateIntrinsicContentSize()
                textView.invalidateNaturalContentHeightCache()
                textView.updateScrollability(
                    maximumHeight: parent.maximumHeight,
                    fittingWidth: textView.bounds.width,
                    revealSelection: true
                )
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let currentAttributed = textView.attributedText ?? NSAttributedString()
            parent.onSelectionChange(
                CustomEmojiComposerAttributedText.draftRange(
                    fromDisplayRange: textView.selectedRange,
                    in: currentAttributed
                )
            )
            if textView.typingAttributes[.attachment] != nil, let font = textView.font {
                textView.typingAttributes = CustomEmojiComposerAttributedText.baseAttributes(font: font)
            }
            if !isReconcilingCustomEmoji,
               let imagePasteTextView = textView as? ImagePasteTextView,
               imagePasteTextView.markedTextRange == nil {
                let activeFont = imagePasteTextView.font ?? .systemFont(ofSize: parent.fontSize)
                let currentPlainText = CustomEmojiComposerAttributedText.plainText(from: currentAttributed)
                if !CustomEmojiComposerAttributedText.matches(
                    attributedText: currentAttributed,
                    draft: currentPlainText,
                    images: parent.customEmojiImages,
                    font: activeFont
                ) {
                    applyCustomEmoji(
                        for: currentPlainText,
                        images: parent.customEmojiImages,
                        font: activeFont,
                        in: imagePasteTextView,
                        maximumHeight: parent.maximumHeight
                    )
                }
            }
            (textView as? ImagePasteTextView)?.revealSelectionAfterLayout()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            rememberKeyboardLanguage(of: textView)
            updateDictationAvailability()
            parent.isFocused = true
            parent.onBeginEditing()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            rememberKeyboardLanguage(of: textView)
            updateDictationAvailability()
            parent.isFocused = false
        }
    }
}

final class ImagePasteTextView: UITextView {
    private struct HeightCacheKey: Equatable {
        let width: CGFloat
        let textVersion: UInt64
        let font: UIFont?
        let contentSizeCategory: UIContentSizeCategory
        let legibilityWeight: UILegibilityWeight
        let insets: UIEdgeInsets
        let lineFragmentPadding: CGFloat
    }

    var onPasteImage: ((UIImage) -> Void)?
    var onPasteFiles: (([ComposerPastedFileItem]) -> Void)?
    var onHardwareKey: ((ComposerHardwareKey) -> Bool)?
    var maximumComposerHeight: CGFloat = 112
    private var needsSelectionReveal = false
    private var didNotifyTextChangeDuringCut = false
    private var interceptedHardwareKeyCodes: Set<UIKeyboardHIDUsage> = []
    private var textVersion: UInt64 = 0
    private var cachedHeight: (key: HeightCacheKey, height: CGFloat)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configureHeightCacheInvalidation()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureHeightCacheInvalidation()
    }

    // swiftlint:disable:next implicitly_unwrapped_optional
    override var text: String! {
        didSet { invalidateNaturalContentHeightCache() }
    }

    // swiftlint:disable:next implicitly_unwrapped_optional
    override var attributedText: NSAttributedString! {
        didSet { invalidateNaturalContentHeightCache() }
    }

    override var font: UIFont? {
        didSet { invalidateNaturalContentHeightCache() }
    }

    override var textContainerInset: UIEdgeInsets {
        didSet { invalidateNaturalContentHeightCache() }
    }

    override func insertText(_ text: String) {
        let versionBefore = textVersion
        super.insertText(text)
        if textVersion == versionBefore {
            invalidateNaturalContentHeightCache()
        }
    }

    override func deleteBackward() {
        let versionBefore = textVersion
        super.deleteBackward()
        if textVersion == versionBefore {
            invalidateNaturalContentHeightCache()
        }
    }

    override func replace(_ range: UITextRange, withText text: String) {
        let versionBefore = textVersion
        super.replace(range, withText: text)
        if textVersion == versionBefore {
            invalidateNaturalContentHeightCache()
        }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        super.setMarkedText(markedText, selectedRange: selectedRange)
        invalidateNaturalContentHeightCache()
    }

    override func unmarkText() {
        super.unmarkText()
        invalidateNaturalContentHeightCache()
    }

    func invalidateNaturalContentHeightCache() {
        textVersion &+= 1
        cachedHeight = nil
    }

    private func configureHeightCacheInvalidation() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTextDidChangeNotification),
            name: UITextView.textDidChangeNotification,
            object: self
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTextMutationNotification),
            name: NSTextStorage.didProcessEditingNotification,
            object: textStorage
        )
        registerForTraitChanges(
            [UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]
        ) { (view: ImagePasteTextView, _: UITraitCollection) in
            view.invalidateNaturalContentHeightCache()
        }
    }

    @objc private func handleTextDidChangeNotification() {
        didNotifyTextChangeDuringCut = true
        invalidateNaturalContentHeightCache()
    }

    @objc private func handleTextMutationNotification() {
        invalidateNaturalContentHeightCache()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if let onHardwareKey {
            var remaining = presses
            for press in presses {
                guard let key = press.key else { continue }
                let mapped: ComposerHardwareKey?
                switch key.keyCode {
                case .keyboardUpArrow: mapped = .upArrow
                case .keyboardDownArrow: mapped = .downArrow
                case .keyboardTab: mapped = .tab
                case .keyboardReturnOrEnter:
                    mapped = key.modifierFlags.isEmpty ? .enter : nil
                case .keyboardEscape: mapped = .escape
                default: mapped = nil
                }
                if let mapped, onHardwareKey(mapped) {
                    interceptedHardwareKeyCodes.insert(key.keyCode)
                    remaining.remove(press)
                }
            }
            if remaining.isEmpty { return }
            super.pressesBegan(remaining, with: event)
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = filterInterceptedPresses(presses)
        guard !remaining.isEmpty else { return }
        super.pressesEnded(remaining, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = filterInterceptedPresses(presses)
        guard !remaining.isEmpty else { return }
        super.pressesCancelled(remaining, with: event)
    }

    private func filterInterceptedPresses(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard !interceptedHardwareKeyCodes.isEmpty else { return presses }
        var remaining = presses
        for press in presses {
            if let keyCode = press.key?.keyCode, interceptedHardwareKeyCodes.remove(keyCode) != nil {
                remaining.remove(press)
            }
        }
        return remaining
    }

    func naturalContentHeight(fittingWidth: CGFloat) -> CGFloat {
        guard fittingWidth.isFinite, fittingWidth > 0 else { return contentSize.height }
        guard markedTextRange == nil else {
            return sizeThatFits(CGSize(width: fittingWidth, height: .greatestFiniteMagnitude)).height
        }
        let key = HeightCacheKey(
            width: fittingWidth,
            textVersion: textVersion,
            font: font,
            contentSizeCategory: traitCollection.preferredContentSizeCategory,
            legibilityWeight: traitCollection.legibilityWeight,
            insets: textContainerInset,
            lineFragmentPadding: textContainer.lineFragmentPadding
        )
        if let cachedHeight, cachedHeight.key == key {
            return cachedHeight.height
        }
        let height = sizeThatFits(CGSize(width: fittingWidth, height: .greatestFiniteMagnitude)).height
        cachedHeight = (key, height)
        return height
    }

    func revealSelectionAfterLayout() {
        needsSelectionReveal = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // SwiftUI probes several widths; only the installed viewport decides scrolling.
        updateScrollability(maximumHeight: maximumComposerHeight, fittingWidth: bounds.width, revealSelection: false)
        guard needsSelectionReveal else { return }
        needsSelectionReveal = false
        guard isScrollEnabled, let selection = selectedTextRange else { return }
        let caret = caretRect(for: selection.end).insetBy(dx: 0, dy: -textContainerInset.bottom)
        scrollRectToVisible(caret, animated: false)
    }

    @discardableResult
    func updateScrollability(
        maximumHeight: CGFloat,
        fittingWidth: CGFloat,
        revealSelection: Bool
    ) -> CGFloat {
        maximumComposerHeight = maximumHeight
        guard fittingWidth.isFinite, fittingWidth > 0 else { return contentSize.height }
        let fittingHeight = naturalContentHeight(fittingWidth: fittingWidth)
        let shouldScroll = fittingHeight > maximumHeight
        if isScrollEnabled != shouldScroll {
            isScrollEnabled = shouldScroll
        }
        if revealSelection { revealSelectionAfterLayout() }
        return fittingHeight
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)),
           UIPasteboard.general.hasImages
           || (onPasteFiles != nil
               && UIPasteboard.general.contains(pasteboardTypes: ComposerPasteFilePolicy.pasteboardCheckTypes)) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        performCopy(to: UIPasteboard.general) {
            super.copy(sender)
        }
    }

    func performCopy(to pasteboard: UIPasteboard, fallback: () -> Void) {
        if let selected = selectedCustomEmojiPlainText() {
            pasteboard.string = selected
            return
        }
        fallback()
    }

    override func cut(_ sender: Any?) {
        performCut(to: UIPasteboard.general) {
            super.cut(sender)
        }
    }

    func performCut(to pasteboard: UIPasteboard, fallback: () -> Void) {
        if let selected = selectedCustomEmojiPlainText() {
            pasteboard.string = selected
            if let selectedTextRange {
                let textBefore = attributedText.string
                didNotifyTextChangeDuringCut = false
                replace(selectedTextRange, withText: "")
                if !didNotifyTextChangeDuringCut, attributedText.string != textBefore {
                    delegate?.textViewDidChange?(self)
                }
            }
            return
        }
        fallback()
    }

    func selectedCustomEmojiPlainText() -> String? {
        guard selectedRange.length > 0,
              let attributedText,
              CustomEmojiComposerAttributedText.containsCustomEmojiAttachment(in: attributedText, range: selectedRange)
        else { return nil }
        return CustomEmojiComposerAttributedText.plainText(
            from: attributedText.attributedSubstring(from: selectedRange)
        )
    }

    override func paste(_ sender: Any?) {
        performPaste(from: UIPasteboard.general) {
            super.paste(sender)
        }
    }

    func performPaste(from pasteboard: UIPasteboard, fallback: () -> Void) {
        if let onPasteFiles {
            let providers = pasteboard.itemProviders
            let descriptors = providers.map(ComposerPasteItemDescriptor.init)
            let routed = ComposerPasteFilePolicy.routeWithClassifications(descriptors: descriptors)
            if case .fileAttachments(let fileIndices, let captionIndices) = routed.route {
                let items: [ComposerPastedFileItem] = fileIndices.map { index in
                    let provider = providers[index]
                    return ComposerPastedFileItem(
                        provider: provider,
                        classification: routed.classifications[index],
                        suggestedName: provider.suggestedName
                    )
                }
                let caption = Self.captionText(from: pasteboard, itemIndices: captionIndices)
                onPasteFiles(items)
                if let caption {
                    insertText(caption)
                }
                return
            }
        }
        if let image = pasteboard.image {
            onPasteImage?(image)
            if let text = ComposerImagePasteText.text(string: pasteboard.string, url: pasteboard.url) {
                insertText(text)
            }
            return
        }
        let rtfd = ComposerRichTextPaste.pasteboardTypes.lazy
            .compactMap { pasteboard.data(forPasteboardType: $0) }
            .first
        guard let rtfd,
              let content = ComposerRichTextPaste.content(
                rtfd: rtfd,
                maxImageBytes: MediaDraftProcessor.maxImageSourceBytes
              )
        else {
            fallback()
            return
        }
        content.images.forEach { onPasteImage?($0) }
        if let text = content.text {
            insertText(text)
        }
    }

    private static func captionText(from pasteboard: UIPasteboard, itemIndices: [Int]) -> String? {
        guard !itemIndices.isEmpty else { return nil }
        let candidateTypes: [(identifier: String, encoding: String.Encoding)] = [
            (UTType.utf8PlainText.identifier, .utf8),
            (UTType.plainText.identifier, .utf8),
            (UTType.utf16PlainText.identifier, .utf16),
            (UTType.utf16ExternalPlainText.identifier, .utf16),
            (UTType.url.identifier, .utf8),
        ]
        var parts: [String] = []
        for index in itemIndices {
            let indexSet = IndexSet(integer: index)
            for (type, encoding) in candidateTypes {
                guard let value = pasteboard.values(forPasteboardType: type, inItemSet: indexSet)?.first else {
                    continue
                }
                let extracted: String?
                if let text = value as? String {
                    extracted = ComposerImagePasteText.text(string: text, url: nil)
                } else if let url = value as? URL {
                    extracted = ComposerImagePasteText.text(string: nil, url: url)
                } else if let data = value as? Data, let text = String(data: data, encoding: encoding) {
                    extracted = ComposerImagePasteText.text(string: text, url: nil)
                } else {
                    extracted = nil
                }
                if let extracted {
                    parts.append(extracted)
                    break
                }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

enum ComposerRichTextPaste {
    struct Content {
        let images: [UIImage]
        let text: String?
    }

    static let pasteboardTypes = [UTType.flatRTFD.identifier, UTType.rtfd.identifier]

    static func content(rtfd: Data, maxImageBytes: Int) -> Content? {
        guard let string = try? NSAttributedString(
            data: rtfd,
            options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil
        ) else { return nil }
        var images: [UIImage] = []
        string.enumerateAttribute(.attachment, in: NSRange(location: 0, length: string.length)) { value, _, _ in
            guard let attachment = value as? NSTextAttachment,
                  let data = attachmentData(attachment),
                  data.count <= maxImageBytes,
                  let image = UIImage(data: data)
            else { return }
            images.append(image)
        }
        guard !images.isEmpty else { return nil }
        return Content(images: images, text: ComposerImagePasteText.text(string: string.string, url: nil))
    }

    private static func attachmentData(_ attachment: NSTextAttachment) -> Data? {
        if let contents = attachment.contents { return contents }
        guard let wrapper = attachment.fileWrapper, wrapper.isRegularFile else { return nil }
        return wrapper.regularFileContents
    }
}

enum ComposerImagePasteText {
    static func text(string: String?, url: URL?) -> String? {
        guard let string else { return nil }
        let text = string.replacingOccurrences(of: "\u{FFFC}", with: "")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != url?.absoluteString else { return nil }
        return trimmed
    }
}
