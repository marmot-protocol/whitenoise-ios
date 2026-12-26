import MarmotKit
import Testing
@testable import whitenoise_ios

/// When the app turns notifications on for a new profile. `AppStateBootstrapTests`
/// covers what that changes in MDK.
@MainActor
final class NotificationDefaultsTests {
    private final class Host: NotificationDefaultsHost {
        var accounts = [accountSummary("alice", byte: "11")]
        var canResumeNotificationDefaults = true
        /// The user's answer to iOS's question.
        let answer = TestLatch()
        let isCancelled = TestLatch()
        var isStored = true
        private(set) var attempts: [String] = []
        private(set) var pushRegistrations = 0

        func enableNotificationsByDefault(for accountRef: String) async -> Bool {
            attempts.append(accountRef)
            await withTaskCancellationHandler { await answer.hold() } onCancel: { isCancelled.signal() }
            return isStored && !Task.isCancelled
        }

        func scheduleNativePushRegistrationIfEnabled() { pushRegistrations += 1 }
    }

    private final class Runtime {
        var isThere = true
        var holds = 0
    }

    private let host = Host()
    private let runtime = Runtime()
    private let resources = AppStateTestResources()
    private lazy var pending = PendingNotificationDefaults(defaults: resources.makeDefaults("NotificationDefaultsTests"))
    private lazy var followups = ForegroundFollowups { [runtime] in
        guard runtime.isThere else { return nil }
        runtime.holds += 1
        return { runtime.holds -= 1 }
    }
    private lazy var defaults = NotificationDefaults(pending: pending, followups: followups)

    @Test func aProfileStaysPendingUntilTheAnswerIsStored() async throws {
        host.answer.signal()
        host.isStored = false
        defaults.start(for: "alice", host: host)
        try await eventually { host.pushRegistrations == 1 }
        #expect(pending.accountRefs == ["alice"])

        host.isStored = true
        defaults.resume(host: host)
        try await eventually { pending.accountRefs.isEmpty }
        #expect(host.attempts == ["alice", "alice"])
        try await eventually { runtime.holds == 0 }
    }

    @Test func whatTheUserChoosesWins() async throws {
        defaults.start(for: "alice", host: host)
        try await eventually { host.attempts.count == 1 }
        let change = Task {
            await defaults.whileUserChanges("alice") {
                // As when the app comes back while the change is being stored.
                defaults.resume(host: host)
                return runtime.holds
            }
        }
        try await host.isCancelled.wait()
        defaults.resume(host: host)
        host.answer.signal()

        // The run had ended when the change began, and no other started.
        #expect(await change.value == 0)
        #expect(host.attempts.count == 1)
        #expect(host.pushRegistrations == 0)

        defaults.resume(host: host)
        try await eventually { host.attempts.count == 2 }
    }

    @Test func resumingDropsSignedOutProfilesAndWaitsForTheApp() async throws {
        host.accounts = [accountSummary("alice", byte: "11", signedOut: true), accountSummary("bob", byte: "22")]
        pending.mark("alice")
        pending.mark("bob")

        host.canResumeNotificationDefaults = false
        defaults.resume(host: host)
        #expect(pending.accountRefs == ["alice", "bob"])

        host.canResumeNotificationDefaults = true
        defaults.resume(host: host)
        #expect(pending.accountRefs == ["bob"])
        try await eventually { host.attempts == ["bob"] }
        host.answer.signal()
    }

    /// Suspending the app cancels what runs, and can come before it began.
    @Test func aCancelledRunLetsTheNextOneStart() async throws {
        defaults.start(for: "alice", host: host)
        await followups.cancelAndWait()
        #expect(host.attempts.isEmpty)
        #expect(runtime.holds == 0)

        defaults.resume(host: host)
        try await eventually { host.attempts == ["alice"] }
        host.answer.signal()
    }

    @Test func withoutARuntimeTheProfileWaits() async throws {
        runtime.isThere = false
        defaults.start(for: "alice", host: host)
        #expect(pending.accountRefs == ["alice"])

        runtime.isThere = true
        host.answer.signal()
        defaults.resume(host: host)
        try await eventually { pending.accountRefs.isEmpty }
        #expect(host.attempts == ["alice"])
    }
}
