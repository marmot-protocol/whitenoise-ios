import Foundation
import Testing
@testable import whitenoise_ios

struct RuntimeLaunchGateTests {
    @Test func onlyTheRuntimeLockCountsAsEmpty() {
        #expect(!RuntimeLaunchGate.holdsData(entryNames: []))
        #expect(!RuntimeLaunchGate.holdsData(entryNames: [AppDataErasure.runtimeLockName]))
        #expect(RuntimeLaunchGate.holdsData(entryNames: [AppDataErasure.runtimeLockName, "accounts"]))
        #expect(RuntimeLaunchGate.holdsData(entryNames: ["accounts"]))
    }

    @Test func missingRootHoldsNoData() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeLaunchGateTests-\(UUID().uuidString)", isDirectory: true)

        #expect(!RuntimeLaunchGate.holdsData(contentsOf: root))
    }

    @Test func erasedRootHoldsNoDataUntilSomethingElseIsWritten() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeLaunchGateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent(AppDataErasure.runtimeLockName))
        #expect(!RuntimeLaunchGate.holdsData(contentsOf: root))

        try Data().write(to: root.appendingPathComponent("shared.sqlite3"))
        #expect(RuntimeLaunchGate.holdsData(contentsOf: root))
    }

    @Test func theNotificationExtensionOpensNoRuntimeOnAnEmptyRoot() {
        // A stale push after Erase App Data must not install the direct
        // route and contact relays; the push keeps its fallback text.
        #expect(throws: LiveNotificationServiceWakeRuntime.WakeError.nothingToCollect) {
            _ = try LiveNotificationServiceWakeRuntime(launchGate: RuntimeLaunchGate { false })
        }
    }
}
