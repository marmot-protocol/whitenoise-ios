import SwiftUI
import UIKit

/// Coordinates programmatic pushes on `ChatsListView`'s `NavigationStack` with
/// UIKit's actual modal dismissal and pop-to-root transitions so a pending chat
/// push does not land mid-dismissal and desynchronize `NavigationStack` from
/// `UINavigationController`.
@MainActor
final class PendingChatNavigationGate {
    enum ReadinessOutcome: Equatable, Sendable {
        /// The navigation controller is attached, at root, with no active
        /// presentation, no running transition coordinator, and no pending
        /// SwiftUI sheet state.
        case ready
        /// The wait budget expired while UIKit or SwiftUI still reported an
        /// active transition, presentation, non-root stack, pending sheet, or
        /// missing navigation controller. Callers must preserve the pending
        /// request instead of pushing.
        case notReady
        /// The waiting task was cancelled (for example, by a replacement
        /// navigation request or teardown).
        case cancelled
    }

    private enum TransitionWaitOutcome: Equatable, Sendable {
        case completed
        case registrationFailed
        case timedOut
        case cancelled
    }

    nonisolated static let defaultTimeout: Duration = .seconds(3)
    nonisolated static let defaultPollInterval: Duration = .milliseconds(50)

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
        guard let nav = navigationController else { return false }
        return nav.viewControllers.count <= 1
            && Self.activePresentation(from: nav) == nil
            && Self.activeTransitionCoordinator(from: nav) == nil
    }

    /// Waits for UIKit transitions and sheet dismissals triggered by unwinding
    /// to finish before pushing a new destination onto `NavigationStack`.
    ///
    /// Returns `.ready` only when the navigation controller is attached and
    /// settled at root with no pending sheets or presentations. Returns
    /// `.notReady` if the timeout expires first so callers can preserve the
    /// pending chat request and retry when the blocker clears.
    func waitUntilReadyToPush(
        timeout: Duration = defaultTimeout,
        pollInterval: Duration = defaultPollInterval,
        hasPendingSheet: @MainActor () -> Bool = { false }
    ) async -> ReadinessOutcome {
        // Let SwiftUI flush the dismissal / path-clear transaction to UIKit first.
        await yieldMainTurn()
        if Task.isCancelled { return .cancelled }

        let clock = ContinuousClock()
        var deadline = clock.now.advanced(by: timeout)

        while !Task.isCancelled {
            if let nav = navigationController {
                if let coordinator = Self.activeTransitionCoordinator(from: nav) {
                    let remaining = clock.now.duration(to: deadline)
                    if remaining <= .zero { return .notReady }
                    switch await waitForTransition(coordinator, maxWait: remaining) {
                    case .completed:
                        if Task.isCancelled { return .cancelled }
                        await yieldMainTurn()
                        if Task.isCancelled { return .cancelled }
                        // A real UIKit transition finished; refresh the idle budget
                        // for multi-stage dismissals (e.g., nested -> outer sheet).
                        deadline = clock.now.advanced(by: timeout)
                        continue
                    case .timedOut:
                        return Task.isCancelled ? .cancelled : .notReady
                    case .cancelled:
                        return .cancelled
                    case .registrationFailed:
                        if Task.isCancelled { return .cancelled }
                        let remainingAfterFailure = clock.now.duration(to: deadline)
                        if remainingAfterFailure <= .zero {
                            return .notReady
                        }
                        let sleepStep = remainingAfterFailure < pollInterval
                            ? remainingAfterFailure
                            : pollInterval
                        await waitForSignalOrInterval(sleepStep)
                        continue
                    }
                }

                let presentation = Self.activePresentation(from: nav)
                let atRoot = nav.viewControllers.count <= 1
                if atRoot, presentation == nil, !hasPendingSheet() {
                    return .ready
                }
            }

            let remaining = clock.now.duration(to: deadline)
            if remaining <= .zero {
                return .notReady
            }

            let sleepStep = remaining < pollInterval ? remaining : pollInterval
            await waitForSignalOrInterval(sleepStep)
        }
        return .cancelled
    }

    private func yieldMainTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func waitForSignalOrInterval(_ interval: Duration) async {
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            self?.resumeWaiter(id)
        }
        defer { timer.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[id] = continuation
                if Task.isCancelled {
                    resumeWaiter(id)
                }
            }
        } onCancel: {
            timer.cancel()
            Task { @MainActor [weak self] in
                self?.resumeWaiter(id)
            }
        }
    }

    private func resumeWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func waitForTransition(
        _ coordinator: UIViewControllerTransitionCoordinator,
        maxWait: Duration
    ) async -> TransitionWaitOutcome {
        if Task.isCancelled { return .cancelled }

        let state = TransitionWaitState()
        let timeoutTask = Task { @MainActor in
            do {
                try await Task.sleep(for: maxWait)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            state.resume(with: .timedOut)
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TransitionWaitOutcome, Never>) in
                guard state.install(continuation) else { return }
                if Task.isCancelled {
                    state.resume(with: .cancelled)
                    return
                }
                let scheduled = coordinator.animate(alongsideTransition: nil) { _ in
                    state.resume(with: .completed)
                }
                if !scheduled {
                    state.resume(with: .registrationFailed)
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            Task { @MainActor in
                state.resume(with: .cancelled)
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
        private var continuation: CheckedContinuation<TransitionWaitOutcome, Never>?
        private var pendingOutcome: TransitionWaitOutcome?
        private var isResolved = false

        func install(_ continuation: CheckedContinuation<TransitionWaitOutcome, Never>) -> Bool {
            if let outcome = pendingOutcome {
                pendingOutcome = nil
                continuation.resume(returning: outcome)
                return false
            }
            guard !isResolved else { return false }
            self.continuation = continuation
            return true
        }

        func resume(with outcome: TransitionWaitOutcome) {
            guard !isResolved else { return }
            isResolved = true
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: outcome)
            } else {
                pendingOutcome = outcome
            }
        }
    }
}

