import Foundation
import MarmotKit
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
        let accounts = [accountSummary("original", byte: "01"), accountSummary("added-since", byte: "02")]
        var checkpoint = AppReviewDemoCheckpoint(originalAccountRef: "original", originalAccountIdHex: hex("01"))
        #expect(try checkpoint.savedJohnny(in: accounts) == nil)

        checkpoint.johnnyAccountRef = "johnny"
        checkpoint.johnnyAccountIdHex = hex("03")
        checkpoint.createdJohnny = true
        for notJohnny in [accounts, accounts + [accountSummary("johnny", byte: "04")]] {
            #expect(throws: AppReviewDemoCoordinator.DemoError.demoProfileMissing) {
                try checkpoint.savedJohnny(in: notJohnny)
            }
        }
        #expect(try checkpoint.savedJohnny(in: accounts + [accountSummary("johnny", byte: "03")])?.label == "johnny")
    }
}
