import SwiftUI
import UIKit

/// Pure eligibility and accessibility rules for double-tapping a message bubble
/// to toggle the user's configured default reaction.
nonisolated enum DoubleTapReactionPolicy {
    enum AccessibilityAction: Equatable {
        case add
        case remove
        case showDetails
    }

    static func canReact(
        interactionsEnabled: Bool,
        isNavigating: Bool,
        offersSendActions: Bool,
        messageIdHex: String,
        status: MessageStatus,
        isDeleted: Bool
    ) -> Bool {
        interactionsEnabled
            && !isNavigating
            && offersSendActions
            && !messageIdHex.isEmpty
            && status != .sending
            && status != .failed
            && !isDeleted
    }

    static func accessibilityAction(
        for emoji: String,
        reactions: [ConversationViewModel.ReactionTally],
        omittedKinds: UInt64
    ) -> AccessibilityAction {
        guard reactions.contains(where: { $0.emoji == emoji && $0.mine }) else {
            return .add
        }
        return ReactionPillPresentation.canRemoveIndividually(
            emoji,
            from: reactions,
            omittedKinds: omittedKinds
        ) ? .remove : .showDetails
    }
}

/// Pure UIKit gesture arbitration rules for message double-tap recognition.
@MainActor
enum MessageDoubleTapGesturePolicy {
    /// UIKit controls (such as sliders or selectable text views) own their own
    /// touches. SwiftUI buttons and `.onTapGesture` targets keep priority
    /// separately because `shouldRecognizeSimultaneously` returns `false`.
    static func ignoresTouch(in touchedView: UIView?, stoppingAt containerView: UIView?) -> Bool {
        var candidate = touchedView
        while let current = candidate {
            if current === containerView { return false }
            if current is UIControl || current is UITextView { return true }
            candidate = current.superview
        }
        return false
    }

    static func shouldRequireFailure(
        of other: UIGestureRecognizer,
        recognizerView: UIView?
    ) -> Bool {
        // Long presses on the bubble or its links win over double-tap.
        // Do not require failure of descendant single-tap recognizers: in SwiftUI
        // UIGestureRecognizerRepresentable attaches to the hosting ancestor of the
        // timeline UIScrollView, so TimelineKeyboardDismissController would fail
        // every first tap.
        guard other is UILongPressGestureRecognizer else { return false }
        guard let view = recognizerView, let otherView = other.view else { return true }
        return otherView === view || otherView.isDescendant(of: view)
    }

    /// Returning `false` preserves SwiftUI's child-first gesture priority so
    /// double-tapping a child `Button` or `.onTapGesture` (links, voice
    /// controls, poll options, reply previews) never also fires a reaction.
    /// `TimelineKeyboardDismissController` and `KeyboardDismissOnTap` still
    /// recognize simultaneously because their own delegates return `true`.
    static func shouldRecognizeSimultaneously(with _: UIGestureRecognizer) -> Bool {
        false
    }
}

/// Non-delaying UIKit double-tap recognizer for message bubbles, paired
/// alongside `MessageHoldGesture` inside `MessageActionHold` so child buttons
/// and links keep priority while hold and double-tap coexist cleanly.
struct MessageDoubleTapGesture: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onDoubleTap: () -> Void

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDoubleTap: () -> Void

        init(onDoubleTap: @escaping () -> Void) {
            self.onDoubleTap = onDoubleTap
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !MessageDoubleTapGesturePolicy.ignoresTouch(in: touch.view, stoppingAt: gestureRecognizer.view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf other: UIGestureRecognizer
        ) -> Bool {
            MessageDoubleTapGesturePolicy.shouldRequireFailure(of: other, recognizerView: gestureRecognizer.view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: other)
        }
    }

    static func configuredRecognizer(
        delegate: UIGestureRecognizerDelegate,
        isEnabled: Bool
    ) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.numberOfTapsRequired = 2
        recognizer.numberOfTouchesRequired = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = delegate
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(onDoubleTap: onDoubleTap)
    }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        Self.configuredRecognizer(delegate: context.coordinator, isEnabled: isEnabled)
    }

    func updateUIGestureRecognizer(_ recognizer: UITapGestureRecognizer, context: Context) {
        context.coordinator.onDoubleTap = onDoubleTap
        if recognizer.isEnabled != isEnabled {
            recognizer.isEnabled = isEnabled
        }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended {
            context.coordinator.onDoubleTap()
        }
    }
}