/// Routes programmatic dismissal of the diagnostics consent sheet through
/// `DeviceDiagnosticsConsent.finishPrompt(using:)` so notifications and deep
/// links never bypass privacy consent or discard a failed-save retry state.
@MainActor
enum PendingChatDiagnosticsDismissal {
    enum Outcome: Equatable, Sendable {
        /// The consent prompt is not currently presented.
        case notPresented
        /// Consent was durably finalized (declined if still pending), so the
        /// caller may dismiss the sheet and continue navigation.
        case completed
        /// Consent could not be finalized (for example, a save failed or is
        /// already in flight). Keep the sheet and its retry UI visible and
        /// preserve the pending chat request.
        case blocked
    }

    static func dismissIfPresented(
        isPresented: Bool,
        consent: DeviceDiagnosticsConsent,
        source: any DeviceDiagnosticsDataSource
    ) async -> Outcome {
        guard isPresented else { return .notPresented }
        let succeeded = await consent.finishPrompt(using: source)
        return succeeded ? .completed : .blocked
    }
}

/// Attaches a `PendingChatNavigationGate` to the enclosing `UINavigationController`
/// without touching `UINavigationController.delegate`.
struct PendingChatNavigationObserver: UIViewControllerRepresentable {
    let gate: PendingChatNavigationGate
    var onAppearedAtRoot: () -> Void = {}

    func makeUIViewController(context: Context) -> Controller {
        Controller(gate: gate, onAppearedAtRoot: onAppearedAtRoot)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.gate = gate
        controller.onAppearedAtRoot = onAppearedAtRoot
        controller.syncNavigationController()
    }

    final class Controller: UIViewController {
        var gate: PendingChatNavigationGate
        var onAppearedAtRoot: () -> Void

        init(gate: PendingChatNavigationGate, onAppearedAtRoot: @escaping () -> Void) {
            self.gate = gate
            self.onAppearedAtRoot = onAppearedAtRoot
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
            if gate.isSettledAtRoot {
                onAppearedAtRoot()
            }
        }

        func syncNavigationController() {
            gate.attach(to: navigationController)
        }
    }
}
