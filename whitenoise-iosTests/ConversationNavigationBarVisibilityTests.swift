import MarmotKit
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
@Suite(.serialized)
struct ConversationNavigationBarVisibilityTests {
    @Test func conversationHidesTheBarAndRestoresItForDetailsAndBack() async throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        try await withHostedWindow(navigation) { window in

            let conversation = UIHostingController(rootView:
                Text("Conversation")
                    .background { ConversationNavigationBarVisibility() }
            )
            navigation.pushViewController(conversation, animated: false)
            window.layoutIfNeeded()
            #expect(navigation.navigationBar.isHidden)

            navigation.pushViewController(UIViewController(), animated: false)
            window.layoutIfNeeded()
            #expect(!navigation.navigationBar.isHidden)

            navigation.popViewController(animated: false)
            window.layoutIfNeeded()
            #expect(navigation.navigationBar.isHidden)

            navigation.popViewController(animated: false)
            window.layoutIfNeeded()
            #expect(!navigation.navigationBar.isHidden)
            #expect(navigation.topViewController === root)
        }
    }

    @Test func conversationKeepsTheBarHiddenWhenRebuiltInPlace() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let identity = RebuildIdentity()
        try await withHostedWindow(navigation) { window in
            navigation.pushViewController(
                UIHostingController(rootView: RebuildingConversation(identity: identity)),
                animated: false
            )
            try await settleLayout(window) { navigation.navigationBar.isHidden }
            #expect(navigation.navigationBar.isHidden)

            identity.generation += 1
            try await settleLayout(window) { navigation.navigationBar.isHidden }
            #expect(navigation.navigationBar.isHidden)

            navigation.popViewController(animated: false)
            try await settleLayout(window) { !navigation.navigationBar.isHidden }
            #expect(!navigation.navigationBar.isHidden)
        }
    }

    @Test func conversationKeepsTheBarHiddenWhenAReplacedConversationLeavesLate() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        try await withHostedWindow(navigation) { window in
            let (outgoingScreen, outgoing) = ManualAppearanceScreen.make()
            navigation.pushViewController(outgoingScreen, animated: false)
            outgoing.beginAppearanceTransition(true, animated: false)
            outgoing.endAppearanceTransition()
            window.layoutIfNeeded()

            navigation.pushViewController(
                UIHostingController(rootView:
                    Text("Conversation")
                        .background { ConversationNavigationBarVisibility() }
                ),
                animated: false
            )
            window.layoutIfNeeded()
            #expect(navigation.navigationBar.isHidden)

            outgoing.beginAppearanceTransition(false, animated: false)
            outgoing.endAppearanceTransition()
            window.layoutIfNeeded()
            #expect(navigation.navigationBar.isHidden)
        }
    }

    @Test func conversationKeepsTheBarHiddenWhenOutgoingLeavesBeforeIncomingAppears() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        try await withHostedWindow(navigation) { window in
            let (outgoingScreen, outgoing) = ManualAppearanceScreen.make()
            navigation.pushViewController(outgoingScreen, animated: false)
            outgoing.beginAppearanceTransition(true, animated: false)
            outgoing.endAppearanceTransition()
            window.layoutIfNeeded()
            #expect(navigation.isNavigationBarHidden)

            // Incoming conversation is already on top, but its own viewWillAppear has not run yet.
            let (incomingScreen, _) = ManualAppearanceScreen.make()
            navigation.pushViewController(incomingScreen, animated: false)
            outgoing.beginAppearanceTransition(false, animated: false)
            outgoing.endAppearanceTransition()
            window.layoutIfNeeded()

            #expect(navigation.isNavigationBarHidden)
        }
    }

    @Test func conversationHidesTheBarWhenItAppearsBeforeJoiningTheStack() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        try await withHostedWindow(navigation) { window in
            let (screen, conversation) = ManualAppearanceScreen.make()
            conversation.beginAppearanceTransition(true, animated: false)
            navigation.pushViewController(screen, animated: false)
            window.layoutIfNeeded()

            conversation.endAppearanceTransition()
            window.layoutIfNeeded()
            #expect(navigation.navigationBar.isHidden)
        }
    }

    @Test func nestedSheetDismissalPushesConversationOnceWithHiddenNavigationBar() async throws {
        let state = GatedNavigationState()
        let host = UIHostingController(rootView: GatedNavigationHost(state: state))
        try await withHostedWindow(host) { window in
            let nav = try #require(Self.findNavigationController(in: host))

            state.showOuterSheet = true
            try await eventually { nav.presentedViewController != nil }
            state.showInnerSheet = true
            try await eventually { nav.presentedViewController?.presentedViewController != nil }

            // Unwind nested New Message -> Chooser/Profile sheets and wait for the gate before pushing.
            state.triggerSheetDismiss += 1
            state.showOuterSheet = false
            state.path = []
            let outcome = await state.gate.waitUntilReadyToPush {
                state.showOuterSheet || state.secondarySheetVisible
            }
            #expect(outcome == .ready)
            state.path = ["chat-1"]

            try await eventually {
                nav.viewControllers.count == 2
                    && nav.transitionCoordinator == nil
                    && state.conversationAppears == 1
            }
            window.layoutIfNeeded()

            #expect(state.path == ["chat-1"])
            #expect(nav.viewControllers.count == 2)
            #expect(nav.isNavigationBarHidden)
            #expect(nav.presentedViewController == nil)
            #expect(state.conversationAppears == 1)

            // Navigating to Details restores the system bar; returning hides it; returning to Chats restores it.
            state.path = ["chat-1", "details"]
            try await eventually { nav.viewControllers.count == 3 && !nav.isNavigationBarHidden }
            #expect(!nav.isNavigationBarHidden)

            state.path = ["chat-1"]
            try await eventually { nav.viewControllers.count == 2 && nav.isNavigationBarHidden }
            #expect(nav.isNavigationBarHidden)

            state.path = []
            try await eventually { nav.viewControllers.count == 1 && !nav.isNavigationBarHidden }
            #expect(!nav.isNavigationBarHidden)
        }
    }

    @Test func singleSheetDismissalAndDeepStackUnwindKeepNavigationBarHiddenOnTargetConversation() async throws {
        let state = GatedNavigationState()
        let host = UIHostingController(rootView: GatedNavigationHost(state: state))
        try await withHostedWindow(host) { window in
            let nav = try #require(Self.findNavigationController(in: host))

            // Start inside an existing conversation with a sheet open (e.g. details -> profile -> New Message).
            state.path = ["chat-1"]
            try await eventually { nav.viewControllers.count == 2 && nav.isNavigationBarHidden }

            state.showOuterSheet = true
            try await eventually { nav.presentedViewController != nil }

            state.triggerSheetDismiss += 1
            state.showOuterSheet = false
            state.path = []
            let outcome = await state.gate.waitUntilReadyToPush {
                state.showOuterSheet || state.secondarySheetVisible
            }
            #expect(outcome == .ready)
            state.path = ["chat-2"]

            try await eventually {
                nav.viewControllers.count == 2
                    && nav.transitionCoordinator == nil
                    && nav.isNavigationBarHidden
            }
            window.layoutIfNeeded()

            #expect(state.path == ["chat-2"])
            #expect(nav.viewControllers.count == 2)
            #expect(nav.isNavigationBarHidden)
            #expect(nav.presentedViewController == nil)
        }
    }

    @Test func gateReportsNotReadyWithoutNavigationControllerAndWakesOnAttach() async {
        let gate = PendingChatNavigationGate()
        #expect(!gate.isSettledAtRoot)

        let missingOutcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(60),
            pollInterval: .milliseconds(20)
        )
        #expect(missingOutcome == .notReady)

        let nav = UINavigationController(rootViewController: UIViewController())
        let waitTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(2),
                pollInterval: .milliseconds(200)
            )
        }
        await Task.yield()
        gate.attach(to: nav)

        #expect(await waitTask.value == .ready)
        #expect(gate.isSettledAtRoot)
    }

    @Test func gateReturnsNotReadyWhenWaitExhaustsWithPendingSheetOrNonRootStack() async {
        let nav = UINavigationController(rootViewController: UIViewController())
        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        // Pending SwiftUI sheet stays true: exhausted wait must return .notReady, never .ready.
        let pendingSheetOutcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(60),
            pollInterval: .milliseconds(20)
        ) { true }
        #expect(pendingSheetOutcome == .notReady)

        // Non-root navigation stack: exhausted wait must return .notReady.
        nav.pushViewController(UIViewController(), animated: false)
        let nonRootOutcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(60),
            pollInterval: .milliseconds(20)
        )
        #expect(nonRootOutcome == .notReady)
    }

    @Test func gateAwaitsDelayedTransitionAndWakesWhenBlockerClears() async throws {
        let nav = UINavigationController(rootViewController: UIViewController())
        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        var pollCount = 0
        let enteredWaitLoop = TestLatch()
        var sheetPending = true
        let waitTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(2),
                pollInterval: .milliseconds(20)
            ) {
                pollCount += 1
                if pollCount >= 2 {
                    enteredWaitLoop.signal()
                }
                return sheetPending
            }
        }

        // Wait deterministically until the gate has polled across intervals
        // without prematurely returning `.ready`, then clear the blocker.
        try await enteredWaitLoop.wait()
        sheetPending = false
        gate.signalChange()

        #expect(await waitTask.value == .ready)
    }

    @Test func gateSupportsCancellationAndReplacementRequest() async {
        let nav = UINavigationController(rootViewController: UIViewController())
        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        var sheetPending = true
        let firstTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(2),
                pollInterval: .milliseconds(100)
            ) { sheetPending }
        }
        await Task.yield()

        // Cancel the first request and start a replacement request.
        firstTask.cancel()
        #expect(await firstTask.value == .cancelled)

        let replacementTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(2),
                pollInterval: .milliseconds(100)
            ) { sheetPending }
        }
        await Task.yield()
        sheetPending = false
        gate.signalChange()

        #expect(await replacementTask.value == .ready)
    }

    @Test func diagnosticsDismissalDurablyDeclinesAndPreservesRetryUIOnFailure() async {
        let source = DiagnosticsTestSource()
        source.decision = .acceptanceRequired
        let consent = DeviceDiagnosticsConsent()
        await consent.reload(using: source)

        // When not presented, navigation proceeds without touching consent.
        let notPresented = await PendingChatDiagnosticsDismissal.dismissIfPresented(
            isPresented: false,
            consent: consent,
            source: source
        )
        #expect(notPresented == .notPresented)
        #expect(source.writes.isEmpty)

        // Failed save must block dismissal, preserve errorMessage for retry UI, and not record a grant/decline.
        source.failSave = true
        let blockedOnFailure = await PendingChatDiagnosticsDismissal.dismissIfPresented(
            isPresented: true,
            consent: consent,
            source: source
        )
        #expect(blockedOnFailure == .blocked)
        #expect(consent.errorMessage != nil)
        #expect(source.writes.isEmpty)

        // A second arrival while retry error is visible stays blocked and preserves errorMessage.
        source.failSave = false
        let blockedWhileErrorVisible = await PendingChatDiagnosticsDismissal.dismissIfPresented(
            isPresented: true,
            consent: consent,
            source: source
        )
        #expect(blockedWhileErrorVisible == .blocked)
        #expect(consent.errorMessage != nil)
        #expect(source.writes.isEmpty)

        // After user reloads and save succeeds, dismissal durably declines usage consent.
        await consent.reload(using: source)
        let completed = await PendingChatDiagnosticsDismissal.dismissIfPresented(
            isPresented: true,
            consent: consent,
            source: source
        )
        #expect(completed == .completed)
        #expect(source.writes == [false])
        #expect(source.decision == .declined)
        #expect(!consent.pending)
    }

    @Test func persistentTransitionTimesOutWithNotReadyPreservesRequestAndIgnoresLateCallback() async throws {
        let nav = StubTransitionNavigationController(rootViewController: UIViewController())
        let coordinator = StubTransitionCoordinator()
        nav.stubTransitionCoordinator = coordinator

        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        var pendingChatId: String? = "chat-pending"
        let outcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(80),
            pollInterval: .milliseconds(20)
        )
        if outcome == .ready {
            pendingChatId = nil
        }

        #expect(outcome == .notReady)
        #expect(coordinator.registrationAttempts == 1)
        #expect(pendingChatId == "chat-pending")

        // A late UIKit completion callback after timeout must not crash or double-resume.
        nav.stubTransitionCoordinator = nil
        coordinator.complete()

        // Once the persistent transition finally clears, a retry can establish readiness.
        let retryOutcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(200),
            pollInterval: .milliseconds(20)
        )
        if retryOutcome == .ready {
            pendingChatId = nil
        }
        #expect(retryOutcome == .ready)
        #expect(pendingChatId == nil)
    }

    @Test func failedTransitionRegistrationDoesNotRefreshBudgetOrReportPrematureReady() async throws {
        let nav = StubTransitionNavigationController(rootViewController: UIViewController())
        let persistentFailure = StubTransitionCoordinator(shouldSchedule: false)
        nav.stubTransitionCoordinator = persistentFailure

        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        let timeoutOutcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(80),
            pollInterval: .milliseconds(20)
        )
        #expect(timeoutOutcome == .notReady)
        #expect(persistentFailure.registrationAttempts >= 1)
        #expect(persistentFailure.registrationAttempts < 50)

        // When a failed registration clears before the budget expires, the gate wakes and succeeds.
        let registered = TestLatch()
        let transientFailure = StubTransitionCoordinator(shouldSchedule: false) {
            registered.signal()
        }
        nav.stubTransitionCoordinator = transientFailure
        let waitTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(2),
                pollInterval: .milliseconds(100)
            )
        }
        try await registered.wait()
        nav.stubTransitionCoordinator = nil
        gate.signalChange()
        #expect(await waitTask.value == .ready)
    }

    @Test func multiStageTransitionCompletionRefreshesBudgetAcrossStages() async throws {
        let nav = StubTransitionNavigationController(rootViewController: UIViewController())
        let stage1Registered = TestLatch()
        let stage2Registered = TestLatch()
        let stage1 = StubTransitionCoordinator { stage1Registered.signal() }
        let stage2 = StubTransitionCoordinator { stage2Registered.signal() }
        nav.stubTransitionCoordinator = stage1

        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        let clock = ContinuousClock()
        let start = clock.now
        let stageBudget: Duration = .milliseconds(300)
        let waitTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: stageBudget,
                pollInterval: .milliseconds(20)
            )
        }

        // Let stage 1 consume more than half a budget before genuinely completing into stage 2.
        try await stage1Registered.wait()
        try await eventually { clock.now >= start.advanced(by: .milliseconds(160)) }
        nav.stubTransitionCoordinator = stage2
        stage1.complete()

        // Let total elapsed exceed a single stageBudget while stage 2 stays within its refreshed budget.
        try await stage2Registered.wait()
        try await eventually { clock.now >= start.advanced(by: .milliseconds(320)) }
        nav.stubTransitionCoordinator = nil
        stage2.complete()

        #expect(await waitTask.value == .ready)
        #expect(stage1.registrationAttempts == 1)
        #expect(stage2.registrationAttempts == 1)
    }

    @Test func cancellingActiveTransitionReturnsCancelledAndIgnoresLateCallback() async throws {
        let nav = StubTransitionNavigationController(rootViewController: UIViewController())
        let registered = TestLatch()
        let coordinator = StubTransitionCoordinator { registered.signal() }
        nav.stubTransitionCoordinator = coordinator

        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        let waitTask = Task { @MainActor in
            await gate.waitUntilReadyToPush(
                timeout: .seconds(5),
                pollInterval: .milliseconds(50)
            )
        }

        try await registered.wait()
        waitTask.cancel()
        #expect(await waitTask.value == .cancelled)

        // Late UIKit completion after cancellation must be a safe no-op.
        nav.stubTransitionCoordinator = nil
        coordinator.complete()
    }

    @Test func synchronousTransitionCompletionHandlesFalseReturnWithoutDoubleResume() async {
        let nav = StubTransitionNavigationController(rootViewController: UIViewController())
        let coordinator = StubTransitionCoordinator(shouldSchedule: false, completeSynchronously: true)
        coordinator.onSynchronousComplete = {
            nav.stubTransitionCoordinator = nil
        }
        nav.stubTransitionCoordinator = coordinator

        let gate = PendingChatNavigationGate()
        gate.attach(to: nav)

        let outcome = await gate.waitUntilReadyToPush(
            timeout: .milliseconds(200),
            pollInterval: .milliseconds(20)
        )
        #expect(outcome == .ready)
        #expect(coordinator.registrationAttempts == 1)
    }

    private static func findNavigationController(in root: UIViewController) -> UINavigationController? {
        if let nav = root as? UINavigationController { return nav }
        for child in root.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }
}

