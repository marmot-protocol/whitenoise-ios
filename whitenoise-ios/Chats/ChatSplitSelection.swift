import SwiftUI
import UIKit

/// Colors for sidebar rows (chat list and Settings). The selection grey uses the
/// same tone as the received bubble, under its own name so the two can change independently.
enum SidebarPalette {
    static let selectionBackground = Color(uiColor: .systemGray5)
    static let label = Color(uiColor: .label)
}

/// Chat list layout: a sidebar with the selected conversation beside it at
/// regular width, the single-stack layout otherwise.
enum ChatSplitLayout: Equatable {
    case stack
    case split
}

/// Identifies the root screen in the regular-width detail `NavigationStack`.
/// Changing it resets pushed detail pages (e.g. Chat Info or a sender profile)
/// when the user picks another chat or switches/re-taps Settings detail screens.
enum ChatSplitDetailIdentity: Hashable {
    case devices(resetGeneration: Int)
    case relays(resetGeneration: Int)
    case mediaLibrary
    case shareAndConnect(accountIdHex: String, resetGeneration: Int)
    case chat(navigationId: UUID)
    case settingsEmpty
    case chatsEmpty
}

/// Pure decisions behind the chat list's selection. The selection itself is the
/// list's navigation path, read by both layouts, so these rules run on it.
enum ChatSplitSelection {
    /// Widest line for the composer and Settings in the regular-width detail column.
    /// Phones are narrower than this, so they are unaffected.
    static let readableContentWidth: CGFloat = 680

    static func layout(for sizeClass: UserInterfaceSizeClass?) -> ChatSplitLayout {
        sizeClass == .regular ? .split : .stack
    }

    /// A selection belongs to one account; a switch (or first activation) drops it.
    static func pathAfterAccountChange<T>(_ path: [T], from oldAccount: String?, to newAccount: String?) -> [T] {
        oldAccount == newAccount ? path : []
    }

    /// Removes a chat that was left or deleted, so the detail column does not show it.
    static func pathRemoving<T>(
        _ path: [T], groupIdHex: String, groupId: (T) -> String
    ) -> [T] {
        path.filter { groupId($0) != groupIdHex }
    }

    /// The stored chat to restore into the split detail, only for the account it was stored under.
    static func restoredGroupId(stored: String?, storedAccount: String?, activeAccount: String?) -> String? {
        guard let stored, !stored.isEmpty, storedAccount == activeAccount, activeAccount != nil else { return nil }
        return stored
    }

    /// Only local files can be attached. A link dragged from another app arrives as a URL too.
    static func droppedFileURLs(_ urls: [URL]) -> [URL] {
        urls.filter(\.isFileURL)
    }

    /// Identifies the detail column's stack root so switching chats or Settings
    /// detail destinations (or re-tapping Share & Connect / Devices) discards
    /// pushed screens (Chat Info, profiles, etc.).
    static func detailIdentity(
        showDevices: Bool,
        showRelays: Bool = false,
        showMediaLibrary: Bool = false,
        showSettings: Bool,
        showShareInDetail: Bool,
        activeAccountIdHex: String?,
        selectedNavigationId: UUID?,
        settingsDetailResetGeneration: Int = 0
    ) -> ChatSplitDetailIdentity {
        if showDevices {
            return .devices(resetGeneration: settingsDetailResetGeneration)
        }
        if showRelays {
            return .relays(resetGeneration: settingsDetailResetGeneration)
        }
        if showMediaLibrary {
            return .mediaLibrary
        }
        if showSettings, showShareInDetail, let activeAccountIdHex {
            return .shareAndConnect(
                accountIdHex: activeAccountIdHex,
                resetGeneration: settingsDetailResetGeneration
            )
        }
        if !showSettings, let selectedNavigationId {
            return .chat(navigationId: selectedNavigationId)
        }
        return showSettings ? .settingsEmpty : .chatsEmpty
    }

    /// Whether consuming a pending Devices route in compact stack layout must
    /// unwind an active sibling destination, pushed chat, or obstructing sheet
    /// before presenting `LinkedDevicesView`.
    static func compactDevicesRouteNeedsUnwind(
        hasObstructingSheet: Bool,
        showSettings: Bool,
        showRelays: Bool,
        showMediaLibrary: Bool,
        hasOpenChat: Bool
    ) -> Bool {
        hasObstructingSheet || showSettings || showRelays || showMediaLibrary || hasOpenChat
    }

