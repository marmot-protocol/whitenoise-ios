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
            await state.gate.waitUntilReadyToPush {
                state.showOuterSheet || state.secondarySheetVisible
            }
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
            await state.gate.waitUntilReadyToPush {
                state.showOuterSheet || state.secondarySheetVisible
            }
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

    private static func findNavigationController(in root: UIViewController) -> UINavigationController? {
        if let nav = root as? UINavigationController { return nav }
        for child in root.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }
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
