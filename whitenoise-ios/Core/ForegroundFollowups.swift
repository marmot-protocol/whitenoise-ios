import Foundation

/// Work that goes on after the user already got an answer. It keeps the runtime
/// open while it runs. Suspending the app or leaving a profile cancels it.
@MainActor
final class ForegroundFollowups {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    /// Returns what lets go of the runtime, or nil if there is none.
    private let holdRuntime: @MainActor () -> (@MainActor () -> Void)?
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(holdRuntime: @escaping @MainActor () -> (@MainActor () -> Void)?) {
        self.holdRuntime = holdRuntime
    }

    /// `work` is called even if it was cancelled before it began, so that it can
    /// clean up. Returns nil if there is no runtime to work with.
    @discardableResult
    func start(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard let letGo = holdRuntime() else { return nil }
        let id = UUID()
        let task = Task {
            await work()
            tasks[id] = nil
            letGo()
        }
        tasks[id] = task
        return task
    }

    func cancel() -> [Task<Void, Never>] {
        tasks.values.forEach { $0.cancel() }
        return Array(tasks.values)
    }

    /// For leaving a profile. Notification defaults that land while MDK shuts the
    /// account down would register it for push again.
    func cancelAndWait() async {
        for task in cancel() { await task.value }
    }
}
