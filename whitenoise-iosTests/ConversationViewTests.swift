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
    var target: String?

    var body: some View {
        NavigationStack(path: $chats.path) {
            Text(verbatim: "Chat list").navigationDestination(for: String.self) { chat in
                ConversationView(chat: group(name: "", id: chat), accountRef: state.activeAccountRef,
                                 initialTargetMessageIdHex: target, initialAppState: state,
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

    private func descendants(_ view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(descendants)
    }

    /// Sends a user from the + menu, as the reader does. Returns the name on the card.
    private func sendUser(_ accountIdHex: String, in window: UIWindow) async throws -> String {
        try await press(L10n.string("Add attachment"), in: window)
        var entry: UIAction?
        try await eventually {
            for case let interaction as UIContextMenuInteraction in descendants(window).flatMap(\.interactions) {
                interaction.updateVisibleMenu { menu in
                    let entries = menu.children.compactMap { $0 as? UIAction }
                    // Until the chat can send, the menu has no stickers, and this entry only shows a warning.
                    if entries.contains(where: { $0.title == L10n.string("Stickers") }) {
                        entry = entries.first { $0.title == L10n.string("User") }
                    }
                    return menu
                }
            }
            return entry != nil
        }
        entry?.performWithSender(nil, target: nil)

        var search: UITextField?
        try await eventually {
            search = descendants(window).lazy.compactMap { $0 as? UITextField }.first
            return search != nil && window.rootViewController?.presentedViewController?.isBeingPresented == false
        }
        search?.insertText(try #require(IdentityPresentation.canonicalNpub(accountIdHex: accountIdHex)))
        let name = IdentityPresentation.text(accountIdHex: accountIdHex)
        // The row also reads the letter in its avatar.
        try await press("N, \(name)", in: window)
        try await eventually { window.rootViewController?.presentedViewController == nil }
        return name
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

    /// A chat in a real runtime that no relay answers.
    private struct Chat {
        let client: MarmotClient
        let state: AppState
        let account: String
        let id: String

        func send(_ text: String) async throws -> String {
            try await ComposerMarmotCalls.live.sendText(state, account, id, text, text).messageIdHex
        }
    }

    /// Messages of the same second have no set order.
    private func waitForTheNextSecond() async throws {
        let second = Int(Date().timeIntervalSince1970)
        try await eventually { Int(Date().timeIntervalSince1970) > second }
    }

    private func withChat(_ body: (Chat) async throws -> Void) async throws {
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
            let id = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label, name: "Newest", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            try await body(Chat(client: client, state: state, account: account.label, id: id))
        }
    }

    /// SwiftUI keeps the list at its end only from exactly there. A scroll of the chat can leave it up to a point above,
    /// which depends on how the heights of the messages add up.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: 30..<33)
    func theLastMessageStaysAboveTheComposerWhenAnEditMakesItLonger(after messages: Int) async throws {
        try await withChat { chat in
            for index in 0..<messages { _ = try await chat.send("message \(index)") }
            try await waitForTheNextSecond()
            let last = try await chat.send("last")
            let chats = OpenedChats()
            let screen = host(ChatStack(chats: chats, state: chat.state), state: chat.state)
            try await withHostedWindow(screen, frame: CGRect(x: 0, y: 0, width: 400, height: 850)) { window in
                chats.path = [chat.id]
                try await eventually { isAtTheEnd(with: "last", in: window) }
                let longer = "edited" + String(repeating: " word", count: 60)
                _ = try await chat.client.editMessage(accountRef: chat.account, groupIdHex: chat.id, targetMessageId: last,
                                                      content: longer)
                try await eventually { isAtTheEnd(with: longer, in: window) }
            }
        }
    }

    /// What the reader sends from far back, or nothing and presses the arrow. A user goes out from the + menu, where the
    /// chat starts to follow before it has a bubble.
    enum Sent: CaseIterable { case nothing, text, user }

    /// A page that the chat asks for on its way to the newest message, or once there, makes it stay at a row instead.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: Sent.allCases)
    func theChatFollowsTheNewestMessageAgain(afterSending sent: Sent) async throws {
        try await withChat { chat in
            let oldest = try await chat.send("oldest")
            try await waitForTheNextSecond()
            for index in 0..<110 { _ = try await chat.send("message \(index)") }
            try await waitForTheNextSecond()
            if sent == .user {
                // With tall messages last, iOS 27 still counts their first row as visible once the list is at its end.
                for index in 0..<10 { _ = try await chat.send("tall \(index)" + String(repeating: "\nline", count: 10)) }
                try await waitForTheNextSecond()
            }
            _ = try await chat.send("newest")

            // In a tall window, the newest message is close enough to the older edge of its page to ask for another one.
            // After a send, a low one shows the fault more often.
            let size = CGSize(width: 400, height: sent == .nothing ? 1_300 : 850)
            let chats = OpenedChats()
            let screen = host(ChatStack(chats: chats, state: chat.state, target: oldest), state: chat.state)
            try await withHostedWindow(screen, frame: CGRect(origin: .zero, size: size)) { window in
                chats.path = [chat.id]
                try await eventually { shows(L10n.string("Scroll down"), in: window) }
                var last = "newest"
                switch sent {
                case .nothing:
                    try await press(L10n.string("Scroll down"), in: window)
                    // Again while MDK still looks for the newest messages.
                    _ = accessibilityElement(labeled: L10n.string("Scroll down"), in: window)?.accessibilityActivate()
                case .text:
                    last = "my own"
                    let composer = accessibilityElement(labeled: L10n.string("Message"), in: window)
                    try #require(composer as? UITextView).insertText(last)
                    try await press(L10n.string("Send"), in: window)
                case .user:
                    last = try await sendUser(hex("c3"), in: window)
                }
                // Before the newest messages come in, a sent one is below the older ones.
                try await eventually { shows("newest", in: window) && isAtTheEnd(with: last, in: window) }
                // One or two could come in before a page of older messages lands.
                for index in 0..<6 {
                    _ = try await chat.send("new \(index)")
                    try await eventually { isAtTheEnd(with: "new \(index)", in: window) }
                }

                // Where the newest messages don't fill the screen, nobody can scroll up to older ones.
                let list = try #require(descendants(window).lazy.compactMap { $0 as? UIScrollView }.first { !($0 is UITextView) })
                window.frame.size.height = 4_000
                try await eventually {
                    window.layoutIfNeeded()
                    return list.contentSize.height > window.frame.height
                }
            }
        }
    }
}
