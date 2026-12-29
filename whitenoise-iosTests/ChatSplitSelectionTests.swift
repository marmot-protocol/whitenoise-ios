import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@Suite("Chat split selection", .serialized)
struct ChatSplitSelectionTests {
    @Test func regularWidthUsesTheSplitLayoutAndCompactUsesTheStack() {
        #expect(ChatSplitSelection.layout(for: .regular) == .split)
        #expect(ChatSplitSelection.layout(for: .compact) == .stack)
        #expect(ChatSplitSelection.layout(for: nil) == .stack)
    }

    @Test func detailIdentityFollowsVisibleDetailDestination() {
        let firstNav = UUID()
        let secondNav = UUID()

        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: true,
                showSettings: true,
                showShareInDetail: true,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 1
            ) == .devices(resetGeneration: 1)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: true,
                showSettings: true,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 2
            ) == .devices(resetGeneration: 2)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: true,
                showShareInDetail: true,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 1
            ) == .shareAndConnect(accountIdHex: "acct-1", resetGeneration: 1)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: true,
                showShareInDetail: true,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 2
            ) == .shareAndConnect(accountIdHex: "acct-1", resetGeneration: 2)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: true,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav
            ) == .settingsEmpty
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav
            ) == .chat(navigationId: firstNav)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: secondNav
            ) == .chat(navigationId: secondNav)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: true,
                showMediaLibrary: true,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 2
            ) == .devices(resetGeneration: 2)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showRelays: true,
                showMediaLibrary: true,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav,
                settingsDetailResetGeneration: 3
            ) == .relays(resetGeneration: 3)
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showMediaLibrary: true,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: firstNav
            ) == .mediaLibrary
        )
        #expect(
            ChatSplitSelection.detailIdentity(
                showDevices: false,
                showSettings: false,
                showShareInDetail: false,
                activeAccountIdHex: "acct-1",
                selectedNavigationId: nil
            ) == .chatsEmpty
        )
    }

    @MainActor
    @Test func splitDetailNavigationStackPushesDetailsAndResetsWhenChatChanges() async throws {
        let model = SplitDetailHarnessModel()
        let host = UIHostingController(rootView: SplitDetailHarnessView(model: model))
        host.traitOverrides.horizontalSizeClass = .regular

        try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 1024, height: 768)) { window in
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.conversationAppeared == "chat-1" && model.detailNavigationController != nil
            }
            let nav = try #require(model.detailNavigationController)
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return nav.navigationBar.isHidden
            }

            // Tap conversation header -> Chat Info pushes in the detail column with nav bar restored.
            model.openDetails?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.detailsAppeared == "chat-1" && model.detailsVisible && !nav.navigationBar.isHidden
            }
            #expect(model.detailsAppeared == "chat-1")
            #expect(!nav.navigationBar.isHidden)

            // Back returns to the conversation and hides the nav bar again.
            model.closeDetails?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return !model.detailsVisible && nav.navigationBar.isHidden
            }
            #expect(!model.detailsVisible)
            #expect(nav.navigationBar.isHidden)

            // Push Chat Info -> Contact Profile (2 levels deep), then switch to chat-2 in the sidebar:
            // the detail stack must reset to chat-2 with both pushed screens cleared and nav bar hidden.
            model.openDetails?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.detailsVisible
            }
            model.openNestedProfile?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.profileVisible && nav.viewControllers.count == 3
            }

            model.selectChat("chat-2")
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.conversationAppeared == "chat-2"
                    && !model.detailsVisible
                    && !model.profileVisible
                    && nav.viewControllers.count == 1
                    && nav.navigationBar.isHidden
            }
            #expect(model.conversationAppeared == "chat-2")
            #expect(nav.viewControllers.count == 1)
            #expect(nav.navigationBar.isHidden)

            // Details still opens cleanly on the newly selected chat, and re-selecting the same
            // chat with a fresh navigationId pops back to the conversation.
            model.openDetails?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.detailsAppeared == "chat-2" && model.detailsVisible && !nav.navigationBar.isHidden
            }
            model.selectChat("chat-2")
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return !model.detailsVisible && nav.viewControllers.count == 1 && nav.navigationBar.isHidden
            }

            // Open details + a modal sheet (like Add Members or Edit Group Info), then switch
            // chats: both the sheet and details must dismiss instead of floating over chat-3.
            model.openDetails?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.detailsVisible
            }
            model.openSheet?()
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.sheetVisible
            }

            model.selectChat("chat-3")
            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return model.conversationAppeared == "chat-3"
                    && !model.sheetVisible
                    && !model.detailsVisible
                    && nav.viewControllers.count == 1
                    && nav.navigationBar.isHidden
            }
            #expect(model.conversationAppeared == "chat-3")
            #expect(!model.sheetVisible)
            #expect(!model.detailsVisible)
            #expect(nav.viewControllers.count == 1)
            #expect(nav.navigationBar.isHidden)
        }
    }

    @MainActor
    @Test func splitDetailResetDefersPopUntilInFlightPushFinishes() async throws {
        let root = UIViewController()
        let resetController = SplitDetailNavigationStackReset<String>.Controller(token: "chat-1")
        root.addChild(resetController)
        root.view.addSubview(resetController.view)
        resetController.didMove(toParent: root)

        let navigation = UINavigationController(rootViewController: root)

        try await withHostedWindow(navigation, frame: CGRect(x: 0, y: 0, width: 1024, height: 768)) { window in
            let details = UIViewController()
            navigation.pushViewController(details, animated: true)
            // Immediately trigger a reset while the push transition is still in flight.
            resetController.update(token: "chat-2")

            try await eventually(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return navigation.transitionCoordinator == nil && navigation.viewControllers.count == 1
            }
            #expect(navigation.viewControllers.count == 1)
            #expect(navigation.topViewController === root)
        }
    }

    @Test func accountSwitchClearsTheSelection() {
        let path = ["chat-a"]
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: "account-1", to: "account-2").isEmpty)
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: nil, to: "account-1").isEmpty)
    }

    @Test func unchangedAccountKeepsTheSelection() {
        // A width change does not touch the account, so the selection survives it.
        let path = ["chat-a"]
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: "account-1", to: "account-1") == path)
    }

    @Test func deletedOrLeftChatClearsOnlyThatSelection() {
        #expect(ChatSplitSelection.pathRemoving(["chat-a"], groupIdHex: "chat-a", groupId: { $0 }).isEmpty)
        #expect(ChatSplitSelection.pathRemoving(["chat-a"], groupIdHex: "chat-b", groupId: { $0 }) == ["chat-a"])
    }

    @Test func restoresOnlyForTheAccountItWasStoredUnder() {
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: "account-1") == "chat-a")
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: "account-2") == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: nil) == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: "", storedAccount: "account-1", activeAccount: "account-1") == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: nil, storedAccount: nil, activeAccount: nil) == nil)
    }

    @Test func adjacentChatStopsAtTheEnds() {
        let ids = ["a", "b", "c"]
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: ids, offset: 1) == "b")
        #expect(ChatSplitSelection.adjacentGroupId(to: "b", in: ids, offset: -1) == "a")
        #expect(ChatSplitSelection.adjacentGroupId(to: "c", in: ids, offset: 1) == nil)
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: ids, offset: -1) == nil)
    }

    @Test func adjacentChatWithoutSelectionStartsAtAnEdge() {
        let ids = ["a", "b", "c"]
        #expect(ChatSplitSelection.adjacentGroupId(to: nil, in: ids, offset: 1) == "a")
        #expect(ChatSplitSelection.adjacentGroupId(to: nil, in: ids, offset: -1) == "c")
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: [], offset: 1) == nil)
    }

    @Test func droppedLinksAreNotAttached() {
        let file = URL(fileURLWithPath: "/tmp/photo.jpg")
        let link = URL(string: "https://example.com/page")!
        #expect(ChatSplitSelection.droppedFileURLs([file, link]) == [file])
        #expect(ChatSplitSelection.droppedFileURLs([link]).isEmpty)
    }

    @Test func compactDevicesRouteUnwindsRelaysAndSiblingDestinationsBeforePresenting() {
        #expect(!ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: false,
            showRelays: false,
            showMediaLibrary: false,
            hasOpenChat: false
        ))
        #expect(ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: false,
            showRelays: true,
            showMediaLibrary: false,
            hasOpenChat: false
        ))
        #expect(ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: true,
            showRelays: false,
            showMediaLibrary: false,
            hasOpenChat: false
        ))
        #expect(ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: false,
            showRelays: false,
            showMediaLibrary: true,
            hasOpenChat: false
        ))
        #expect(ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: false,
            showRelays: false,
            showMediaLibrary: false,
            hasOpenChat: true
        ))
        #expect(ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: true,
            showSettings: false,
            showRelays: false,
            showMediaLibrary: false,
            hasOpenChat: false
        ))
    }

    @MainActor
    @Test func compactDevicesRouteResetsPushedDeviceDetailToDevicesList() async throws {
        let model = CompactDevicesRouteHarnessModel()
        let host = UIHostingController(rootView: CompactDevicesRouteHarnessView(model: model))
        host.traitOverrides.horizontalSizeClass = .compact
        try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 390, height: 844)) { window in
            try await eventually {
                window.layoutIfNeeded()
                return model.navigationController != nil && model.openDevices != nil
            }
            model.openDevices?()
            try await eventually {
                window.layoutIfNeeded()
                return model.devicesListVisible
                    && model.navigationController?.viewControllers.count == 2
                    && model.navigationController?.transitionCoordinator == nil
            }

            model.openDeviceDetail?()
            try await eventually {
                window.layoutIfNeeded()
                return model.deviceDetailVisible
                    && model.navigationController?.viewControllers.count == 3
                    && model.navigationController?.transitionCoordinator == nil
            }

            model.pendingDevicesRoute = LocalDevicesNotificationRoute(
                accountIdHex: "acct-1",
                accountRef: "account-1",
                kind: .signIn
            )
            model.consumePendingDevicesRoute?()

            try await eventually {
                window.layoutIfNeeded()
                return model.pendingDevicesRoute == nil
                    && model.devicesListVisible
                    && !model.deviceDetailVisible
                    && model.navigationController?.viewControllers.count == 2
            }
        }
    }
}

