import Foundation
import Observation
import WebKit

/// Observes whether Apple's system Lockdown Mode is enabled on this device.
///
/// Uses WebKit's public `WKWebpagePreferences().isLockdownModeEnabled` API
/// (available from iOS 16 through iOS 27+, requiring no private defaults or
/// restricted entitlements; Apple documents that a new instance's default
/// reflects system-wide Lockdown Mode).
///
/// When enabled, White Noise pauses automatic media downloads/decodes, link
/// previews, GIF autoplay, and automatic avatar/group-image decoding while
/// preserving explicit tap-to-load through the image format allowlist.
@MainActor
@Observable
final class LockdownModeStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let shared = LockdownModeStore()

    private(set) var isEnabled: Bool
    @ObservationIgnored private let detect: @MainActor () -> Bool
    @ObservationIgnored private let onChange: @MainActor () -> Void

    init(
        detect: @escaping @MainActor () -> Bool = LockdownModeStore.systemLockdownModeEnabled,
        onChange: @escaping @MainActor () -> Void = { AttachmentPolicyBridge.shared.policyDidChange() }
    ) {
        self.detect = detect
        self.onChange = onChange
        self.isEnabled = detect()
    }

    func refresh() {
        let next = detect()
        guard next != isEnabled else { return }
        isEnabled = next
        onChange()
    }

    static func systemLockdownModeEnabled() -> Bool {
        WKWebpagePreferences().isLockdownModeEnabled
    }
}
