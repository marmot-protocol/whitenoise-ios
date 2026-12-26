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

/// Presses the element with this label once the window shows it and it is enabled.
@MainActor
func press(_ label: String, in window: UIWindow, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    var element: NSObject?
    try await eventually(sourceLocation: sourceLocation) {
        window.layoutIfNeeded()
        element = accessibilityElement(labeled: label, in: window)
        return element?.accessibilityTraits.contains(.notEnabled) == false
    }
    #expect(element?.accessibilityActivate() == true, sourceLocation: sourceLocation)
}

/// SwiftUI has accessibility elements only while something in the system asks
/// for them. On a fresh simulator nothing does, so the tests ask. The setting
/// belongs to the simulator, so it goes off again when the test process ends.
/// Activating an element turns it on too, so ask before that as well.
@MainActor let asksForAccessibilityElements: Void = {
    guard accessibilityFunction("_AXSApplicationAccessibilityEnabled", as: (@convention(c) () -> Int32).self)() == 0
    else { return }
    setApplicationAccessibility(1)
    atexit { setApplicationAccessibility(0) }
}()

nonisolated private func setApplicationAccessibility(_ isOn: Int32) {
    accessibilityFunction("_AXSApplicationAccessibilitySetEnabled", as: (@convention(c) (Int32) -> Void).self)(isOn)
}

nonisolated private func accessibilityFunction<Function>(_ name: String, as type: Function.Type) -> Function {
    guard let symbol = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), name) else {
        fatalError("iOS has no \(name) any more, so no element can be found by its label")
    }
    return unsafeBitCast(symbol, to: type)
}

/// The first element with this label in a hosted view, if it's there already.
/// They come a moment after the first time this is asked, so wait for them.
@MainActor
func accessibilityElement(labeled label: String, in object: Any) -> NSObject? {
    asksForAccessibilityElements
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
