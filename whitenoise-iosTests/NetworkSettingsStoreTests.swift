import Foundation
import Synchronization
import Testing
@testable import MarmotKit
@testable import whitenoise_ios

@MainActor
struct NetworkSettingsStoreTests {
    private let root = NetworkPolicyTarget.root(path: "/unused")
    private let tor = NetworkChoice(kind: .tor, endpoint: "192.168.1.20:9050")

    @Test func restartPendingFollowsTheNewestSave() async throws {
        let scripted = ScriptedPolicyCalls([.success(.savedForRestart), .success(.installed)])
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        _ = try await store.save(tor, on: root).get()
        #expect(store.restartPending)

        // Going back to the route in use needs no restart.
        _ = try await store.save(.direct, on: root).get()
        #expect(!store.restartPending)
    }

    @Test func failedSaveKeepsTheEarlierState() async throws {
        let scripted = ScriptedPolicyCalls([
            .success(.savedForRestart),
            .failure(.NetworkPolicyUnavailable(details: "a client is open on this root; use it")),
        ])
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        _ = try await store.save(tor, on: root).get()

        let result = await store.save(.direct, on: root)

        #expect(result == .failure(.busy))
        #expect(store.restartPending)
    }

    @Test func invalidChoiceNeverReachesMDK() async {
        let scripted = ScriptedPolicyCalls([])
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        let result = await store.save(NetworkChoice(kind: .tor, endpoint: "tor.lan:9050"), on: root)

        #expect(result == .failure(.invalid))
        #expect(scripted.saved.withLock { $0.isEmpty })
        #expect(!store.hasSavedThisLaunch)
    }

    @Test func welcomeExitSavesOffOnceWhenNothingWasChosen() async throws {
        let scripted = ScriptedPolicyCalls([.success(.installed)])
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        #expect(try await store.commitForWelcomeExit(on: root).get() == .installed)
        #expect(try await store.commitForWelcomeExit(on: root).get() == .installed)

        let saved = scripted.saved.withLock { $0 }
        #expect(saved.map(\.mode) == [.off])
    }

    @Test func welcomeExitKeepsTheChoiceSavedOnWelcome() async throws {
        let scripted = ScriptedPolicyCalls([.success(.installed)])
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        _ = try await store.save(tor, on: root).get()

        #expect(try await store.commitForWelcomeExit(on: root).get() == .installed)
        #expect(scripted.saved.withLock { $0.count } == 1)
    }

    @Test func welcomeExitAfterEraseKeepsTheRouteAlreadyInUse() async throws {
        let live = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: false, torEgress: true)
        let scripted = ScriptedPolicyCalls([.success(.installed)], live: live)
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        #expect(try await store.commitForWelcomeExit(on: root).get() == .installed)
        let saved = try #require(scripted.saved.withLock { $0.first })
        #expect(saved.mode == .required && saved.torEgress && saved.proxyEndpoint == "192.168.1.20:9050")
    }

    @Test func welcomeExitAfterEraseWithALoginAsksForTheLogin() async {
        let live = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: true, torEgress: true)
        let scripted = ScriptedPolicyCalls([], live: live)
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        #expect(await store.commitForWelcomeExit(on: root) == .failure(.loginNeeded))
        // Nothing was saved, so nothing waits for a restart.
        #expect(!store.restartPending)
        #expect(scripted.saved.withLock { $0.isEmpty })
    }

    @Test func eraseDropsAChoiceKeptForTheWelcomeExit() async throws {
        let scripted = ScriptedPolicyCalls([.success(.installed)])
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        store.keepForWelcomeExit(tor)

        store.forgetSavesAfterErasure()

        #expect(store.welcomeDraft == nil)
        _ = try await store.commitForWelcomeExit(on: root).get()
        #expect(scripted.saved.withLock { $0.map(\.mode) } == [.off])
    }

    @Test func eraseMakesTheWelcomeExitSaveTheRouteInUseAgain() async throws {
        let live = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: false, torEgress: true)
        let scripted = ScriptedPolicyCalls([.success(.savedForRestart), .success(.installed)], live: live)
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        _ = try await store.save(.direct, on: root).get()
        #expect(store.restartPending)

        // The erase removed what was saved; the process still routes by Tor.
        store.forgetSavesAfterErasure()

        #expect(!store.restartPending)
        #expect(try await store.commitForWelcomeExit(on: root).get() == .installed)
        let saved = scripted.saved.withLock { $0 }
        #expect(saved.map(\.mode) == [.off, .required])
        #expect(store.savedKind == .tor)
    }

    @Test func entryKindShowsTheRouteInUseWhileNothingIsSaved() async {
        let live = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: false, torEgress: false)
        let store = NetworkSettingsStore.test(calls: ScriptedPolicyCalls([], live: live).calls)

        await store.refreshSavedKind(on: root)

        #expect(store.savedKind == .socks5)
    }

    @Test func entryKindKeepsWhatItKnewWhenTheSavedPolicyCantBeRead() async throws {
        let scripted = ScriptedPolicyCalls(
            [.success(.installed)], saved: .failure(.NetworkPolicyUnavailable(details: "a client is open on this root"))
        )
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        _ = try await store.save(tor, on: root).get()

        await store.refreshSavedKind(on: root)

        #expect(store.savedKind == .tor)
    }

    @Test(arguments: [
        (MarmotKitError.NetworkPolicyUnavailable(details: "stored credential does not open"), NetworkPolicyFailure?.some(.unavailable)),
        (.InvalidNetworkPolicy(details: "endpoint"), .invalid),
        (.NetworkPolicyUnavailable(details: "a client is open on this root; use it"), nil),
        (.NetworkPolicyUnavailable(details: "a client or a reset holds this root"), nil),
        (.NetworkPolicyUnavailable(details: "this process routes by a different network policy; restart to open this root"), nil),
        (.StorageClosed(details: "app storage is closed"), nil),
    ])
    func onlyAPolicyProblemStopsStartupAtTheProxy(error: MarmotKitError, expected: NetworkPolicyFailure?) {
        #expect(NetworkPolicyFailure(startupError: error) == expected)
    }

    @Test(arguments: [
        (MarmotKitError.NetworkPolicyUnavailable(details: "a client is open on this root; use it so closing it waits"), NetworkPolicyFailure.busy),
        (.NetworkPolicyUnavailable(details: "the network policy key is missing from the keyring; reset this root"), .loginKeyLost),
        (.NetworkPolicyUnavailable(details: "stored credential does not open"), .unavailable),
        (.StorageClosed(details: "app storage is closed"), .busy),
        (.InvalidNetworkPolicy(details: "endpoint"), .invalid),
    ])
    func failuresAreSortedForTheirWording(error: MarmotKitError, expected: NetworkPolicyFailure) {
        #expect(NetworkPolicyFailure(error) == expected)
    }
}
