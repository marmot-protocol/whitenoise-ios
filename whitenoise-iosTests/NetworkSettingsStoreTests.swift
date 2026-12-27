import Foundation
import Synchronization
import Testing
@testable import MarmotKit
@testable import whitenoise_ios

/// Answers every save with the next scripted result and keeps what was saved.
private final class ScriptedPolicyCalls: Sendable {
    let saved = Mutex<[NetworkPolicyFfi]>([])
    private let results: Mutex<[Result<NetworkPolicySaveFfi, MarmotKitError>]>
    private let liveStatus: NetworkStatusFfi?

    init(_ results: [Result<NetworkPolicySaveFfi, MarmotKitError>], live: NetworkStatusFfi? = nil) {
        self.results = Mutex(results)
        liveStatus = live
    }

    var calls: NetworkPolicyCalls {
        let save: @Sendable (NetworkPolicyFfi) throws -> NetworkPolicySaveFfi = { [self] policy in
            saved.withLock { $0.append(policy) }
            return try results.withLock { $0.removeFirst() }.get()
        }
        return NetworkPolicyCalls(
            savedOnRoot: { _ in nil },
            savedOnClient: { _ in nil },
            saveOnRoot: { policy, _ in try save(policy) },
            saveOnClient: { policy, _ in try save(policy) },
            live: { [liveStatus] in liveStatus },
            check: { _ in .tor }
        )
    }
}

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

    @Test func welcomeExitAfterEraseWithALoginWaitsForARestart() async throws {
        let live = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: true, torEgress: true)
        let scripted = ScriptedPolicyCalls([], live: live)
        let store = NetworkSettingsStore.test(calls: scripted.calls)

        #expect(try await store.commitForWelcomeExit(on: root).get() == .savedForRestart)
        #expect(store.restartPending)
        #expect(scripted.saved.withLock { $0.isEmpty })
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