@MainActor
@Observable
private final class CompactDevicesRouteHarnessModel {
    var pendingDevicesRoute: LocalDevicesNotificationRoute?
    var devicesListVisible = false
    var deviceDetailVisible = false
    @ObservationIgnored var openDevices: (() -> Void)?
    @ObservationIgnored var openDeviceDetail: (() -> Void)?
    @ObservationIgnored var consumePendingDevicesRoute: (() -> Void)?
    @ObservationIgnored weak var navigationController: UINavigationController?
}

private struct CompactDevicesRouteHarnessView: View {
    @Bindable var model: CompactDevicesRouteHarnessModel
    @State private var path: [String] = []
    @State private var showDevices = false
    @State private var settingsDetailResetGeneration = 0

    var body: some View {
        NavigationStack(path: $path) {
            Text("Chats")
                .background {
                    NavigationControllerObserver { model.navigationController = $0 }
                }
                .onAppear {
                    model.openDevices = { showDevices = true }
                    model.consumePendingDevicesRoute = { consumePendingDevicesRoute() }
                }
                .navigationDestination(isPresented: $showDevices) {
                    CompactDevicesListStub(model: model)
                        .background {
                            SplitDetailNavigationStackReset(token: settingsDetailResetGeneration)
                                .accessibilityHidden(true)
                        }
                }
        }
    }

