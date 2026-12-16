import Foundation
import MarmotKit

/// The runtime operations `AttachmentPolicyBridge` orders. `MarmotClient`
/// conforms; tests substitute a fake to observe the order.
protocol AttachmentPolicyRuntime: AnyObject {
    var cursorPersistence: CursorPersistenceFfi { get }
    func listAccounts() async throws -> [AccountSummaryFfi]
    func onboardingSnapshot(accountID: String) async throws -> OnboardingSnapshotFfi?
    func beginNetworkClassUpdate(accountRef: String) async throws -> String
    func attachmentDownloadPolicy(accountRef: String) async throws -> AttachmentDownloadPolicyFfi
    func setAttachmentDownloadPolicy(accountRef: String, policy: AttachmentDownloadPolicyFfi) async throws
    func automaticFetchPolicy(accountRef: String) async throws -> AutomaticFetchPolicyFfi
    func setAutomaticFetchPolicy(accountRef: String, policy: AutomaticFetchPolicyFfi) async throws
    func setRuntimeNetworkClass(accountRef: String, generation: String,
                                networkClass: RuntimeNetworkClassFfi) async throws -> Bool
    func accountFollows(accountRef: String) async throws -> Set<String>
    func presentedChatList(accountRef: String, includeArchived: Bool) async throws -> PresentedChatListSnapshotFfi
    func trustedFetchSenders(accountRef: String) async throws -> [String]
    func setTrustedFetchSender(accountRef: String, publicKeyHex: String, trusted: Bool) async throws -> Bool
}

extension AttachmentPolicyRuntime {
    func accountFollows(accountRef: String) async throws -> Set<String> { [] }
    func presentedChatList(accountRef: String, includeArchived: Bool) async throws -> PresentedChatListSnapshotFfi {
        throw AttachmentReadError.unavailable
    }
    func trustedFetchSenders(accountRef: String) async throws -> [String] { [] }
    func setTrustedFetchSender(accountRef: String, publicKeyHex: String, trusted: Bool) async throws -> Bool { false }
}

/// Computed automatic fetch policy paired with whether applying it restores
/// the pre-override baseline (so a superseded write never deletes the saved
/// baseline while a newer scope change is in flight).
nonisolated struct AutomaticFetchPolicyUpdate: Equatable, Sendable {
    let policy: AutomaticFetchPolicyFfi
    let clearsBaseline: Bool
}

/// Where the bridge reads each account's durable fetch policy and runtime OS
/// network class (including Lockdown Mode), and reports when one was applied.
/// `MediaAutoDownloadStore` conforms.
protocol AttachmentPermissionSource: AnyObject {
    var runtimeNetworkClass: RuntimeNetworkClassFfi { get }
    var needsContactsSync: Bool { get }
    var needsMDKTrustedSendersSync: Bool { get }
    func automaticFetchPolicy(accountID: String, existing: AutomaticFetchPolicyFfi) -> AutomaticFetchPolicyUpdate
    func didApplyAutomaticFetchPolicy(accountID: String, clearsBaseline: Bool)
    func cachedLockdownContacts(forAccountIdHex accountIdHex: String) -> Set<String>?
    func updateLockdownContacts(_ contacts: Set<String>, forAccountIdHex accountIdHex: String, accountLabel: String?)
    func didApplyAttachmentPermission()
}

extension AttachmentPermissionSource {
    var needsContactsSync: Bool { false }
    var needsMDKTrustedSendersSync: Bool { needsContactsSync }
    func didApplyAutomaticFetchPolicy(accountID: String, clearsBaseline: Bool) {}
    func cachedLockdownContacts(forAccountIdHex accountIdHex: String) -> Set<String>? { nil }
    func updateLockdownContacts(_ contacts: Set<String>, forAccountIdHex accountIdHex: String, accountLabel: String?) {}
}

