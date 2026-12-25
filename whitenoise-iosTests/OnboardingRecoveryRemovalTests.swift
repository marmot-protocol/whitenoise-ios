import Foundation
import MarmotKit
import Testing
import UserNotifications
@testable import whitenoise_ios

@MainActor
@Suite(.marmotRuntimeConcurrencyLimit, .closesTestRuntimes)
struct OnboardingRecoveryRemovalTests {
    @Test func removingBrokenSetupRemovesOnlySelectedProfileAndSurvivesRefresh() async throws {
        let defaults = IsolatedAccountDefaults.make()
        let (state, client) = try await makeState(defaults: defaults)
        let stickerPacks = StickerDefaultPackLedger(defaults: defaults)
        try await closing(client) {
            let removed = try await makeBrokenAccount(client)
            let retained = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            #expect(state.onboardingRecoveryAccounts.count == 2)
            for account in [removed, retained] { stickerPacks.record(["pack"], accountRef: account.label) }

            try await state.removeOnboardingRecoveryAccount(removed)

            #expect(try await client.listAccounts().map(\.accountIdHex) == [retained.accountIdHex])
            #expect(state.onboardingRecoveryAccounts.map(\.accountIdHex) == [retained.accountIdHex])
            #expect(!FileManager.default.fileExists(atPath: accountDirectory(removed, client).path))
            #expect(stickerPacks.offered(accountRef: removed.label).isEmpty)
            #expect(stickerPacks.offered(accountRef: retained.label) == ["pack"])
            #expect(try await client.onboardingRecoveryRequired(accountRef: retained.label))
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            #expect(state.onboardingRecoveryAccounts.map(\.accountIdHex) == [retained.accountIdHex])
        }
    }

