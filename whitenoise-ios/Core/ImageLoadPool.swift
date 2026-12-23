import Foundation

/// Share a read and decode while each visible consumer can stop waiting independently.
/// The owning cache supplies the complete account, runtime, asset and size key.
@MainActor
final class ImageLoadPool<Key: Hashable, Value: Sendable> {
    // Avoid the isolated-deinit back-deployment path on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private final class Load {
        nonisolated deinit {}

        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Value?, Error>] = [:]
    }

    private var loads: [Key: Load] = [:]

    func value(
        for key: Key,
        operation: @escaping @MainActor () async throws -> Value?
    ) async throws -> Value? {
        try Task.checkCancellation()
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let load = loads[key] {
                    load.waiters[waiter] = continuation
                    return
                }
                let load = Load()
                load.waiters[waiter] = continuation
                loads[key] = load
                load.task = Task { @MainActor [weak load] in
                    let result: Result<Value?, Error>
                    do {
                        try Task.checkCancellation()
                        result = .success(try await operation())
                    } catch {
                        result = .failure(error)
                    }
                    // A cancelled operation can finish after a new load for the same key.
                    guard let load, loads[key] === load else { return }
                    loads[key] = nil
                    for waiter in load.waiters.values { waiter.resume(with: result) }
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(waiter, for: key) }
        }
    }

    private func cancel(_ waiter: UUID, for key: Key) {
        guard let load = loads[key], let continuation = load.waiters.removeValue(forKey: waiter) else { return }
        if load.waiters.isEmpty {
            loads[key] = nil
            load.task?.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    func cancelAll() {
        let pending = loads
        loads.removeAll()
        for load in pending.values {
            load.task?.cancel()
            for waiter in load.waiters.values { waiter.resume(returning: nil) }
        }
    }
}
