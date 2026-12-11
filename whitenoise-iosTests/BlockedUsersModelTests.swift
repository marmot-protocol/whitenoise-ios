import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
@Suite(.serialized, .marmotRuntimeConcurrencyLimit)
struct BlockedUsersModelTests {
    /// Callers hide blocked people's messages and hold their pictures from the
    /// account's block list. A run that can't subscribe (backgrounded runtime,
    /// no active profile) keeps the last snapshot: reading it as "nobody
    /// blocked" would show them again. Only an account with no snapshot reads
    /// as unknown.
    @Test func aPausedSubscriptionKeepsTheLastSnapshotForItsAccount() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let appState = AppState.test(
                client: client,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            let model = BlockedUsersModel()
            #expect(model.blockedAccountIds(for: account.label) == nil)

            let subscription = Task { await model.run(using: appState, target: nil) }
            try await eventually { model.blockedAccountIds(for: account.label) != nil }
            subscription.cancel()
            await subscription.value

            // Takes the same early return as a backgrounded runtime.
            appState.activeAccountRef = nil
            await model.run(using: appState, target: nil)
            #expect(model.blockedAccountIds(for: account.label) == [])
            #expect(model.blockedAccountIds(for: "another-account") == nil)
        }
    }
}
