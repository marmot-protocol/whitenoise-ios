import SwiftUI
import UIKit

/// Coordinates programmatic pushes on `ChatsListView`'s `NavigationStack` with
/// UIKit's actual modal dismissal and pop-to-root transitions so a pending chat
/// push does not land mid-dismissal and desynchronize `NavigationStack` from
/// `UINavigationController`.
@MainActor
final class PendingChatNavigationGate {
    private weak var navigationController: UINavigationController?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func attach(to navigationController: UINavigationController?) {
        self.navigationController = navigationController
        signalChange()
    }

    func signalChange() {
        guard !waiters.isEmpty else { return }
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values {
            continuation.resume()
        }
    }

    var isSettledAtRoot: Bool {
        guard let nav = navigationController else { return true }
        return nav.viewControllers.count <= 1
            && Self.activePresentation(from: nav) == nil
            && Self.activeTransitionCoordinator(from: nav) == nil
    }

    /// Waits for UIKit transitions and sheet dismissals triggered by unwinding
    /// to finish before pushing a new destination onto `NavigationStack`.
    func waitUntilReadyToPush(hasPendingSheet: @MainActor () -> Bool = { false }) async {
        // Let SwiftUI flush the dismissal / path-clear transaction to UIKit first.
        await yieldMainTurn()
        var idlePassesWithoutTransition = 0

        while !Task.isCancelled {
            guard let nav = navigationController else { return }
            if let coordinator = Self.activeTransitionCoordinator(from: nav) {
                idlePassesWithoutTransition = 0
                await waitForTransition(coordinator)
                await yieldMainTurn()
                continue
            }

            let presentation = Self.activePresentation(from: nav)
            let atRoot = nav.viewControllers.count <= 1
            if atRoot, presentation == nil, !hasPendingSheet() {
                return
            }

            // A sheet or pop has been requested via SwiftUI state, but UIKit may
            // start its next dismissal beat on the following transaction/runloop
            // turn (for example, nested sheet -> outer sheet). Wait on UIKit
            // dismissal/appearance callbacks and transaction completion, bounded
            // so an unrelated modal that nobody is dismissing can never hang.
            idlePassesWithoutTransition += 1
            let isActivelyDismissing = presentation?.isBeingDismissed == true
                || presentation?.presentedViewController?.isBeingDismissed == true
            if !isActivelyDismissing && !hasPendingSheet() && idlePassesWithoutTransition > 8 {
                return
            }
            if idlePassesWithoutTransition > 60 {
                return
            }
            await waitForSignalOrNextFrame()
        }
    }

    private func yieldMainTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func waitForSignalOrNextFrame() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[id] = continuation
                // Wake on the next runloop turn after the current Core Animation
                // transaction commits if no explicit UIKit callback fired first.
                DispatchQueue.main.async { [weak self] in
                    CATransaction.flush()
                    self?.resumeWaiter(id)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWaiter(id)
            }
        }
    }

    private func resumeWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func waitForTransition(_ coordinator: UIViewControllerTransitionCoordinator) async {
        let state = TransitionWaitState()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                state.install(continuation)
                let scheduled = coordinator.animate(alongsideTransition: nil) { _ in
                    state.resume()
                }
                if !scheduled {
                    state.resume()
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.resume()
            }
        }
    }

    private static func activePresentation(from nav: UINavigationController) -> UIViewController? {
        if let presented = nav.presentedViewController {
            return presented
        }
        var ancestor = nav.parent
        while let current = ancestor {
            if let presented = current.presentedViewController {
                return presented
            }
            ancestor = current.parent
        }
        return nil
    }

    private static func activeTransitionCoordinator(
        from nav: UINavigationController
    ) -> UIViewControllerTransitionCoordinator? {
        if let coordinator = nav.transitionCoordinator {
            return coordinator
        }
        var presented = activePresentation(from: nav)
        while let current = presented {
            if let coordinator = current.transitionCoordinator {
                return coordinator
            }
            presented = current.presentedViewController
        }
        return nil
    }

    @MainActor
    private final class TransitionWaitState {
        private var continuation: CheckedContinuation<Void, Never>?

        func install(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }
}

/// Attaches a `PendingChatNavigationGate` to the enclosing `UINavigationController`
/// without touching `UINavigationController.delegate`.
struct PendingChatNavigationObserver: UIViewControllerRepresentable {
    let gate: PendingChatNavigationGate

    func makeUIViewController(context: Context) -> Controller {
        Controller(gate: gate)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.gate = gate
        controller.syncNavigationController()
    }

    final class Controller: UIViewController {
        var gate: PendingChatNavigationGate

        init(gate: PendingChatNavigationGate) {
            self.gate = gate
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            syncNavigationController()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            syncNavigationController()
            gate.signalChange()
        }

        func syncNavigationController() {
            gate.attach(to: navigationController)
        }
    }
}
