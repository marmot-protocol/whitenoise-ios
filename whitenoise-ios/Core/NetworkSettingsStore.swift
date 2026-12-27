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
    /// The kind of route the saved policy picks, or the route in use when
    /// nothing is saved (the Welcome exit saves that one). `nil` until read.
    private(set) var savedKind: NetworkChoice.Kind?
    /// The choice made on a Welcome that has no runtime yet. It stays in
    /// memory, login included, until the Welcome exit saves it, so changing
    /// it on Welcome never needs a restart.
    @ObservationIgnored private(set) var welcomeDraft: NetworkChoice?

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

    /// Reads the saved policy for the Welcome entry's label. The policy in
    /// use stands in while nothing is saved, as the Welcome exit saves it.
    func refreshSavedKind(on target: NetworkPolicyTarget) async {
        if let welcomeDraft {
            savedKind = welcomeDraft.kind
            return
        }
        guard case .success(let saved) = await saved(on: target) else { return }
        let status: NetworkStatusFfi? = if let saved { saved } else { await live() }
        savedKind = NetworkChoice(status: status).kind
    }

    /// Erase App Data removed the root and its saved policy, so no saved
    /// choice differs from the route in use any more. The Welcome exit saves
    /// that route again, or asks for a restart if it has a login.
    func forgetSavesAfterErasure() {
        restartPending = false
        hasSavedThisLaunch = false
        savedKind = nil
        welcomeDraft = nil
    }

    /// Keeps a choice made on Welcome for the Welcome exit to save.
    func keepForWelcomeExit(_ choice: NetworkChoice) {
        welcomeDraft = choice
        savedKind = choice.kind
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
        savedKind = choice.kind
        return .success(result)
    }

    /// Saves a policy before the Welcome exit opens the runtime: the choice
    /// made on Welcome, else nothing new if this launch already saved one,
    /// else the route the process already uses after an in-app erase, else
    /// Off. Saving even Off means the app and the notification extension
    /// follow one stored choice.
    func commitForWelcomeExit(on target: NetworkPolicyTarget) async -> Result<NetworkPolicySaveFfi, NetworkPolicyFailure> {
        if let welcomeDraft {
            let result = await save(welcomeDraft, on: target)
            if case .success = result { self.welcomeDraft = nil }
            return result
        }
        if hasSavedThisLaunch {
            return .success(restartPending ? .savedForRestart : .installed)
        }
        let current = NetworkChoice(status: await live())
        // A route with a login can't be saved again without it; the user
        // enters it on the proxy screen, or reopens White Noise to start over.
        guard current.problem == nil else { return .failure(.loginNeeded) }
        return await save(current, on: target)
    }
}
