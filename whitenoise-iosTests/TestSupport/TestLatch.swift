import Foundation
import Synchronization
import Testing

/// Thrown by `TestLatch.wait(timeout:)` and `eventually(timeout:_:)` when the
/// bounded budget runs out, so a broken handshake fails the test instead of
/// hanging until the CI timeout.
struct TestWaitTimeout: Error, CustomStringConvertible {
    let what: String
    let timeout: Duration
    let sourceLocation: SourceLocation

    var description: String { "\(what) did not happen within \(timeout) (\(sourceLocation))" }
}

/// One-shot gate. `signal()` opens it for every current and future waiter;
/// `wait(timeout:)` returns once it is open and throws `TestWaitTimeout`
/// otherwise. Safe to signal from any isolation, including synchronous code.
final class TestLatch: Sendable {
    /// Large enough to outlast the initial 45–68 s MainActor scheduling backlog
    /// when Swift Testing launches thousands of tests concurrently on a 3-core
    /// CI runner, while still failing real deadlocks well before the job limit.
    static let defaultTimeout = Duration.seconds(120)
    /// Checks for a late signal after the timeout fires, about half a second.
    static let checksAfterTimeout = 100

    private struct Waiter {
        let continuation: CheckedContinuation<Void, any Error>
        var timeout: Task<Void, Never>?
    }

    private struct State {
        var isSignalled = false
        var waiters: [UUID: Waiter] = [:]
    }

    private let state = Mutex(State())

    init() {}

    var isSignalled: Bool { state.withLock { $0.isSignalled } }

    func signal() {
        let waiters = state.withLock { state -> [Waiter] in
            guard !state.isSignalled else { return [] }
            state.isSignalled = true
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.timeout?.cancel()
            waiter.continuation.resume()
        }
    }

    func wait(
        timeout: Duration = TestLatch.defaultTimeout,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        // Like the hand-rolled gates it replaces, waiting ignores task
        // cancellation: a cancelled holder stays parked until its release.
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let isOpen = state.withLock { state -> Bool in
                if state.isSignalled { return true }
                state.waiters[id] = Waiter(continuation: continuation, timeout: nil)
                return false
            }
            if isOpen { return continuation.resume() }
            let timer = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                // A stalled runner wakes this timer late, possibly before the
                // signalling side has had a turn; give it a few before failing.
                for check in 0..<TestLatch.checksAfterTimeout {
                    if self.isSignalled { return }
                    if check < 20 {
                        await Task.yield()
                    } else {
                        do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                    }
                }
                self.fail(id, TestWaitTimeout(what: "TestLatch signal", timeout: timeout, sourceLocation: sourceLocation))
            }
            // Signalled in between: the waiter is already resumed, so stop the timer.
            let isWaiting = state.withLock { state -> Bool in
                guard state.waiters[id] != nil else { return false }
                state.waiters[id]?.timeout = timer
                return true
            }
            if !isWaiting { timer.cancel() }
        }
    }

    /// `wait(timeout:)` for holders inside non-throwing closures: a missing
    /// signal records a test issue at `sourceLocation` instead of resuming
    /// silently, so the test fails rather than running on unreleased.
    func hold(
        timeout: Duration = TestLatch.defaultTimeout,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            try await wait(timeout: timeout, sourceLocation: sourceLocation)
        } catch {
            Issue.record(error, sourceLocation: sourceLocation)
        }
    }

    private func fail(_ id: UUID, _ error: any Error) {
        state.withLock { $0.waiters.removeValue(forKey: id) }?.continuation.resume(throwing: error)
    }
}

/// Polls `condition` until it holds, yielding first and then sleeping briefly
/// between checks. Throws `TestWaitTimeout` once `timeout` has elapsed, at
/// least `minimumAttempts` checks have run, and `attemptsAfterDeadline` more
/// checks have run past the deadline; never returns silently with the
/// condition still false. The counts keep a stalled CI runner, which can
/// freeze every task for longer than the timeout, from failing a wait on its
/// first check after the stall, before the awaited work has had a turn.
func eventually(
    timeout: Duration = TestLatch.defaultTimeout,
    minimumAttempts: Int = 0,
    attemptsAfterDeadline: Int = 100,
    isolation: isolated (any Actor)? = #isolation,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    var attempts = 0
    var lateAttempts = 0
    while true {
        if try await condition() { return }
        if ContinuousClock.now >= deadline {
            guard attempts < minimumAttempts || lateAttempts < attemptsAfterDeadline else {
                throw TestWaitTimeout(what: "condition", timeout: timeout, sourceLocation: sourceLocation)
            }
            lateAttempts += 1
        }
        attempts += 1
        if attempts < 100 {
            await Task.yield()
        } else {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Stands in for a long backoff or wait that the code under test must
/// cancel: suspends until the current task is cancelled, then throws
/// `CancellationError` as `Task.sleep` would. Throws `TestWaitTimeout` when
/// no cancellation arrives within `timeout`.
func parkUntilCancelled(
    timeout: Duration = TestLatch.defaultTimeout,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let cancelled = TestLatch()
    try await withTaskCancellationHandler {
        try await cancelled.wait(timeout: timeout, sourceLocation: sourceLocation)
    } onCancel: {
        cancelled.signal()
    }
    try Task.checkCancellation()
}
