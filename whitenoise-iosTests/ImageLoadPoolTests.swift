import Testing
@testable import whitenoise_ios

@MainActor
struct ImageLoadPoolTests {
    @Test func lateCompletionCannotDisplaceReplacementForSameKey() async throws {
        let pool = ImageLoadPool<String, String>()
        let firstStarted = TestLatch()
        let releaseFirst = TestLatch()
        let firstFinished = TestLatch()
        let replacementStarted = TestLatch()
        let releaseReplacement = TestLatch()
        var operations: [String] = []
        defer {
            releaseFirst.signal()
            releaseReplacement.signal()
            pool.cancelAll()
        }

        let first = Task { @MainActor in
            try await pool.value(for: "avatar") {
                operations.append("A")
                firstStarted.signal()
                // Model a read that completes even after its last waiter cancels.
                try await releaseFirst.wait()
                firstFinished.signal()
                return "A"
            }
        }
        try await firstStarted.wait()
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let replacement = Task { @MainActor in
            try await pool.value(for: "avatar") {
                operations.append("B")
                replacementStarted.signal()
                try await releaseReplacement.wait()
                return "B"
            }
        }
        try await replacementStarted.wait()
        releaseFirst.signal()
        try await firstFinished.wait()

        // The third waiter registers on this MainActor turn before the release runs.
        Task { @MainActor in releaseReplacement.signal() }
        let joined = try await pool.value(for: "avatar") {
            operations.append("C")
            return "C"
        }

        try #require(joined == "B")
        #expect(try await replacement.value == "B")
        #expect(operations == ["A", "B"])
    }
}
