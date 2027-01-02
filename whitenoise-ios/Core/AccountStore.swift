import Foundation
import MarmotKit

/// Owns the local account list and the active-account selection. A self-contained
/// observable data store: `activeAccountRef` persists to UserDefaults via its own
/// `didSet`, and `activeAccount` resolves purely from the list — so the store
/// needs no `AppState` back-reference. AppState performs the Marmot fetch that
/// refreshes `accounts` (client access is its domain) and orchestrates the
/// identity lifecycle (create / import / sign-out).
@MainActor
@Observable
final class AccountStore {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let activeAccountKey = "marmot.activeAccountRef"
    private static let profileSelectionKey = "marmot.chooseProfileAfterSignOut"
    private(set) var prefersProfileSelection: Bool
    private(set) var returnsToSettingsAfterSelection = false

    @ObservationIgnored private let defaults: UserDefaults
    /// Runs on every change of the active account, signing out included.
    @ObservationIgnored var activeAccountDidChange: (() -> Void)?

    /// Monotonic counter incremented whenever `accounts` changes, paired with
    /// per-account stamps so deferred post-action cleanup detects reactivation
    /// of a rejected target without letting unrelated account changes veto it.
    @ObservationIgnored private(set) var accountsRevision: UInt64 = 0
    @ObservationIgnored private var revisionByAccountIdHex: [String: UInt64] = [:]
    @ObservationIgnored private var revisionByAccountRef: [String: UInt64] = [:]

    /// All accounts known to marmot-app, refreshed after every account-changing call.
    var accounts: [AccountSummaryFfi] = [] {
        didSet {
            guard accounts != oldValue else { return }
            accountsRevision &+= 1
            let oldByID = Dictionary(
                oldValue.map { ($0.accountIdHex.lowercased(), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let newByID = Dictionary(
                accounts.map { ($0.accountIdHex.lowercased(), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            for id in Set(oldByID.keys).union(newByID.keys) where oldByID[id] != newByID[id] {
                revisionByAccountIdHex[id] = accountsRevision
            }
            let oldByRef = Dictionary(
                oldValue.map { ($0.label, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let newByRef = Dictionary(
                accounts.map { ($0.label, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            for ref in Set(oldByRef.keys).union(newByRef.keys) where oldByRef[ref] != newByRef[ref] {
                revisionByAccountRef[ref] = accountsRevision
            }
        }
    }

    func hasAccountChanged(accountIdHex: String, accountRef: String, since revision: UInt64) -> Bool {
        let idChanged = (revisionByAccountIdHex[accountIdHex.lowercased()] ?? 0) > revision
        let refChanged = (revisionByAccountRef[accountRef] ?? 0) > revision
        return idChanged || refChanged
    }

    /// The account whose chats / messages are currently displayed.
    /// `nil` during onboarding or while choosing a profile. Restored from and
    /// persisted to UserDefaults so the selection survives relaunch.
    var activeAccountRef: String? {
        didSet {
            if let ref = activeAccountRef {
                returnsToSettingsAfterSelection = false
                prefersProfileSelection = false
                defaults.removeObject(forKey: Self.profileSelectionKey)
                defaults.set(ref, forKey: Self.activeAccountKey)
            } else {
                // Clearing the ref (e.g. signing out of the only account) must
                // remove the persisted value, otherwise the next launch
                // resurrects the signed-out account from UserDefaults.
                defaults.removeObject(forKey: Self.activeAccountKey)
            }
            if activeAccountRef != oldValue { activeAccountDidChange?() }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.prefersProfileSelection = defaults.bool(forKey: Self.profileSelectionKey)
        self.activeAccountRef = defaults.string(forKey: Self.activeAccountKey)
    }

    func requestProfileSelection() {
        returnsToSettingsAfterSelection = true
        prefersProfileSelection = true
        defaults.set(true, forKey: Self.profileSelectionKey)
        activeAccountRef = nil
    }

    func resetSelection() {
        returnsToSettingsAfterSelection = false
        activeAccountRef = nil
        prefersProfileSelection = false
        defaults.removeObject(forKey: Self.profileSelectionKey)
    }

    /// The active account summary resolved from the list, or nil.
    var activeAccount: AccountSummaryFfi? {
        guard let ref = activeAccountRef else { return nil }
        return accounts.first { $0.label == ref }
    }
}
