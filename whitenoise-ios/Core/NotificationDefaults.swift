import Foundation
import MarmotKit

/// What `NotificationDefaults` needs from the app.
@MainActor
protocol NotificationDefaultsHost: AnyObject {
    var accounts: [AccountSummaryFfi] { get }
    /// False until the app is ready, and while a profile is being removed.
    var canResumeNotificationDefaults: Bool { get }
    /// Returns whether the user's answer to iOS's question is stored.
    func enableNotificationsByDefault(for accountRef: String) async -> Bool
    func scheduleNativePushRegistrationIfEnabled()
}

/// Turns notifications on for a profile that is new here. iOS may suspend or end
/// the app before the user answered its question, so a profile stays in
/// `pending` until then.
@MainActor
final class NotificationDefaults {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private let pending: PendingNotificationDefaults
    private let followups: ForegroundFollowups
    private var runs: [String: Task<Void, Never>] = [:]
    /// How many changes of a profile's settings the user has under way.
    private var userChanges: [String: Int] = [:]

    init(pending: PendingNotificationDefaults, followups: ForegroundFollowups) {
        self.pending = pending
        self.followups = followups
    }

    func start(for accountRef: String, host: NotificationDefaultsHost) {
        pending.mark(accountRef)
        run(for: accountRef, host: host)
    }

    func resume(host: NotificationDefaultsHost) {
        guard host.canResumeNotificationDefaults else { return }
        for accountRef in pending.accountRefs.sorted() {
            guard let account = host.accounts.first(where: { $0.label == accountRef }) else { continue }
            if account.signedOut {
                pending.clear(accountRef)
                continue
            }
            run(for: accountRef, host: host)
        }
    }

    /// What the user chooses wins. A run for the profile is cancelled and has
    /// ended before `change` begins, and no other starts until it is done.
    func whileUserChanges<T>(_ accountRef: String, change: () async throws -> T) async rethrows -> T {
        userChanges[accountRef, default: 0] += 1
        defer {
            let remaining = (userChanges[accountRef] ?? 1) - 1
            userChanges[accountRef] = remaining > 0 ? remaining : nil
        }
        if let run = runs[accountRef] {
            run.cancel()
            await run.value
        }
        return try await change()
    }

    private func run(for accountRef: String, host: NotificationDefaultsHost) {
        guard userChanges[accountRef] == nil, runs[accountRef] == nil else { return }
        runs[accountRef] = followups.start { [weak self, weak host] in
            defer { self?.runs[accountRef] = nil }
            guard !Task.isCancelled, let self, let host else { return }
            if await host.enableNotificationsByDefault(for: accountRef) {
                pending.clear(accountRef)
            }
            guard !Task.isCancelled else { return }
            host.scheduleNativePushRegistrationIfEnabled()
        }
    }
}
