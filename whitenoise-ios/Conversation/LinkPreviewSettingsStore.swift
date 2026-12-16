import Foundation
import Observation

@MainActor
@Observable
final class LinkPreviewSettingsStore {
    static let shared = LinkPreviewSettingsStore()
    static let storageKey = "messages.showLinkPreviews"

    private let defaults: UserDefaults
    private let lockdownMode: LockdownModeStore
    private(set) var storedShowsPreviews: Bool

    var isRestrictedByLockdownMode: Bool { lockdownMode.isEnabled }
    var showsPreviews: Bool { !lockdownMode.isEnabled && storedShowsPreviews }

    init(
        defaults: UserDefaults = .standard,
        lockdownMode: LockdownModeStore = .shared
    ) {
        self.defaults = defaults
        self.lockdownMode = lockdownMode
        self.storedShowsPreviews = defaults.bool(forKey: Self.storageKey)
    }

    func setShowsPreviews(_ enabled: Bool) {
        storedShowsPreviews = enabled
        HostSettingsSaveTiming.measure { defaults.set(enabled, forKey: Self.storageKey) }
    }
}
