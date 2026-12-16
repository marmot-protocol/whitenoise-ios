import Foundation
import Observation

@MainActor
@Observable
final class LinkPreviewSettingsStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let shared = LinkPreviewSettingsStore()
    static let storageKey = "messages.showLinkPreviews"
    static let scopeStorageKey = "messages.linkPreviewScope"

    private let defaults: UserDefaults
    private let lockdownMode: LockdownModeStore
    @ObservationIgnored private let onChange: @MainActor () -> Void
    private(set) var storedScope: MediaAutoLoadScope?

    var scope: MediaAutoLoadScope { storedScope ?? lockdownMode.defaultScope }
    var hasCustomScope: Bool { storedScope != nil }
    var showsPreviews: Bool { scope != .off }

    init(
        defaults: UserDefaults = .standard,
        lockdownMode: LockdownModeStore? = nil,
        onChange: @escaping @MainActor () -> Void = { AttachmentPolicyBridge.shared.policyDidChange() }
    ) {
        self.defaults = defaults
        self.lockdownMode = lockdownMode ?? .shared
        self.onChange = onChange
        if let raw = defaults.string(forKey: Self.scopeStorageKey),
           let parsed = MediaAutoLoadScope(rawValue: raw) {
            self.storedScope = parsed
        } else if defaults.object(forKey: Self.storageKey) != nil {
            self.storedScope = defaults.bool(forKey: Self.storageKey) ? .acceptedChats : .off
        } else {
            self.storedScope = nil
        }
    }

    func showsPreview(
        forSender senderAccountIdHex: String?,
        isFromMe: Bool,
        viewerAccountKey: String?,
        viewerAccountIdHex: String? = nil
    ) -> Bool {
        lockdownMode.allowsSender(
            scope: scope,
            senderAccountIdHex: senderAccountIdHex,
            isFromMe: isFromMe,
            viewerAccountKey: viewerAccountKey,
            viewerAccountIdHex: viewerAccountIdHex
        )
    }

    func setScope(_ scope: MediaAutoLoadScope) {
        guard storedScope != scope else { return }
        let previous = self.scope
        storedScope = scope
        HostSettingsSaveTiming.measure {
            defaults.set(scope.rawValue, forKey: Self.scopeStorageKey)
            defaults.removeObject(forKey: Self.storageKey)
        }
        if scope == .contacts || previous == .contacts {
            onChange()
        }
    }

    func setShowsPreviews(_ enabled: Bool) {
        setScope(enabled ? .acceptedChats : .off)
    }

    func resetToDefault() {
        let previous = scope
        storedScope = nil
        HostSettingsSaveTiming.measure {
            defaults.removeObject(forKey: Self.scopeStorageKey)
            defaults.removeObject(forKey: Self.storageKey)
        }
        if previous == .contacts {
            onChange()
        }
    }
}
