import SwiftUI

nonisolated struct MessageLinkCopyAction: Sendable, Equatable {
    private enum Identity: Equatable, Sendable {
        case app(ObjectIdentifier)
        case custom(UUID)
    }

    private let identity: Identity
    let perform: @MainActor @Sendable (MessageLinkTarget) -> Void

    init(perform: @escaping @MainActor @Sendable (MessageLinkTarget) -> Void) {
        self.identity = .custom(UUID())
        self.perform = perform
    }

    @MainActor
    init(presenting appState: AppState) {
        self.identity = .app(ObjectIdentifier(appState))
        self.perform = { target in
            Self.copy(target, presenting: appState)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    func callAsFunction(_ target: MessageLinkTarget) {
        perform(target)
    }

    @MainActor
    static func copy(_ target: MessageLinkTarget, presenting appState: AppState) {
        SensitiveClipboard.copyLocalOnly(target.copyText)
        Haptics.tap()
        appState.present(.success(L10n.string("Copied")))
    }
}

extension EnvironmentValues {
    @Entry var copyMessageLink: MessageLinkCopyAction? = nil
}

extension View {
    func messageLinkCopyAccessibilityActions(for blocks: [MarkdownDisplayBlock]?, appState: AppState) -> some View {
        messageLinkCopyAccessibilityActions(
            MessageLinkCopyAccessibilityAction.actions(in: blocks),
            appState: appState
        )
    }

    func messageLinkCopyAccessibilityActions(
        _ actions: [MessageLinkCopyAccessibilityAction],
        appState: AppState
    ) -> some View {
        accessibilityActions {
            ForEach(actions.indices, id: \.self) { index in
                Button(actions[index].title) {
                    MessageLinkCopyAction.copy(actions[index].target, presenting: appState)
                }
            }
        }
    }
}
