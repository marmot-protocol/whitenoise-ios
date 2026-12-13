import Foundation
import Synchronization
import Testing

actor AsyncTestGate {
    private var availablePermits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(permits: Int = 1) {
        availablePermits = permits
    }

    func withLock<T>(_ operation: () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    // Timestamp the handoff on the actor. Return errors as data so the caller
    // can record a failed case after giving the next waiter its permit.
    func withTimedLock(
        _ operation: @Sendable () async throws -> Void
    ) async -> (acquired: Date, released: Date, result: Result<Void, Error>) {
        await acquire()
        let acquired = Date()
        let result: Result<Void, Error>
        do {
            try await operation()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        let released = Date()
        release()
        return (acquired, released, result)
    }

    private func acquire() async {
        if availablePermits > 0 {
            availablePermits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            availablePermits += 1
            return
        }
        waiters.removeFirst().resume()
    }
}

private let marmotRuntimeTestGate = AsyncTestGate(permits: marmotRuntimeGatePermits())

/// A quarter of the cores, at least one: the gate replaced serializing the
/// runtime suites (76b4925c, #1111), so small CI runners keep one runtime at a
/// time. `WN_TEST_GATE_CORES` (pass `TEST_RUNNER_WN_TEST_GATE_CORES` to
/// xcodebuild) replaces only the core count this formula reads, e.g. 3 to get
/// the CI runner's permit count; the simulator and runtimes still use every
/// core of the machine. A non-numeric value is ignored.
func marmotRuntimeGatePermits(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount
) -> Int {
    let cores = environment["WN_TEST_GATE_CORES"].flatMap(Int.init) ?? activeProcessorCount
    return max(1, cores / 4)
}

struct MarmotRuntimeConcurrencyLimit: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @concurrent @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else { return try await function() }
        guard let trace = GateTrace.shared else {
            return try await marmotRuntimeTestGate.withLock { try await function() }
        }
        let bootstrap = test.id.nameComponents.first == "AppStateBootstrapTests" ? BootstrapTrace() : nil
        let requested = Date()
        let hold = await marmotRuntimeTestGate.withTimedLock {
            if let bootstrap {
                try await BootstrapTrace.$current.withValue(bootstrap) { try await function() }
            } else {
                try await function()
            }
        }
        trace.record(test: test, requested: requested, acquired: hold.acquired, released: hold.released, bootstrap: bootstrap)
        try hold.result.get()
    }
}

/// Collect marks in memory for one permit holder, including its cleanup.
/// Fixed labels only. Never capture case arguments or fixture data.
final class BootstrapTrace: Sendable {
    @TaskLocal static var current: BootstrapTrace?

    private struct Mark {
        let name: String
        let at: TimeInterval
        let durationMs: UInt64?
        let outcome: String?
    }

    private let marks = Mutex<[Mark]>([])

    static func mark(_ name: StaticString, durationMs: UInt64? = nil, outcome: StaticString? = nil) {
        current?.marks.withLock {
            $0.append(Mark(name: name.description, at: Date().timeIntervalSince1970,
                           durationMs: durationMs, outcome: outcome?.description))
        }
    }

    func snapshot(through release: Date) -> [[String: Any]] {
        let captured = marks.withLock { $0 }
        return captured.filter { $0.at <= release.timeIntervalSince1970 }.map { mark in
            var fields: [String: Any] = ["name": mark.name, "at": mark.at]
            fields["durationMs"] = mark.durationMs
            fields["outcome"] = mark.outcome
            return fields
        }
    }
}

/// Opt-in JSONL trace of gate waits, for critical-path analysis (the audit's
/// `gate-critical-path.py` is on tag `test-audit-2026-10`). Enabled by `WN_TEST_GATE_TRACE=1`
/// in the host environment (pass `TEST_RUNNER_WN_TEST_GATE_TRACE=1` to
/// xcodebuild); appends to `gate-trace-<pid>.jsonl` in the host's temporary
/// directory, one file per host launch (Xcode launches the host for discovery
/// and again to run; a relaunch after a crash gets its own file instead of
/// truncating the earlier records).
final class GateTrace: Sendable {
    static let shared: GateTrace? = {
        guard ProcessInfo.processInfo.environment["WN_TEST_GATE_TRACE"] == "1" else { return nil }
        let name = "gate-trace-\(ProcessInfo.processInfo.processIdentifier).jsonl"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        return GateTrace(handle: handle, path: url.path)
    }()

    let path: String
    private let handle: FileHandle
    private let lock = NSLock()

    private init(handle: FileHandle, path: String) {
        self.handle = handle
        self.path = path
    }

    func record(test: Test, requested: Date, acquired: Date, released: Date, bootstrap: BootstrapTrace?) {
        var record: [String: Any] = [
            "test": String(describing: test.id),
            "requested": requested.timeIntervalSince1970,
            "acquired": acquired.timeIntervalSince1970,
            "released": released.timeIntervalSince1970,
        ]
        record["bootstrap"] = bootstrap?.snapshot(through: released)
        guard var data = try? JSONSerialization.data(withJSONObject: record) else { return }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}

extension Trait where Self == MarmotRuntimeConcurrencyLimit {
    static var marmotRuntimeConcurrencyLimit: Self { Self() }
}

private let sharedAvatarCacheTestGate = AsyncTestGate(permits: 1)

/// Serializes tests across suites that mutate or assert on process-wide avatar
/// caches (`RemoteAvatarImageLoader`, `GroupAvatarImageLoader`,
/// `RemoteAvatarDiskCache.shared`/`groupShared`/`groupThumbnailShared`,
/// `NativeAvatarImageCache`, `AvatarCacheErasure`).
/// Always declare `.sharedAvatarCacheAccess` AFTER
/// `.marmotRuntimeConcurrencyLimit` when a test uses both so lock acquisition
/// order is globally acyclic.
struct SharedAvatarCacheAccess: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @concurrent @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else { return try await function() }
        try await sharedAvatarCacheTestGate.withLock {
            try await function()
        }
    }
}

extension Trait where Self == SharedAvatarCacheAccess {
    static var sharedAvatarCacheAccess: Self { Self() }
}
