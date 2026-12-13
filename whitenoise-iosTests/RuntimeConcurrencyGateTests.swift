import Foundation
import Testing

struct RuntimeConcurrencyGateTests {
    @Test func timedFailureReleasesPermitAndPreservesTheError() async throws {
        let gate = AsyncTestGate()
        let first = await gate.withTimedLock { throw CancellationError() }
        #expect(throws: CancellationError.self) { try first.result.get() }
        let next = await gate.withTimedLock {}
        try next.result.get()
        #expect(first.acquired <= first.released)
        #expect(first.released <= next.acquired)
    }

    @Test func bootstrapMarksStayWithTheirCaseAndRespectTheReleaseCutoff() throws {
        let first = BootstrapTrace()
        let second = BootstrapTrace()
        BootstrapTrace.$current.withValue(first) {
            BootstrapTrace.mark("runtime.init", durationMs: 72, outcome: "cancelled")
            BootstrapTrace.$current.withValue(second) {
                BootstrapTrace.mark("runtime.init", durationMs: 13, outcome: "success")
            }
            BootstrapTrace.mark("cleanup.end")
        }
        #expect(first.snapshot(through: .distantPast).isEmpty)
        let marks = first.snapshot(through: .distantFuture)
        #expect(marks.compactMap { $0["name"] as? String } == ["runtime.init", "cleanup.end"])
        let start = try #require(marks.first)
        #expect(start["durationMs"] as? UInt64 == 72)
        #expect(start["outcome"] as? String == "cancelled")
        #expect(second.snapshot(through: .distantFuture).compactMap { $0["outcome"] as? String } == ["success"])
    }

    @Test(arguments: [(3, 1), (8, 2), (16, 4), (1, 1)])
    func permitsAreAQuarterOfTheCoresAndAtLeastOne(cores: Int, permits: Int) {
        #expect(marmotRuntimeGatePermits(environment: [:], activeProcessorCount: cores) == permits)
    }

    @Test func coreOverrideReplacesTheProcessorCount() {
        #expect(marmotRuntimeGatePermits(environment: ["WN_TEST_GATE_CORES": "3"], activeProcessorCount: 16) == 1)
        #expect(marmotRuntimeGatePermits(environment: ["WN_TEST_GATE_CORES": "32"], activeProcessorCount: 3) == 8)
    }

    @Test(arguments: ["", "three", "4.5", " 8"])
    func malformedOverrideFallsBackToTheProcessorCount(value: String) {
        #expect(marmotRuntimeGatePermits(environment: ["WN_TEST_GATE_CORES": value], activeProcessorCount: 16) == 4)
    }
}