    private func consumePendingDevicesRoute() {
        guard model.pendingDevicesRoute != nil else { return }
        let needsUnwind = ChatSplitSelection.compactDevicesRouteNeedsUnwind(
            hasObstructingSheet: false,
            showSettings: false,
            showRelays: false,
            showMediaLibrary: false,
            hasOpenChat: !path.isEmpty
        )
        if needsUnwind {
            path = []
            return
        }
        model.pendingDevicesRoute = nil
        if showDevices {
            settingsDetailResetGeneration += 1
        } else {
            showDevices = true
        }
    }
}

private struct CompactDevicesListStub: View {
    @Bindable var model: CompactDevicesRouteHarnessModel
    @State private var showDetail = false

    var body: some View {
        Text("Devices")
            .onAppear {
                model.devicesListVisible = true
                model.openDeviceDetail = { showDetail = true }
            }
            .onDisappear {
                model.devicesListVisible = false
            }
            .navigationDestination(isPresented: $showDetail) {
                Text("Device Detail")
                    .onAppear { model.deviceDetailVisible = true }
                    .onDisappear { model.deviceDetailVisible = false }
            }
    }
}

@MainActor
@Observable
private final class SplitDetailHarnessModel {
    var chatId = "chat-1"
    var navigationId = UUID()
    var conversationAppeared: String?
    var detailsAppeared: String?
    var detailsVisible = false
    var profileVisible = false
    var sheetVisible = false
    @ObservationIgnored var openDetails: (() -> Void)?
    @ObservationIgnored var closeDetails: (() -> Void)?
    @ObservationIgnored var openNestedProfile: (() -> Void)?
    @ObservationIgnored var openSheet: (() -> Void)?
    @ObservationIgnored weak var detailNavigationController: UINavigationController?

