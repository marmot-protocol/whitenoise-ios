import Testing
import UIKit

struct HostedWindowUnavailable: Error, CustomStringConvertible {
    var description: String { "The test host has no connected UIWindowScene" }
}

/// Hosts `root` in a key window on the test host's scene for the duration of
/// `body`: sizes it (`frame`, default the scene bounds), applies `style`,
/// makes it key and visible and runs a layout pass. By default it then yields
/// once and lays out again so the first SwiftUI update lands before `body`;
/// pass `awaitingFirstUpdate: false` to run `body` right after the first
/// layout pass instead (to capture state before any update). Afterwards it
/// hides the window, detaches the root and restores the previous key window,
/// also when `body` throws.
@MainActor
func withHostedWindow<T>(
    _ root: UIViewController,
    frame: CGRect? = nil,
    style: UIUserInterfaceStyle? = nil,
    awaitingFirstUpdate: Bool = true,
    _ body: (UIWindow) async throws -> T
) async throws -> T {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
        throw HostedWindowUnavailable()
    }
    let previousKeyWindow = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = frame ?? scene.coordinateSpace.bounds
    if let style { window.overrideUserInterfaceStyle = style }
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }
    window.layoutIfNeeded()
    if awaitingFirstUpdate {
        await Task.yield()
        window.layoutIfNeeded()
    }
    return try await body(window)
}

/// Presses the element with this label once the window shows it. SwiftUI may
/// not have it ready after the first layout.
@MainActor
func press(_ label: String, in window: UIWindow, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    var element: NSObject?
    try await eventually(sourceLocation: sourceLocation) {
        window.layoutIfNeeded()
        element = accessibilityElement(labeled: label, in: window)
        return element != nil
    }
    #expect(element?.accessibilityActivate() == true, sourceLocation: sourceLocation)
}

/// The first element with this label in a hosted view, if it's there already.
@MainActor
func accessibilityElement(labeled label: String, in object: Any) -> NSObject? {
    if let element = object as? NSObject, element.accessibilityLabel == label {
        return element
    }
    if let container = object as? NSObject, let children = container.accessibilityElements {
        for child in children {
            if let match = accessibilityElement(labeled: label, in: child) {
                return match
            }
        }
    }
    if let view = object as? UIView {
        for subview in view.subviews {
            if let match = accessibilityElement(labeled: label, in: subview) {
                return match
            }
        }
    }
    return nil
}
