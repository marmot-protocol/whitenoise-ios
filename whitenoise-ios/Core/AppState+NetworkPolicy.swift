import Foundation
import MarmotKit

/// What became of a Sign In or Sign Up tap on Welcome.
nonisolated enum WelcomeExitOutcome: Equatable, Sendable {
    /// The runtime is open on the chosen route; present the sheet.
    case ready
    /// The startup failure screen replaced Welcome.
    case failed
    /// Leaving the app cut the open off; it opens on return, and another
    /// tap continues.
    case interrupted
    /// This process routes by an earlier policy until White Noise reopens.
    case restartNeeded
    case couldNotSave(NetworkPolicyFailure)
}

extension AppState {
    /// Where a policy call goes right now. Free calls only while no runtime
    /// exists in this process; the started runtime's calls otherwise.
    var networkPolicyTarget: NetworkPolicyTarget {
        if let client, isCurrentClientStarted, canUseLiveRuntime {
            return .client(client.marmot)
        }
        let noRuntimeYet: Bool = switch phase {
        case .failed: !runtimeLifecycle.isBootstrapping
        case .onboarding: runtimeLifecycle.runtimeDeferredUntilWelcomeExit
        case .bootstrapping, .ready: false
        }
        guard client == nil, noRuntimeYet,
              let path = try? runtimeLifecycle.marmotRootPath()
        else { return .unavailable }
        return .root(path: path)
    }

    /// Whether the proxy screen can read and save now: not while a runtime
    /// is starting or stopping. Cheap enough for a view to observe.
    var canEditNetworkPolicy: Bool {
        if client != nil { return isCurrentClientStarted && canUseLiveRuntime }
        return switch phase {
        case .failed: !runtimeLifecycle.isBootstrapping
        case .onboarding: runtimeLifecycle.runtimeDeferredUntilWelcomeExit
        case .bootstrapping, .ready: false
        }
    }

    /// Saves the network choice if this launch has none yet, then opens the
    /// runtime when the user leaves Welcome for Sign In or Sign Up (also in
    /// Add Profile). Account setup never starts while the route in use differs
    /// from the saved one.
    @MainActor
    func openRuntimeForWelcomeExit() async -> WelcomeExitOutcome {
        guard !networkSettings.restartPending else { return .restartNeeded }
        if runtimeLifecycle.runtimeDeferredUntilWelcomeExit {
            switch await networkSettings.commitForWelcomeExit(on: networkPolicyTarget) {
            case .failure(let failure): return .couldNotSave(failure)
            case .success(.savedForRestart): return .restartNeeded
            case .success(.installed): break
            }
        }
        await runtimeLifecycle.openRuntimeForWelcomeExit()
        if case .failed = phase { return .failed }
        guard !networkSettings.restartPending else { return .restartNeeded }
        return phaseOwnsLiveRuntime && isCurrentClientStarted ? .ready : .interrupted
    }
}
