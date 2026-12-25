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
            initialAccountRefs: ["original-ref"],
            johnnyAccountRef: "johnny-ref",
            johnnyAccountIdHex: "johnny-id",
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
            originalAccountIdHex: "original-id",
            initialAccountRefs: ["original-ref"]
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

    /// Setup can stop before it saves which profile it created. A profile the
    /// user added in the meantime must not be taken for Johnny and renamed.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [true, false])
    func resumingTakesOnlyAProfileThatSetupCreated(createdBySetup: Bool) async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let new = if createdBySetup {
                try await client.marmot.createIdentityWithInitialProfile(
                    profile: AppReviewDemoCheckpoint.johnnyProfile, defaultRelays: relays, bootstrapRelays: relays).account
            } else {
                try await client.marmot.createIdentityWithProfile(defaultRelays: relays, bootstrapRelays: relays).account
            }
            func checkpoint(initialAccountRefs: [String]) -> AppReviewDemoCheckpoint {
                AppReviewDemoCheckpoint(
                    originalAccountRef: "original-ref", originalAccountIdHex: "original-id",
                    initialAccountRefs: initialAccountRefs)
            }
            let accounts = try await client.listAccounts()

            let found = try await checkpoint(initialAccountRefs: ["original-ref"]).createdJohnnies(in: accounts, client: client)
            #expect(found.map(\.label) == (createdBySetup ? [new.label] : []))
            // One that was already there when setup started isn't its work either.
            #expect(try await checkpoint(initialAccountRefs: [new.label])
                .createdJohnnies(in: accounts, client: client).isEmpty)
        }
    }
}
