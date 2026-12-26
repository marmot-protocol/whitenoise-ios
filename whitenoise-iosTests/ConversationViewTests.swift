import MarmotKit
import Observation
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

/// The chats opened in a `ChatStack`, and which of them are still in memory.
@MainActor
@Observable
private final class OpenedChats {
    /// A chat's screen and its view model both keep the callback they are given, and that keeps this.
    private final class Token {}

    var path: [String] = []
    @ObservationIgnored private let tokens = NSMapTable<NSString, Token>.strongToWeakObjects()

    func isInMemory(_ chat: String) -> Bool { tokens.object(forKey: chat as NSString) != nil }

    func onChatListRowUpdated(for chat: String) -> (ChatListRowFfi) -> Void {
        let token = tokens.object(forKey: chat as NSString) ?? Token()
        tokens.setObject(token, forKey: chat as NSString)
        return { _ in _ = token }
    }
}

private struct ChatStack: View {
    @Bindable var chats: OpenedChats
    let state: AppState

    var body: some View {
        NavigationStack(path: $chats.path) {
            Text(verbatim: "Chat list").navigationDestination(for: String.self) { chat in
                ConversationView(chat: group(name: "", id: chat), accountRef: nil, initialAppState: state,
                                 onChatListRowUpdated: chats.onChatListRowUpdated(for: chat))
            }
        }
    }
}

@MainActor
struct ConversationViewTests {
    private func shows(_ text: String, in window: UIWindow) -> Bool {
        window.layoutIfNeeded()
        return accessibilityElement(labeled: text, in: window) != nil
    }

    /// This message is all above the composer, and no arrow leads further down.
    private func isAtTheEnd(with newest: String, in window: UIWindow) -> Bool {
        window.layoutIfNeeded()
        guard let message = accessibilityElement(labeled: newest, in: window),
              let composer = accessibilityElement(labeled: L10n.string("Message"), in: window),
              accessibilityElement(labeled: L10n.string("Scroll down"), in: window) == nil
        else { return false }
        return message.accessibilityFrame.maxY <= composer.accessibilityFrame.minY
    }

    /// With what the app puts around a chat.
    private func host(_ root: some View, state: AppState) -> UIViewController {
        UIHostingController(rootView: root
            .environment(state)
            .environment(state.toastState)
            .environment(state.navigation)
            .environment(AppAppearanceStore(defaults: IsolatedAccountDefaults.make(), themeApplier: { _ in }))
            .environment(ConversationSpeech()))
    }

    /// A chat that stays in memory goes on handling every new message. SwiftUI itself keeps the last closed screen
    /// until the next one opens.
    @Test func aClosedChatIsFreedOnceTheNextOneOpens() async throws {
        let chats = OpenedChats()
        let state = AppState.test()
        let (first, second) = (hex("a1"), hex("b2"))
        try await withHostedWindow(host(ChatStack(chats: chats, state: state), state: state)) { window in
            chats.path = [first]
            // A chat says this only once it has its view model.
            try await eventually { shows(L10n.string("No messages yet"), in: window) }
            #expect(chats.isInMemory(first))
            chats.path = []
            try await eventually { shows("Chat list", in: window) }
            chats.path = [second]
            try await eventually { !chats.isInMemory(first) }
        }
    }

    /// A page that the chat asks for on its way to the newest message, or once there, makes it stay at a row instead.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func theChatFollowsTheNewestMessageAgain(afterSending sends: Bool) async throws {
        try await withTestClient { client in
            let state = AppState.test(client: client)
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Following the newest message did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.accountStore.accounts = [account]
            state.activeAccountRef = account.label
            let chat = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label, name: "Newest", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            func send(_ text: String) async throws -> String {
                try await ComposerMarmotCalls.live.sendText(state, account.label, chat, text, text).messageIdHex
            }
            /// Messages of the same second have no set order.
            func waitForTheNextSecond() async throws {
                let second = Int(Date().timeIntervalSince1970)
                try await eventually { Int(Date().timeIntervalSince1970) > second }
            }
            let oldest = try await send("oldest")
            try await waitForTheNextSecond()
            for index in 0..<110 { _ = try await send("message \(index)") }
            try await waitForTheNextSecond()
            _ = try await send("newest")

            // In a tall window, the newest message is close enough to the older edge of its page to ask for another one.
            // After a send, a low one shows the fault more often.
            let size = CGSize(width: 400, height: sends ? 850 : 1_300)
            let screen = host(NavigationStack {
                ConversationView(chat: group(name: "Newest", id: chat), accountRef: account.label,
                                 initialTargetMessageIdHex: oldest, initialAppState: state)
            }, state: state)
            try await withHostedWindow(screen, frame: CGRect(origin: .zero, size: size)) { window in
                if sends {
                    try await eventually { shows(L10n.string("Scroll down"), in: window) }
                    let composer = accessibilityElement(labeled: L10n.string("Message"), in: window)
                    try #require(composer as? UITextView).insertText("my own")
                    try await press(L10n.string("Send"), in: window)
                } else {
                    try await press(L10n.string("Scroll down"), in: window)
                    // Again while MDK still looks for the newest messages.
                    _ = accessibilityElement(labeled: L10n.string("Scroll down"), in: window)?.accessibilityActivate()
                }
                try await eventually { isAtTheEnd(with: sends ? "my own" : "newest", in: window) }
                // One or two could come in before a page of older messages lands.
                for index in 0..<6 {
                    _ = try await send("new \(index)")
                    try await eventually { isAtTheEnd(with: "new \(index)", in: window) }
                }
            }
        }
    }
}