private final class StubTransitionNavigationController: UINavigationController {
    var stubTransitionCoordinator: (any UIViewControllerTransitionCoordinator)?

    override var transitionCoordinator: (any UIViewControllerTransitionCoordinator)? {
        stubTransitionCoordinator ?? super.transitionCoordinator
    }
}

@MainActor
private final class StubTransitionCoordinator: NSObject, UIViewControllerTransitionCoordinator {
    let shouldSchedule: Bool
    let completeSynchronously: Bool
    var onRegister: (() -> Void)?
    var onSynchronousComplete: (() -> Void)?
    private(set) var registrationAttempts = 0
    private var completions: [(any UIViewControllerTransitionCoordinatorContext) -> Void] = []
    private let dummyContainer = UIView()

    init(
        shouldSchedule: Bool = true,
        completeSynchronously: Bool = false,
        onRegister: (() -> Void)? = nil
    ) {
        self.shouldSchedule = shouldSchedule
        self.completeSynchronously = completeSynchronously
        self.onRegister = onRegister
    }

    func complete() {
        let pending = completions
        completions.removeAll()
        for completion in pending {
            completion(self)
        }
    }

    var isAnimated: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .automatic }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { true }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { 0.3 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 1 }
    var completionCurve: UIView.AnimationCurve { .easeInOut }
    var containerView: UIView { dummyContainer }
    var targetTransform: CGAffineTransform { .identity }

    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? {
        nil
    }

    func view(forKey key: UITransitionContextViewKey) -> UIView? {
        nil
    }

    func animate(
        alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool {
        registrationAttempts += 1
        onRegister?()
        if completeSynchronously {
            onSynchronousComplete?()
            completion?(self)
            return shouldSchedule
        }
        guard shouldSchedule else { return false }
        if let completion {
            completions.append(completion)
        }
        return true
    }

    func animateAlongsideTransition(
        in view: UIView?,
        animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }

    func notifyWhenInteractionEnds(
        _ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void
    ) {}

    func notifyWhenInteractionChanges(
        _ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void
    ) {}
}