nonisolated extension MarmotClient: AttachmentPolicyRuntime {
    func beginNetworkClassUpdate(accountRef: String) async throws -> String {
        try await marmot.beginNetworkClassUpdate(accountRef: accountRef)
    }

    func attachmentDownloadPolicy(accountRef: String) async throws -> AttachmentDownloadPolicyFfi {
        try await marmot.attachmentDownloadPolicy(accountRef: accountRef)
    }

    func setAttachmentDownloadPolicy(accountRef: String, policy: AttachmentDownloadPolicyFfi) async throws {
        try await marmot.setAttachmentDownloadPolicy(accountRef: accountRef, policy: policy)
    }

    func automaticFetchPolicy(accountRef: String) async throws -> AutomaticFetchPolicyFfi {
        try await marmot.automaticFetchPolicy(accountRef: accountRef)
    }

    func setAutomaticFetchPolicy(accountRef: String, policy: AutomaticFetchPolicyFfi) async throws {
        try await marmot.setAutomaticFetchPolicy(accountRef: accountRef, policy: policy)
    }

    func setRuntimeNetworkClass(accountRef: String, generation: String,
                                networkClass: RuntimeNetworkClassFfi) async throws -> Bool {
        try await marmot.setRuntimeNetworkClass(accountRef: accountRef, generation: generation,
                                                networkClass: networkClass)
    }

    func trustedFetchSenders(accountRef: String) async throws -> [String] {
        try await marmot.trustedFetchSenders(accountRef: accountRef)
    }

    func setTrustedFetchSender(accountRef: String, publicKeyHex: String, trusted: Bool) async throws -> Bool {
        try await marmot.setTrustedFetchSender(accountRef: accountRef, publicKeyHex: publicKeyHex, trusted: trusted)
    }
}

extension MediaAutoDownloadStore: AttachmentPermissionSource {}

/// Revokes in event order; obsolete policy evaluations never grant a newer generation.
@MainActor
final class AttachmentPolicyBridge {
    nonisolated static let shared = AttachmentPolicyBridge()

    /// The runtime currently targeted by `synchronize`. Not exposed to
    /// `NWPathMonitor`'s `policyDidChange()` until `clientAcceptsPolicyChanges`
    /// is enabled by a post-start sync (never during `beforeStart: true`).
    /// `reconciledClient` tracks the runtime whose post-start policy sync
    /// actually succeeded so a failed sync is retried on the next activation.
    private weak var currentClient: (any AttachmentPolicyRuntime)?
    private weak var reconciledClient: (any AttachmentPolicyRuntime)?
    private var clientAcceptsPolicyChanges = false
    private var revision: UInt64 = 0
    private var detachEpoch: UInt64 = 0
    private var policyTail: Task<Void, Error>?
    private var revocationTail: Task<[(AccountSummaryFfi, String)], Error>?
    private var contactsRefreshTask: Task<Void, Never>?
    private let permissions: @MainActor @Sendable () -> any AttachmentPermissionSource

    /// `permissions` is read per event so the shared bridge and
    /// `MediaAutoDownloadStore.shared` can refer to each other.
    nonisolated init(
        permissions: @escaping @MainActor @Sendable () -> any AttachmentPermissionSource = { MediaAutoDownloadStore.shared }
    ) {
        self.permissions = permissions
    }

    func policyDidChange() {
        guard clientAcceptsPolicyChanges, let client = currentClient else { return }
        let task = schedule(client, beforeStart: false, updatedLimits: nil)
        Task { _ = try? await task.value }
    }

