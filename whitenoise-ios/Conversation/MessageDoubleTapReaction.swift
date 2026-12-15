import SwiftUI
import UIKit

/// Pure eligibility rules for double-tapping a message bubble to send the
/// user's configured default reaction.
nonisolated enum DoubleTapReactionPolicy {
    static func canReact(
        interactionsEnabled: Bool,
        isNavigating: Bool,
        offersSendActions: Bool,
        messageIdHex: String,
        status: MessageStatus,
        isDeleted: Bool,
        displaysReader: Bool = false,
        usesReviewLayout: Bool = false
    ) -> Bool {
        interactionsEnabled
            && !isNavigating
            && offersSendActions
            && !messageIdHex.isEmpty
            && status != .sending
            && status != .failed
            && !isDeleted
            && !displaysReader
            && !usesReviewLayout
    }
}

/// Pure UIKit gesture arbitration rules for message double-tap recognition.
@MainActor
enum MessageDoubleTapGesturePolicy {
    /// Interactive UIKit controls (such as audio scrubbers or selectable text
    /// views) own their own taps and must not fire a bubble reaction.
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

    static func shouldRecognizeSimultaneously(with other: UIGestureRecognizer) -> Bool {
        !(other is UIPanGestureRecognizer || other is UILongPressGestureRecognizer)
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

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(onDoubleTap: onDoubleTap)
    }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.numberOfTapsRequired = 2
        recognizer.numberOfTouchesRequired = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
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