    @Test func staleRecoverySelectionCannotRemoveARepairedProfile() async throws {
        let (state, client) = try await makeState()
        try await closing(client) {
            let account = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            #expect(state.onboardingRecoveryAccounts.count == 1)
            try FileManager.default.removeItem(at: accountDirectory(account, client).appendingPathComponent("onboarding.json"))
            #expect(try await !client.onboardingRecoveryRequired(accountRef: account.label))

            await #expect(throws: MarmotKitError.OnboardingActionUnavailable) {
                try await state.removeOnboardingRecoveryAccount(account)
            }
            #expect(try await client.listAccounts().map(\.accountIdHex) == [account.accountIdHex])
        }
    }

    @Test func recoveryKeepsProfileButClearsTheRecoveryEntryWithoutStartingSignIn() async throws {
        let (state, client) = try await makeState()
        try await closing(client) {
            let account = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            try await state.recoverOnboardingSetup(accountID: account.accountIdHex)
            #expect(state.onboardingRecoveryAccounts.isEmpty)
            let retained = try #require(try await client.listAccounts().first)
            #expect(retained.accountIdHex == account.accountIdHex)
            #expect(retained.signedOut)
            #expect(state.pendingAccountSetup == nil)
            #expect(state.activeAccountRef == nil)
            #expect(try await !client.onboardingRecoveryRequired(accountRef: account.label))
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            let readyProfiles = OnboardingRecoveryPresentation.readyProfiles(
                accounts: state.accounts, recoveredInSession: [],
                recoveryIDs: Set(state.onboardingRecoveryAccounts.map(\.accountIdHex)),
                unfinishedIDs: Set(state.accountSetupSnapshots.map(\.accountIdHex))
            )
            #expect(readyProfiles.map(\.accountIdHex) == [account.accountIdHex])
        }
    }

    @Test func successfulRecoveryStaysSuccessfulWhenAccountRefreshFails() async throws {
        let reads = AccountRefreshReadsStub()
        let (state, client) = try await makeState(refreshReads: reads)
        try await closing(client) {
            let account = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            var failedRefreshes = 0
            reads.beforeListAccounts = {
                failedRefreshes += 1
                throw URLError(.notConnectedToInternet)
            }

            try await state.recoverOnboardingSetup(accountID: account.accountIdHex)

            #expect(failedRefreshes == 1)

            #expect(state.onboardingRecoveryAccounts.isEmpty)
            #expect(try await !client.onboardingRecoveryRequired(accountRef: account.label))
            let retained = try #require(try await client.listAccounts().first)
            #expect(retained.signedOut)
            #expect(state.pendingAccountSetup == nil)
            #expect(state.activeAccountRef == nil)
        }
    }

    @Test func recoveryIsRejectedWhileAnotherProfileSignsOut() async throws {
        let (state, client) = try await makeState()
        try await closing(client) {
            _ = try await state.createIdentity()
            let account = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            var attemptedRecovery = false
            state.afterAccountExitClientCapturedForTesting = {
                attemptedRecovery = true
                await #expect(throws: MarmotKitError.OnboardingActionUnavailable) {
                    try await state.recoverOnboardingSetup(accountID: account.accountIdHex)
                }
            }

            let signedOut = await state.signOut()
            state.afterAccountExitClientCapturedForTesting = nil

            #expect(signedOut)
            #expect(attemptedRecovery)
            #expect(try await client.onboardingRecoveryRequired(accountRef: account.label))
            #expect(state.onboardingRecoveryAccounts.map(\.accountIdHex) == [account.accountIdHex])
        }
    }

    @Test func resetProfileRemainsAvailableAfterRuntimeReopens() async throws {
        let (state, client) = try await makeState()
        let account = try await closing(client) {
            let account = try await makeBrokenAccount(client)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            try await state.recoverOnboardingSetup(accountID: account.accountIdHex)
            return account
        }

        let reopened = try MarmotClient(rootPath: client.rootPath, relayUrls: client.relayUrls)
        try await closing(reopened) {
            let (reopenedState, _) = try await makeState(existingClient: reopened)
            let readyProfiles = OnboardingRecoveryPresentation.readyProfiles(
                accounts: reopenedState.accounts, recoveredInSession: [],
                recoveryIDs: Set(reopenedState.onboardingRecoveryAccounts.map(\.accountIdHex)),
                unfinishedIDs: Set(reopenedState.accountSetupSnapshots.map(\.accountIdHex))
            )
            #expect(readyProfiles.map(\.accountIdHex) == [account.accountIdHex])
            #expect(reopenedState.activeAccountRef == nil)
            #expect(reopenedState.pendingAccountSetup == nil)
        }
    }

    private func makeState(
        existingClient: MarmotClient? = nil, refreshReads: AccountRefreshReadsStub? = nil,
        defaults: UserDefaults? = nil
    ) async throws -> (AppState, MarmotClient) {
        // The scope closes a fresh client even if bootstrap throws before a test's `closing`.
        let client = try existingClient ?? TestRuntimeScope.own(MarmotClient.testClient(), ownsRoot: true)
        let state = AppState.test(
            client: client,
            notifications: AppNotifications.test(
                requestAuthorizationHandler: { false },
                authorizationStatusProvider: { .denied },
                remoteNotificationRegistrar: {}
            ),
            accountDefaults: defaults ?? IsolatedAccountDefaults.make(),
            accountRefreshReads: refreshReads?.reads ?? .live
        )
        state.setAppSceneActive(true)
        await state.bootstrap()
        return (state, client)
    }

    private func makeBrokenAccount(
        _ client: MarmotClient,
        nsec: String = TestKeys.randomNsec()
    ) async throws -> AccountSummaryFfi {
        let snapshot = try await client.marmot.beginOnboarding(
            nsec: nsec,
            options: OnboardingOptionsFfi(defaultRelays: client.relayUrls, discoveryRelays: client.relayUrls)
        )
        try await client.marmot.cancelOnboarding(accountRef: snapshot.accountIdHex)
        let account = try #require(try await client.listAccounts().first { $0.accountIdHex == snapshot.accountIdHex })
        // Exercise the SDK's actual unreadable-checkpoint gate and deletion path.
        try Data("invalid checkpoint".utf8).write(to: accountDirectory(account, client).appendingPathComponent("onboarding.json"))
        return account
    }

    private func accountDirectory(_ account: AccountSummaryFfi, _ client: MarmotClient) -> URL {
        URL(fileURLWithPath: client.rootPath).appendingPathComponent("accounts").appendingPathComponent(account.label)
    }
}