private final class ManualAppearanceScreen: UIViewController {
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }

    static func make() -> (ManualAppearanceScreen, ConversationNavigationBarVisibility.Controller) {
        let screen = ManualAppearanceScreen()
        let conversation = ConversationNavigationBarVisibility.Controller()
        screen.addChild(conversation)
        screen.view.addSubview(conversation.view)
        conversation.didMove(toParent: screen)
        return (screen, conversation)
    }
}

@MainActor @Observable
private final class RebuildIdentity {
    var generation = 0
}

private struct RebuildingConversation: View {
    let identity: RebuildIdentity

    var body: some View {
        Text("Conversation")
            .background {
                ConversationNavigationBarVisibility()
                    .id(identity.generation)
            }
    }
}

@MainActor @Observable
private final class GatedNavigationState {
    var path: [String] = []
    var showOuterSheet = false
    var showInnerSheet = false
    var secondarySheetVisible = false
    var triggerSheetDismiss = 0
    var conversationAppears = 0
    let gate = PendingChatNavigationGate()
}

private struct GatedSheetContent: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: GatedNavigationState

    var body: some View {
        NavigationStack {
            Text("New Message")
                .sheet(isPresented: $state.showInnerSheet) {
                    Text("Conversation Chooser")
                }
        }
        .onChange(of: state.triggerSheetDismiss) { _, _ in
            dismiss()
        }
    }
}

private struct GatedNavigationHost: View {
    @Bindable var state: GatedNavigationState

    var body: some View {
        NavigationStack(path: $state.path) {
            List { Text("Chats") }
                .navigationTitle("Chats")
                .background {
                    PendingChatNavigationObserver(gate: state.gate)
                        .accessibilityHidden(true)
                }
                .navigationDestination(for: String.self) { value in
                    if value == "details" {
                        Text("Details")
                            .navigationTitle("Details")
                    } else {
                        Text("Conversation \(value)")
                            .navigationTitle("")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar(.hidden, for: .navigationBar)
                            .onAppear { state.conversationAppears += 1 }
                            .background {
                                ConversationNavigationBarVisibility()
                                    .accessibilityHidden(true)
                            }
                    }
                }
                .sheet(isPresented: $state.showOuterSheet, onDismiss: {
                    state.secondarySheetVisible = false
                    state.gate.signalChange()
                }) {
                    GatedSheetContent(state: state)
                        .onAppear { state.secondarySheetVisible = true }
                }
        }
    }
}
