import Foundation
import Synchronization
@testable import MarmotKit
@testable import whitenoise_ios

/// MDK's network-policy calls with scripted answers: each save takes the
/// next result, and every saved policy is kept for the test to read.
final class ScriptedPolicyCalls: Sendable {
    let saved = Mutex<[NetworkPolicyFfi]>([])
    let checked = Mutex<[NetworkPolicyFfi]>([])
    private let results: Mutex<[Result<NetworkPolicySaveFfi, MarmotKitError>]>
    private let liveStatus: NetworkStatusFfi?
    private let savedStatus: Result<NetworkStatusFfi?, MarmotKitError>
    private let checkOutcome: NetworkCheckOutcomeFfi

    init(
        _ results: [Result<NetworkPolicySaveFfi, MarmotKitError>],
        live: NetworkStatusFfi? = nil,
        saved: Result<NetworkStatusFfi?, MarmotKitError> = .success(nil),
        check: NetworkCheckOutcomeFfi = .tor
    ) {
        self.results = Mutex(results)
        liveStatus = live
        savedStatus = saved
        checkOutcome = check
    }

    var calls: NetworkPolicyCalls {
        let save: @Sendable (NetworkPolicyFfi) throws -> NetworkPolicySaveFfi = { [self] policy in
            saved.withLock { $0.append(policy) }
            return try results.withLock { $0.removeFirst() }.get()
        }
        let load: @Sendable () throws -> NetworkStatusFfi? = { [savedStatus] in try savedStatus.get() }
        return NetworkPolicyCalls(
            savedOnRoot: { _ in try load() },
            savedOnClient: { _ in try load() },
            saveOnRoot: { policy, _ in try save(policy) },
            saveOnClient: { policy, _ in try save(policy) },
            live: { [liveStatus] in liveStatus },
            check: { [self] policy in
                checked.withLock { $0.append(policy) }
                return checkOutcome
            }
        )
    }
}