    /// The neighbouring chat for Option-Up/Down. From no selection, Down picks the first and Up the last.
    static func adjacentGroupId(to current: String?, in ids: [String], offset: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return offset > 0 ? ids.first : ids.last
        }
        let target = index + offset
        return ids.indices.contains(target) ? ids[target] : nil
    }
}

extension EnvironmentValues {
    /// Set by the regular-width detail column. Lets a chat's back button clear the
    /// selection instead of calling `dismiss`, which has no stack to pop there.
    @Entry var chatDetailClose: (() -> Void)? = nil
}

/// Pops pushed screens (Chat Info, Group Info, sender profiles, scanned profiles)
/// from the regular-width detail `NavigationStack` when its root identity changes.
/// SwiftUI's `navigationDestination(isPresented:)` does not populate `NavigationPath`,
/// and attaching `.id(...)` directly to `NavigationStack` inside `NavigationSplitView`
/// detaches the detail column's navigation controller.
struct SplitDetailNavigationStackReset<Token: Equatable>: UIViewControllerRepresentable {
    let token: Token

    func makeUIViewController(context: Context) -> Controller {
        Controller(token: token)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(token: token)
    }

    final class Controller: UIViewController {
        private var lastToken: Token
        private var needsReset = false

        init(token: Token) {
            self.lastToken = token
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil, needsReset {
                performPendingReset()
            }
        }

        func update(token: Token) {
            guard token != lastToken else { return }
            lastToken = token
            needsReset = true
            performPendingReset()
        }

        private func performPendingReset() {
            guard needsReset, let navigationController else { return }

            // Dismiss any modal sheet / full-screen cover presented from the detail
            // stack (e.g. Add Members, Edit Group Info) before popping so it never
            // stays orphaned above the newly selected chat or account.
            if let presented = presentedControllerOwnedByDetail(in: navigationController) {
                if presented.isBeingDismissed {
                    if let coordinator = presented.transitionCoordinator {
                        deferReset(after: coordinator)
                    }
                    return
                }
                let presenter = presented.presentingViewController ?? navigationController
                presenter.dismiss(animated: false) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.performPendingReset()
                    }
                }
                return
            }

            // If a push/pop animation is currently in flight (e.g. Option+Up/Down
            // while Chat Info is still animating in), UIKit can drop an immediate
            // pop. Defer until the transition finishes, then pop on the next turn.
            if let coordinator = navigationController.transitionCoordinator {
                deferReset(after: coordinator)
                return
            }

            needsReset = false
            if let target = stackTargetViewController(in: navigationController) {
                if navigationController.topViewController !== target {
                    navigationController.popToViewController(target, animated: false)
                }
            } else if navigationController.viewControllers.count > 1 {
                navigationController.popToRootViewController(animated: false)
            }
        }

        private func stackTargetViewController(
            in navigationController: UINavigationController
        ) -> UIViewController? {
            var current: UIViewController? = self
            while let parent = current?.parent, parent !== navigationController {
                current = parent
            }
            guard let current, navigationController.viewControllers.contains(current) else {
                return nil
            }
            return current
        }

        private func deferReset(after coordinator: any UIViewControllerTransitionCoordinator) {
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.performPendingReset()
                }
            }
        }

        /// Returns a modal presented by the detail stack (the navigation controller
        /// itself or one of its pushed controllers), ignoring modals presented on
        /// unrelated ancestor containers outside the detail column.
        private func presentedControllerOwnedByDetail(
            in navigationController: UINavigationController
        ) -> UIViewController? {
            if let presented = navigationController.topViewController?.presentedViewController,
               isOwnedByDetail(presented, navigationController: navigationController) {
                return presented
            }
            if let presented = navigationController.presentedViewController,
               isOwnedByDetail(presented, navigationController: navigationController) {
                return presented
            }
            return nil
        }

        private func isOwnedByDetail(
            _ presented: UIViewController,
            navigationController: UINavigationController
        ) -> Bool {
            guard let presenter = presented.presentingViewController else { return true }
            var current: UIViewController? = presenter
            while let controller = current {
                if controller === navigationController { return true }
                current = controller.parent
            }
            return false
        }
    }
}