    /// Re-checks follows and accepted 1-on-1 chats when any setting uses the
    /// `.contacts` scope, triggering a full policy/trust reconciliation when:
    /// - the prior sync failed to reconcile (`reconciledClient !== client`),
    /// - any read fails (fail-closed: routes through revocation), or
    /// - the resolved contacts set differs from the cached contacts.
    @discardableResult
    func refreshContactsIfChanged() -> Task<Void, Never>? {
        guard clientAcceptsPolicyChanges,
              let client = currentClient,
              permissions().needsContactsSync else { return nil }
        let epoch = detachEpoch
        contactsRefreshTask?.cancel()
        if reconciledClient !== client {
            let syncTask = schedule(client, beforeStart: false, updatedLimits: nil)
            let task = Task { @MainActor in
                _ = try? await syncTask.value
            }
            contactsRefreshTask = task
            return task
        }
        let task = Task { @MainActor [weak self, weak client] in
            guard let self, let client,
                  !Task.isCancelled,
                  self.detachEpoch == epoch,
                  self.clientAcceptsPolicyChanges,
                  self.currentClient === client,
                  self.permissions().needsContactsSync else { return }
            var needsResync = false
            do {
                let accounts = try await client.listAccounts()
                for account in accounts where !account.signedOut {
                    try Task.checkCancellation()
                    guard self.detachEpoch == epoch,
                          self.currentClient === client else { return }
                    let checkpoint = try await client.onboardingSnapshot(accountID: account.accountIdHex)
                    guard Self.configures(onboardingReady: checkpoint?.ready) else { continue }
                    let resolved = try await Self.resolveContacts(client: client, accountRef: account.accountIdHex)
                    if self.permissions().cachedLockdownContacts(forAccountIdHex: account.accountIdHex) != resolved {
                        needsResync = true
                        break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                // Fail closed: route refresh errors through revocation and
                // reconciliation rather than keeping stale download permissions.
                needsResync = true
            }
            guard needsResync,
                  !Task.isCancelled,
                  self.detachEpoch == epoch,
                  self.clientAcceptsPolicyChanges,
                  self.currentClient === client,
                  self.permissions().needsContactsSync else { return }
            let syncTask = self.schedule(client, beforeStart: false, updatedLimits: nil)
            _ = try? await syncTask.value
        }
        contactsRefreshTask = task
        return task
    }

    func isAttached(to client: any AttachmentPolicyRuntime) -> Bool {
        currentClient === client && clientAcceptsPolicyChanges && reconciledClient === client
    }

    /// Detaches `client` so `NWPathMonitor` / preference updates cannot race
    /// `shutdownAndClose()`, and cancels in-flight bridge work. Returns the
    /// cancelled policy tail so lifecycle cleanup can drain it after storage
    /// closes.
    @discardableResult
    func detach(client: any AttachmentPolicyRuntime) -> Task<Void, Error>? {
        guard currentClient === client else { return nil }
        currentClient = nil
        reconciledClient = nil
        clientAcceptsPolicyChanges = false
        revision &+= 1
        detachEpoch &+= 1
        let revoked = revocationTail
        let tail = policyTail
        let contactsRefresh = contactsRefreshTask
        revocationTail = nil
        policyTail = nil
        contactsRefreshTask = nil
        revoked?.cancel()
        tail?.cancel()
        contactsRefresh?.cancel()
        return tail
    }

    /// Detaches `client` and revokes any already-granted automatic attachment
    /// permissions across every signed-in account so surviving profiles cannot
    /// continue automatic downloads while erasure or erasure recovery is active.
    func revokeAndDetach(client: any AttachmentPolicyRuntime) async {
        let tail = detach(client: client)
        _ = try? await tail?.value
        guard let accounts = try? await client.listAccounts() else { return }
        for account in accounts where !account.signedOut {
            _ = try? await client.beginNetworkClassUpdate(accountRef: account.accountIdHex)
        }
    }

    func synchronize(_ client: any AttachmentPolicyRuntime, beforeStart: Bool = false,
                     updatedLimits: (account: String, policy: AttachmentDownloadPolicyFfi)? = nil) async throws {
        guard client.cursorPersistence == .advance else { return }
        if currentClient !== client {
            reconciledClient = nil
        }
        currentClient = client
        clientAcceptsPolicyChanges = !beforeStart
        try await schedule(client, beforeStart: beforeStart, updatedLimits: updatedLimits).value
    }

    private func schedule(_ client: any AttachmentPolicyRuntime, beforeStart: Bool,
                          updatedLimits: (account: String, policy: AttachmentDownloadPolicyFfi)?) -> Task<Void, Error> {
        revision &+= 1
        let event = revision
        let epoch = detachEpoch
        if !beforeStart, reconciledClient === client {
            reconciledClient = nil
        }
        let previous = revocationTail
        let revocation = Task { @MainActor in
            _ = try? await previous?.value
            try Task.checkCancellation()
            guard self.detachEpoch == epoch else { throw CancellationError() }
            let accounts = try await client.listAccounts()
            var generations: [(AccountSummaryFfi, String)] = []
            for account in accounts where !account.signedOut {
                try Task.checkCancellation()
                guard self.detachEpoch == epoch else { throw CancellationError() }
                do {
                    let generation = try await client.beginNetworkClassUpdate(accountRef: account.accountIdHex)
                    generations.append((account, generation))
                } catch MarmotKitError.AttachmentAccountSignedOut { continue }
            }
            return generations
        }
        revocationTail = revocation
        let previousPolicy = policyTail
        let application = Task { @MainActor in
            let generations = try await revocation.value
            // Keep durable quota writes ordered while revocation runs promptly.
            _ = try? await previousPolicy?.value
            try Task.checkCancellation()
            guard self.detachEpoch == epoch else { throw CancellationError() }
            let limitsEdited = updatedLimits != nil
            var appliedLimits = false
            var appliedPermission = false
            var reconciledAllEligibleAccounts = true
            for (account, generation) in generations {
                try Task.checkCancellation()
                guard self.detachEpoch == epoch else { throw CancellationError() }
                do {
                    let checkpoint = try await client.onboardingSnapshot(accountID: account.accountIdHex)
                    guard Self.configures(onboardingReady: checkpoint?.ready) else { continue }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    reconciledAllEligibleAccounts = false
                    continue
                }
                guard !Task.isCancelled, revision == event, currentClient === client else {
                    try Self.endSupersededEvent(limitsEdited: limitsEdited)
                    return
                }
                let old = try await client.attachmentDownloadPolicy(accountRef: account.accountIdHex)
                let update = Self.policy(old, for: account, applying: updatedLimits)
                appliedLimits = appliedLimits || update.appliesLimits
                guard !Task.isCancelled, revision == event, currentClient === client else {
                    try Self.endSupersededEvent(limitsEdited: limitsEdited)
                    return
                }
                if update.policy != old {
                    try await client.setAttachmentDownloadPolicy(accountRef: account.accountIdHex,
                                                                 policy: update.policy)
                }
                guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                if !beforeStart {
                    let syncsContacts = permissions().needsContactsSync
                    let syncsMDKTrust = permissions().needsMDKTrustedSendersSync
                    do {
                        let resolvedContacts: Set<String>? = if syncsContacts {
                            try await Self.resolveContacts(client: client, accountRef: account.accountIdHex)
                        } else {
                            nil
                        }
                        guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                        let desiredMDKTrusted: Set<String> = syncsMDKTrust ? (resolvedContacts ?? []) : []
                        let currentTrusted = try await client.trustedFetchSenders(accountRef: account.accountIdHex)
                        let existingSet = Set(currentTrusted.map { $0.lowercased() })
                        // Remove stale trusted senders before adding new ones so a
                        // partial failure fails conservative rather than leaving a
                        // former contact trusted (or leaving trusted senders behind
                        // after leaving `.contacts` mode).
                        for pubkey in existingSet.subtracting(desiredMDKTrusted).sorted() {
                            try Task.checkCancellation()
                            guard revision == event, currentClient === client else { break }
                            _ = try await client.setTrustedFetchSender(
                                accountRef: account.accountIdHex,
                                publicKeyHex: pubkey,
                                trusted: false
                            )
                        }
                        for pubkey in desiredMDKTrusted.subtracting(existingSet).sorted() {
                            try Task.checkCancellation()
                            guard revision == event, currentClient === client else { break }
                            _ = try await client.setTrustedFetchSender(
                                accountRef: account.accountIdHex,
                                publicKeyHex: pubkey,
                                trusted: true
                            )
                        }
                        guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                        if let resolvedContacts {
                            permissions().updateLockdownContacts(
                                resolvedContacts,
                                forAccountIdHex: account.accountIdHex,
                                accountLabel: account.label
                            )
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Fail closed: keep the previous host contacts cache and
                        // retain revocation for this account until reconciliation succeeds.
                        reconciledAllEligibleAccounts = false
                        continue
                    }
                    guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                }
                let existingFetchPolicy = try await client.automaticFetchPolicy(accountRef: account.accountIdHex)
                let fetchUpdate = permissions().automaticFetchPolicy(
                    accountID: account.accountIdHex,
                    existing: existingFetchPolicy
                )
                guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                if fetchUpdate.policy != existingFetchPolicy {
                    try await client.setAutomaticFetchPolicy(
                        accountRef: account.accountIdHex,
                        policy: fetchUpdate.policy
                    )
                }
                guard !Task.isCancelled, revision == event, currentClient === client else { continue }
                permissions().didApplyAutomaticFetchPolicy(
                    accountID: account.accountIdHex,
                    clearsBaseline: fetchUpdate.clearsBaseline
                )
                guard Self.grantsPermission(
                    beforeStart: beforeStart,
                    isCurrentEvent: !Task.isCancelled && revision == event && currentClient === client
                ) else { continue }
                let networkClass = permissions().runtimeNetworkClass
                // A stale generation is consumed as-is; never mint a replacement for this event.
                let applied = try await client.setRuntimeNetworkClass(
                    accountRef: account.accountIdHex,
                    generation: generation,
                    networkClass: networkClass
                )
                if !applied { reconciledAllEligibleAccounts = false }
                appliedPermission = appliedPermission || applied
            }
            if appliedPermission, !Task.isCancelled, revision == event, currentClient === client {
                permissions().didApplyAttachmentPermission()
            }
            try Self.finishEvent(limitsEdited: limitsEdited, appliedLimits: appliedLimits)
            if reconciledAllEligibleAccounts, !beforeStart, !Task.isCancelled, revision == event, currentClient === client {
                self.reconciledClient = client
            }
        }
        policyTail = application
        return application
    }

    /// Accounts still in onboarding keep their stored policy and are not granted
    /// the permission again until they are ready; an account with no checkpoint
    /// is configured.
    nonisolated static func configures(onboardingReady: Bool?) -> Bool {
        onboardingReady ?? true
    }

    /// Ends an event that a newer event or a replaced client superseded. A save
    /// of edited limits fails as cancelled, so Settings never reports it as
    /// saved; a background resync just stops.
    nonisolated static func endSupersededEvent(limitsEdited: Bool) throws {
        if limitsEdited { throw CancellationError() }
    }

    /// The captured permission is granted only by the current event, and never
    /// by a `beforeStart` sync, which writes policy only.
    nonisolated static func grantsPermission(beforeStart: Bool, isCurrentEvent: Bool) -> Bool {
        !beforeStart && isCurrentEvent
    }

    /// A save of edited limits that matched no configurable account fails, so
    /// Settings reports the save as failed instead of saved.
    nonisolated static func finishEvent(limitsEdited: Bool, appliedLimits: Bool) throws {
        if limitsEdited, !appliedLimits { throw AttachmentReadError.unavailable }
    }

    /// The policy to store for `account`: edited limits only when they name this
    /// account by key or label, and `automatic` always on.
    nonisolated static func policy(
        _ current: AttachmentDownloadPolicyFfi,
        for account: AccountSummaryFfi,
        applying limits: (account: String, policy: AttachmentDownloadPolicyFfi)?
    ) -> (policy: AttachmentDownloadPolicyFfi, appliesLimits: Bool) {
        var policy = current
        var appliesLimits = false
        if let limits, limits.account == account.accountIdHex || limits.account == account.label {
            appliesLimits = true
            policy.retainedBytes = limits.policy.retainedBytes
            policy.diskReserve = limits.policy.diskReserve
            policy.transferLimit = limits.policy.transferLimit
        }
        // Previous iOS versions used this flag as an all-category network gate.
        // HostManaged's runtime permission now owns that decision.
        policy.automatic = true
        return (policy, appliesLimits)
    }

    /// Resolves contacts for `.contacts` auto-load scopes: kind-3 follows plus
    /// accepted 1-on-1 direct-message peers (normalized lowercase hex). Throws
    /// when either read fails so callers fail closed rather than wiping trust.
    static func resolveContacts(
        client: any AttachmentPolicyRuntime,
        accountRef: String
    ) async throws -> Set<String> {
        let follows = try await client.accountFollows(accountRef: accountRef)
        let snapshot = try await client.presentedChatList(accountRef: accountRef, includeArchived: true)
        let dmPeers = Set(
            snapshot.rows.compactMap { entry -> String? in
                guard entry.row.conversationKind == .direct,
                      !entry.row.pendingConfirmation,
                      entry.row.selfMembership == .member,
                      let peer = entry.presentation.peerId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !peer.isEmpty
                else { return nil }
                return peer
            }
        )
        return Set(follows.map { $0.lowercased() }).union(dmPeers)
    }
}
