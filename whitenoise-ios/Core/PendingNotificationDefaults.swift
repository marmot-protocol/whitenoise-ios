import Foundation

/// Accounts whose initial onboarding notification defaults were interrupted
/// (for example by background suspension) before the authorization outcome was
/// persisted. Kept until default setup finishes, the user changes notification
/// settings explicitly, or the profile exits.
@MainActor
final class PendingNotificationDefaults {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private static let key = "marmot.pendingNotificationDefaults"
    private let defaults: UserDefaults
    private(set) var accountRefs: Set<String>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        accountRefs = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func mark(_ accountRef: String) { accountRefs.insert(accountRef); save() }
    func clear(_ accountRef: String) { accountRefs.remove(accountRef); save() }
    func reset() { accountRefs.removeAll(); defaults.removeObject(forKey: Self.key) }
    private func save() { defaults.set(accountRefs.sorted(), forKey: Self.key) }
}