    func selectChat(_ id: String) {
        chatId = id
        navigationId = UUID()
    }
}

private struct SplitDetailHarnessView: View {
    @Bindable var model: SplitDetailHarnessModel

    private var detailIdentity: ChatSplitDetailIdentity {
        ChatSplitSelection.detailIdentity(
            showDevices: false,
            showSettings: false,
            showShareInDetail: false,
            activeAccountIdHex: "acct-1",
            selectedNavigationId: model.navigationId
        )
    }

    var body: some View {
        NavigationSplitView {
            Text("Sidebar")
        } detail: {
            NavigationStack {
                SplitDetailConversationStub(model: model, chatId: model.chatId)
                    .id(model.navigationId)
                    .background {
                        SplitDetailNavigationStackReset(token: detailIdentity)
                            .accessibilityHidden(true)
                    }
            }
        }
    }
}

private struct SplitDetailConversationStub: View {
    let model: SplitDetailHarnessModel
    let chatId: String
    @State private var showDetails = false

    var body: some View {
        Text("Chat \(chatId)")
            .toolbar(.hidden, for: .navigationBar)
            .background {
                ConversationNavigationBarVisibility()
                NavigationControllerObserver { model.detailNavigationController = $0 }
            }
            .onAppear {
                model.conversationAppeared = chatId
                model.openDetails = { showDetails = true }
                model.closeDetails = { showDetails = false }
            }
            .navigationDestination(isPresented: $showDetails) {
                SplitDetailDetailsStub(model: model, chatId: chatId)
            }
    }
}

private struct SplitDetailDetailsStub: View {
    let model: SplitDetailHarnessModel
    let chatId: String
    @State private var showProfile = false
    @State private var showSheet = false

    var body: some View {
        Text("Details \(chatId)")
            .navigationTitle("Chat Info")
            .onAppear {
                model.detailsAppeared = chatId
                model.detailsVisible = true
                model.openNestedProfile = { showProfile = true }
                model.openSheet = { showSheet = true }
            }
            .onDisappear {
                model.detailsVisible = false
            }
            .sheet(isPresented: $showSheet) {
                Text("Sheet \(chatId)")
                    .onAppear { model.sheetVisible = true }
                    .onDisappear { model.sheetVisible = false }
            }
            .navigationDestination(isPresented: $showProfile) {
                Text("Profile \(chatId)")
                    .navigationTitle("User Profile")
                    .onAppear { model.profileVisible = true }
                    .onDisappear { model.profileVisible = false }
            }
    }
}

private struct NavigationControllerObserver: UIViewControllerRepresentable {
    let onResolve: (UINavigationController?) -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(onResolve: onResolve)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onResolve = onResolve
        controller.report()
    }

    final class Controller: UIViewController {
        var onResolve: (UINavigationController?) -> Void

        init(onResolve: @escaping (UINavigationController?) -> Void) {
            self.onResolve = onResolve
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            report()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            report()
        }

        func report() {
            onResolve(navigationController)
        }
    }
}
