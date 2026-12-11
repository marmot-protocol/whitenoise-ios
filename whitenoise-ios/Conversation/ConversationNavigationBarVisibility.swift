import SwiftUI
import UIKit

/// Apply the conversation's hidden bar before UIKit starts its push transition.
/// Restore the native bar when leaving for Chats or contact/group details.
struct ConversationNavigationBarVisibility: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private var isConversationVisible = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            guard parent != nil, isConversationVisible else { return }
            hideNavigationBarIfTopConversation()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isConversationVisible = true
            guard let navigationController else { return }
            UIView.performWithoutAnimation {
                // SwiftUI may already have requested an animated hide. Reapply it
                // synchronously so the outgoing controls cannot cover our header.
                navigationController.setNavigationBarHidden(false, animated: false)
                navigationController.setNavigationBarHidden(true, animated: false)
                navigationController.view.layoutIfNeeded()
            }
            if let coordinator = transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    self?.hideNavigationBarIfTopConversation()
                }
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            isConversationVisible = true
            hideNavigationBarIfTopConversation()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            isConversationVisible = false
            guard let navigationController else { return }
            // A conversation that replaced this one may already be on top before
            // its own viewWillAppear runs, or may have appeared first.
            if let top = navigationController.topViewController,
               Self.hostsOtherConversation(top, excluding: self) {
                return
            }
            navigationController.setNavigationBarHidden(false, animated: false)
        }

        private func hideNavigationBarIfTopConversation() {
            guard isConversationVisible,
                  let navigationController,
                  let top = navigationController.topViewController,
                  Self.contains(self, in: top),
                  !navigationController.isNavigationBarHidden
            else { return }
            navigationController.setNavigationBarHidden(true, animated: false)
        }

        private static func hostsOtherConversation(
            _ controller: UIViewController,
            excluding outgoing: Controller
        ) -> Bool {
            if let visibility = controller as? Controller, visibility !== outgoing {
                return true
            }
            return controller.children.contains { hostsOtherConversation($0, excluding: outgoing) }
        }

        private static func contains(_ target: Controller, in controller: UIViewController) -> Bool {
            if controller === target { return true }
            return controller.children.contains { contains(target, in: $0) }
        }
    }
}
