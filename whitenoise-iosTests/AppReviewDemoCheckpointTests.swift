import Foundation
@testable import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct AppReviewDemoCheckpointTests {
    @Test func partialSetupRoundTripsForResume() throws {
        let suiteName = "AppReviewDemoCheckpointTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppReviewDemoCheckpointStore(defaults: defaults)
        let checkpoint = AppReviewDemoCheckpoint(
            originalAccountRef: "original-ref",
            originalAccountIdHex: "original-id",
            johnnyAccountRef: "johnny-ref",
            johnnyAccountIdHex: "johnny-id",
            createdJohnny: true,
            johnnyProfilePublished: true,
            groupIdHex: "group-id",
            completed: false
        )

        try store.save(checkpoint)

        #expect(store.load() == checkpoint)
    }

    @Test func clearRemovesOnlyTheResumeCheckpoint() throws {
        let suiteName = "AppReviewDemoCheckpointTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppReviewDemoCheckpointStore(defaults: defaults)
        let checkpoint = AppReviewDemoCheckpoint(
            originalAccountRef: "original-ref",
            originalAccountIdHex: "original-id"
        )
        defaults.set("preserved", forKey: "unrelated")
        try store.save(checkpoint)

        store.clear()

        #expect(store.load() == nil)
        #expect(defaults.string(forKey: "unrelated") == "preserved")
    }

    @Test func malformedCheckpointDoesNotBecomeResumable() throws {
        let suiteName = "AppReviewDemoCheckpointTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppReviewDemoCheckpointStore(defaults: defaults)
        defaults.set(Data("not-json".utf8), forKey: AppReviewDemoCheckpointStore.storageKey)

        #expect(store.load() == nil)
    }

    /// Older versions could save a profile the user had added as Johnny.
    /// Resuming with it would rename that profile and send the demo messages as it.
    @Test func anUnfinishedSetupFromAnOlderVersionIsNotResumed() throws {
        let suiteName = "AppReviewDemoCheckpointTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppReviewDemoCheckpointStore(defaults: defaults)
        func save(_ json: String) { defaults.set(Data(json.utf8), forKey: AppReviewDemoCheckpointStore.storageKey) }
        let saved = #""originalAccountRef":"original","originalAccountIdHex":"01","initialAccountRefs":["original"]"#

        save(#"{\#(saved),"johnnyAccountRef":"mine","johnnyAccountIdHex":"02","johnnyProfilePublished":false,"completed":false}"#)
        #expect(store.load() == nil)
        save(#"{\#(saved),"johnnyProfilePublished":false,"completed":false}"#)
        #expect(store.load() != nil)
        save(#"{\#(saved),"johnnyAccountRef":"johnny","johnnyProfilePublished":true,"groupIdHex":"03","completed":true}"#)
        #expect(store.load()?.groupIdHex == "03")
    }

    /// Setup can also stop before it saves the profile it created. A profile
    /// added since could be the user's own, so none is taken for Johnny.
    @Test func resumingUsesOnlyTheJohnnyThatWasSaved() throws {
        func account(_ label: String, id: String) -> AccountSummaryFfi {
            AccountSummaryFfi(label: label, accountIdHex: id, localSigning: true, signedOut: false, running: true)
        }
        let accounts = [account("original", id: "01"), account("added-since", id: "02")]
        var checkpoint = AppReviewDemoCheckpoint(originalAccountRef: "original", originalAccountIdHex: "01")
        #expect(try checkpoint.savedJohnny(in: accounts) == nil)

        checkpoint.johnnyAccountRef = "johnny"
        checkpoint.johnnyAccountIdHex = "03"
        checkpoint.createdJohnny = true
        #expect(throws: AppReviewDemoCoordinator.DemoError.demoProfileMissing) { try checkpoint.savedJohnny(in: accounts) }
        #expect(try checkpoint.savedJohnny(in: accounts + [account("johnny", id: "03")])?.label == "johnny")
    }
}
