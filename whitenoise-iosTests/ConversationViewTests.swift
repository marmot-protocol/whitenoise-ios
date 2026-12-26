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

    /// A chat that stays in memory goes on handling every new message. SwiftUI itself keeps the last closed screen
    /// until the next one opens.
    @Test func aClosedChatIsFreedOnceTheNextOneOpens() async throws {
        let chats = OpenedChats()
        let state = AppState.test()
        let host = UIHostingController(rootView: ChatStack(chats: chats, state: state)
            .environment(state)
            .environment(state.toastState)
            .environment(state.navigation)
            .environment(AppAppearanceStore(defaults: IsolatedAccountDefaults.make(), themeApplier: { _ in }))
            .environment(ConversationSpeech()))
        let (first, second) = (hex("a1"), hex("b2"))
        try await withHostedWindow(host) { window in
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
}
