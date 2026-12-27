import Foundation
import MarmotKit
import Observation
import UIKit

/// Where a network-policy call goes, by who holds the Marmot root.
nonisolated enum NetworkPolicyTarget: Sendable {
    /// No runtime exists in this process: MDK's free calls on the root.
    case root(path: String)
    /// The started runtime's own calls.
    case client(Marmot)
    /// A runtime is starting or stopping; neither kind of call is safe.
    case unavailable
}

/// The device-wide proxy setting as this process knows it. MDK stores the
/// policy and seals its login; this store only remembers what a save in this
/// launch returned, because MDK can't show that afterwards.
@MainActor
@Observable
final class NetworkSettingsStore {
    /// Holds the app awake while a save writes the root, so suspension can't
    /// stop it with the root's lock held. Returns the call that ends it.
    typealias BackgroundAssertion = @MainActor (_ name: String) -> @MainActor () -> Void

    /// The last save returned `.savedForRestart`: this process keeps routing
    /// by its earlier policy until White Noise reopens. Account setup waits.
    private(set) var restartPending = false
    /// A save in this launch succeeded, so the Welcome exit has nothing to add.
    private(set) var hasSavedThisLaunch = false

    @ObservationIgnored private let calls: NetworkPolicyCalls
    @ObservationIgnored private let backgroundAssertion: BackgroundAssertion

    nonisolated static let liveBackgroundAssertion: BackgroundAssertion = { name in
        let task = BackgroundRuntimeSuspensionTask(name: name)
        return { task.endIfNeeded() }
    }

    init(
        calls: NetworkPolicyCalls = .live,
        backgroundAssertion: @escaping BackgroundAssertion = NetworkSettingsStore.liveBackgroundAssertion
    ) {
        self.calls = calls
        self.backgroundAssertion = backgroundAssertion
    }

    nonisolated deinit {}

    /// The saved policy; `nil` means nothing is saved.
    func saved(on target: NetworkPolicyTarget) async -> Result<NetworkStatusFfi?, NetworkPolicyFailure> {
        do {
            switch target {
            case .root(let path): return .success(try await calls.savedOnRoot(path))
            case .client(let marmot): return .success(try await calls.savedOnClient(marmot))
            case .unavailable: return .failure(.busy)
            }
        } catch {
            return .failure(NetworkPolicyFailure(error))
        }
    }

    /// The policy this process routes by, or `nil` before any is installed.
    func live() async -> NetworkStatusFfi? {
        try? await calls.live()
    }

    func check(_ choice: NetworkChoice) async -> NetworkCheckOutcomeFfi {
        await calls.check(choice.policy)
    }

    func save(_ choice: NetworkChoice, on target: NetworkPolicyTarget) async -> Result<NetworkPolicySaveFfi, NetworkPolicyFailure> {
        guard choice.problem == nil else { return .failure(.invalid) }
        let endAssertion = backgroundAssertion("network-policy-save")
        defer { endAssertion() }
        let result: NetworkPolicySaveFfi
        do {
            switch target {
            case .root(let path): result = try await calls.saveOnRoot(choice.policy, path)
            case .client(let marmot): result = try await calls.saveOnClient(choice.policy, marmot)
            case .unavailable: return .failure(.busy)
            }
        } catch {
            return .failure(NetworkPolicyFailure(error))
        }
        // Every save replaces the root's one saved policy, so the newest result
        // alone says whether the route in use matches it.
        restartPending = result == .savedForRestart
        hasSavedThisLaunch = true
        return .success(result)
    }

    /// Saves a policy before the Welcome exit opens the runtime, unless this
    /// launch already saved one: the route the process already uses after an
    /// in-app erase, else Off. Saving even Off means the app and the
    /// notification extension follow one stored choice.
    func commitForWelcomeExit(on target: NetworkPolicyTarget) async -> Result<NetworkPolicySaveFfi, NetworkPolicyFailure> {
        if hasSavedThisLaunch {
            return .success(restartPending ? .savedForRestart : .installed)
        }
        let current = NetworkChoice(status: await live())
        // A route with a login can't be saved again without it; the user
        // reopens White Noise or enters the login on the proxy screen.
        guard current.problem == nil else {
            restartPending = true
            return .success(.savedForRestart)
        }
        return await save(current, on: target)
    }
}
