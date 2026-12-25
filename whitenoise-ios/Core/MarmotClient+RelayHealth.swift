import Foundation
import MarmotKit

extension MarmotClient {
    /// Local read of the account's per-relay health, NIP-11 capabilities, and
    /// active/dismissed warnings. Never dials.
    func accountRelayHealth(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await marmot.accountRelayHealth(accountRef: accountRef)
    }

    /// Runs a bounded reachability/inbox check across the account's allowed
    /// inbox and NIP-65 relays. Throws `MarmotKitError.RelayCheckRunning` if
    /// another check for the same account is already in progress.
    func checkAccountRelays(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await marmot.checkAccountRelays(accountRef: accountRef)
    }

    /// Snoozes a non-critical relay warning matching `(kind, affectedRelaysFingerprint)`
    /// for MDK's 14-day window and returns the updated health snapshot.
    /// Throws `MarmotKitError.RelayWarningNotDismissible` for `.critical` warnings.
    func dismissRelayWarning(
        accountRef: String,
        kind: RelayWarningKindFfi,
        affectedRelaysFingerprint: String
    ) async throws -> AccountRelayHealthFfi {
        try await marmot.dismissRelayWarning(
            accountRef: accountRef,
            kind: kind,
            affectedRelaysFingerprint: affectedRelaysFingerprint
        )
    }

    /// Clears all snoozed relay warnings for the account and returns the
    /// updated health snapshot.
    func clearDismissedRelayWarnings(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await marmot.clearDismissedRelayWarnings(accountRef: accountRef)
    }

    /// Pure local computation of a consent-gated relay repair proposal. Zero
    /// network I/O; never signs or publishes events.
    func proposeRelayRepair(
        accountRef: String,
        scope: RelayRepairScopeFfi
    ) async throws -> RelayRepairProposalFfi {
        try await marmot.proposeRelayRepair(accountRef: accountRef, scope: scope)
    }

    /// Revalidates, signs, publishes, and commits a user-confirmed repair
    /// proposal. Throws `MarmotKitError.StaleRelayRepairProposal` before
    /// publishing if relay lists, policy, or health changed.
    func applyRelayRepair(
        accountRef: String,
        proposal: RelayRepairProposalFfi
    ) async throws -> RelayRepairApplyOutcomeFfi {
        try await marmot.applyRelayRepair(accountRef: accountRef, proposal: proposal)
    }
}
