import SwiftUI
import UIKit

@MainActor
final class TimelineKeyboardDismissController: NSObject, UIGestureRecognizerDelegate {
    var onTap: () -> Void
    private(set) weak var installedScrollView: UIScrollView?

    lazy var recognizer: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(
            target: self,
            action: #selector(handleRecognizedTap)
        )
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = self
        return recognizer
    }()

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
    }

    func install(on scrollView: UIScrollView?) {
        guard installedScrollView !== scrollView else { return }
        installedScrollView?.removeGestureRecognizer(recognizer)
        installedScrollView = scrollView
        scrollView?.addGestureRecognizer(recognizer)
    }

    func uninstall() {
        install(on: nil)
    }

    @objc func handleRecognizedTap() {
        onTap()
    }

    func gestureRecognizer(
        _: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !Self.isCompetingTimelineGesture(otherGestureRecognizer)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === recognizer
            && Self.isCompetingTimelineGesture(otherGestureRecognizer)
    }

    private static func isCompetingTimelineGesture(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer is UIPanGestureRecognizer || recognizer is UILongPressGestureRecognizer
    }
}

struct TimelineKeyboardDismissInstaller: UIViewRepresentable {
    let onTap: () -> Void

    func makeCoordinator() -> TimelineKeyboardDismissController {
        TimelineKeyboardDismissController(onTap: onTap)
    }

    func makeUIView(context: Context) -> TimelineKeyboardDismissAttachmentView {
        let view = TimelineKeyboardDismissAttachmentView()
        view.controller = context.coordinator
        return view
    }

    func updateUIView(_ uiView: TimelineKeyboardDismissAttachmentView, context: Context) {
        context.coordinator.onTap = onTap
        uiView.controller = context.coordinator
        uiView.resolveScrollView()
    }

    static func dismantleUIView(
        _ uiView: TimelineKeyboardDismissAttachmentView,
        coordinator: TimelineKeyboardDismissController
    ) {
        uiView.controller = nil
        coordinator.uninstall()
    }
}

final class TimelineKeyboardDismissAttachmentView: UIView {
    weak var controller: TimelineKeyboardDismissController?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        resolveScrollView()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        resolveScrollView()
        DispatchQueue.main.async { [weak self] in
            self?.resolveScrollView()
        }
    }

    func resolveScrollView() {
        controller?.install(on: enclosingScrollView())
    }

    private func enclosingScrollView() -> UIScrollView? {
        var candidate = superview
        while let view = candidate {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            candidate = view.superview
        }
        return nil
    }
}
