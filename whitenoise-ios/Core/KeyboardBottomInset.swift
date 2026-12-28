import SwiftUI
import UIKit

private struct KeyboardVisibilityTracking: ViewModifier {
    @Binding var isVisible: Bool
    var animatesChanges = true

    func body(content: Content) -> some View {
        content
            .onReceive(
                NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)
            ) { notification in
                let visible = KeyboardFrameChange.isVisible(from: notification)
                guard KeyboardFrameChange.shouldUpdateVisibility(current: isVisible, next: visible) else { return }
                var transaction = Transaction(
                    animation: animatesChanges ? KeyboardFrameChange.animation(from: notification) : nil
                )
                transaction.disablesAnimations = !animatesChanges
                withTransaction(transaction) {
                    isVisible = visible
                }
            }
    }
}

extension View {
    func trackKeyboardVisibility(
        _ isVisible: Binding<Bool>,
        animatesChanges: Bool = true
    ) -> some View {
        modifier(KeyboardVisibilityTracking(isVisible: isVisible, animatesChanges: animatesChanges))
    }
}
