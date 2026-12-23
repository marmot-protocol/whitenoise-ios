import SwiftUI
import MarmotKit

@MainActor
protocol RelaysViewModelDataSource: AnyObject {
    var activeAccountRef: String? { get }

    func loadAccountRelayLists(accountRef: String) async throws -> AccountRelayListsFfi
    func classifyRelayEndpoints(_ endpoints: [String]) async throws -> [RelayEndpointClassificationFfi]
    func saveAccountRelayLists(
        accountRef: String,
        relays: [String],
        target: RelayListTarget,
        currentLists: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi
    func loadAccountRelayHealth(accountRef: String) async throws -> AccountRelayHealthFfi
    func checkAccountRelays(accountRef: String) async throws -> AccountRelayHealthFfi
    func dismissRelayWarning(
        accountRef: String,
        kind: RelayWarningKindFfi,
        affectedRelaysFingerprint: String
    ) async throws -> AccountRelayHealthFfi
    func clearDismissedRelayWarnings(accountRef: String) async throws -> AccountRelayHealthFfi
    func proposeRelayRepair(
        accountRef: String,
        scope: RelayRepairScopeFfi
    ) async throws -> RelayRepairProposalFfi
    func applyRelayRepair(
        accountRef: String,
        proposal: RelayRepairProposalFfi
    ) async throws -> RelayRepairApplyOutcomeFfi
    func publishRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef accountRef: String)
    func present(_ toast: Toast)
}

extension AppState: RelaysViewModelDataSource {
    func loadAccountRelayLists(accountRef: String) async throws -> AccountRelayListsFfi {
        try await currentMarmotClient().accountRelayLists(accountRef: accountRef)
    }

    func classifyRelayEndpoints(_ endpoints: [String]) async throws -> [RelayEndpointClassificationFfi] {
        let client = try currentMarmotClient()
        return await client.classifyRelayEndpoints(endpoints)
    }

    func saveAccountRelayLists(
        accountRef: String,
        relays: [String],
        target: RelayListTarget,
        currentLists: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi {
        let client = try currentMarmotClient()
        return try await RelaySettings.saveAccountRelays(
            accountRef: accountRef,
            relays: relays,
            target: target,
            currentLists: currentLists,
            manager: client
        )
    }

    func loadAccountRelayHealth(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await currentMarmotClient().accountRelayHealth(accountRef: accountRef)
    }

    func checkAccountRelays(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await currentMarmotClient().checkAccountRelays(accountRef: accountRef)
    }

    func dismissRelayWarning(
        accountRef: String,
        kind: RelayWarningKindFfi,
        affectedRelaysFingerprint: String
    ) async throws -> AccountRelayHealthFfi {
        try await currentMarmotClient().dismissRelayWarning(
            accountRef: accountRef,
            kind: kind,
            affectedRelaysFingerprint: affectedRelaysFingerprint
        )
    }

    func clearDismissedRelayWarnings(accountRef: String) async throws -> AccountRelayHealthFfi {
        try await currentMarmotClient().clearDismissedRelayWarnings(accountRef: accountRef)
    }

    func proposeRelayRepair(
        accountRef: String,
        scope: RelayRepairScopeFfi
    ) async throws -> RelayRepairProposalFfi {
        try await currentMarmotClient().proposeRelayRepair(accountRef: accountRef, scope: scope)
    }

    func applyRelayRepair(
        accountRef: String,
        proposal: RelayRepairProposalFfi
    ) async throws -> RelayRepairApplyOutcomeFfi {
        try await currentMarmotClient().applyRelayRepair(accountRef: accountRef, proposal: proposal)
    }

    func publishRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef accountRef: String) {
        relayHealth.apply(health, forAccountRef: accountRef, using: self)
    }
}

nonisolated enum RelayEndpointPreflight {
    struct Rejection: LocalizedError {
        let policy: RelayEndpointPolicyFfi?
        let endpoint: String?

        var errorDescription: String? {
            let display = endpoint.flatMap {
                ContentSanitizer.relayDisplayLine($0, maxLength: 120)
            }
            switch policy {
            case .retired:
                return display.map { L10n.formatted("%@ is a retired relay.", $0) }
                    ?? L10n.string("That relay is retired.")
            case .unsafe:
                return display.map { L10n.formatted("%@ isn't safe to connect to.", $0) }
                    ?? L10n.string("That relay isn't safe to connect to.")
            case .invalid:
                return display.map { L10n.formatted("%@ isn't a valid relay URL.", $0) }
                    ?? L10n.string("That isn't a valid relay URL.")
            case .allowed, nil:
                return L10n.string("Relay validation returned an incomplete result.")
            }
        }
    }

    static func validatedRelays(
        inputs: [String],
        classifications: [RelayEndpointClassificationFfi]
    ) throws -> [String] {
        guard classifications.count == inputs.count else {
            throw Rejection(policy: nil, endpoint: nil)
        }

        var seen = Set<String>()
        var relays: [String] = []
        for (input, classification) in zip(inputs, classifications) {
            guard classification.endpoint == input else {
                throw Rejection(policy: nil, endpoint: nil)
            }
            guard classification.policy == .allowed else {
                throw Rejection(policy: classification.policy, endpoint: input)
            }
            guard let normalized = classification.normalizedEndpoint,
                  seen.insert(normalized).inserted
            else {
                if classification.normalizedEndpoint == nil {
                    throw Rejection(policy: nil, endpoint: input)
                }
                continue
            }
            relays.append(normalized)
        }
        return relays
    }
}

/// Screen store for `RelaysView`. Holds relay-editing, per-relay health,
/// warning dismissal, and consent-gated repair UI state and routes reads/writes
/// through Marmot (off MainActor via `MarmotClient`), so the view is pure
/// rendering.
///
/// Methods take an AppState-compatible data source rather than retaining it —
/// the view always has AppState via `@Environment`, and tests can drive
/// async/reload/account-switch interleavings without constructing a Marmot
/// runtime.
@MainActor
@Observable
final class RelaysViewModel {
    private struct QueuedRelayDelete {
        var urls: [String]
        let target: RelayListTarget
        let accountRef: String
        let expectedRelays: [String]?

        func canApply(accountRef: String?, relays: [String]) -> Bool {
            guard self.accountRef == accountRef else { return false }
            guard let expectedRelays else { return true }
            return expectedRelays == relays
        }
    }

    var lists: AccountRelayListsFfi?
    var health: AccountRelayHealthFfi?
    var pendingUrl = ""
    @ObservationIgnored private var actionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var healthTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var boundAccountRef: String?
    @ObservationIgnored private var accountEpoch = 0

    deinit {
        for task in actionTasks.values { task.cancel() }
        for task in healthTasks.values { task.cancel() }
    }

    var saveError: String?
    /// The list whose save produced `saveError`, so the error shows in its section.
    var saveErrorTarget: RelayListTarget?
    var savedAt: Date?
    var loadError: String?

    var isCheckingRelays = false
    var checkStatusMessage: String?
    var dismissingWarningIDs: Set<String> = []
    var isClearingDismissedWarnings = false

    var isProposingRepair = false
    var isApplyingRepair = false
    var repairProposal: RelayRepairProposalPresentation?
    var staleProposalNotice: String?
    var repairNotice: String?
    var repairOutcome: RelayRepairApplyOutcomePresentation?
    var repairError: String?
    @ObservationIgnored private var repairProposalAccountRef: String?

    private var actionGate = AsyncActionGate()
    private var reloadRequestedAfterSave = false
    private var queuedRelayDeletes: [QueuedRelayDelete] = []

    var isSaving: Bool { actionGate.isRunning }

    var currentRelays: [String] {
        guard let lists else { return [] }
        return RelaySettings.editableRelays(from: lists)
    }

    var currentInboxRelays: [String] {
        guard let lists else { return [] }
        return RelaySettings.editableInboxRelays(from: lists)
    }

    var activeWarnings: [RelayHealthPresentation.WarningItem] {
        guard let health else { return [] }
        return RelayHealthPresentation.activeWarnings(from: health)
    }

    var dismissedWarnings: [RelayHealthPresentation.WarningItem] {
        guard let health else { return [] }
        return RelayHealthPresentation.dismissedWarnings(from: health)
    }

    var healthRows: [RelayHealthPresentation.RowPresentation] {
        guard let health else { return [] }
        return health.rows.map(RelayHealthPresentation.rowPresentation(for:))
    }

    var canCheckRelays: Bool {
        lists != nil && !isCheckingRelays && !isApplyingRepair
    }

    var canSuggestFix: Bool {
        lists != nil && !isSaving && !isProposingRepair && !isApplyingRepair
    }

    func relays(for target: RelayListTarget) -> [String] {
        switch target {
        case .nip65: currentRelays
        case .inbox: currentInboxRelays
        }
    }

    var canAdd: Bool { canAdd(to: .nip65) }

    func canAdd(to target: RelayListTarget) -> Bool {
        guard lists != nil,
              !isSaving,
              let normalized = RelaySettings.normalizedRelayURL(pendingUrl)
        else { return false }
        return !relays(for: target).contains(normalized)
    }

    /// Cancels in-flight health/repair work and discards previous-account state
    /// immediately whenever the active account changes.
    func resetForAccountChangeIfNeeded(to accountRef: String?) {
        guard boundAccountRef != accountRef else { return }
        let hadPreviousAccount = boundAccountRef != nil
        boundAccountRef = accountRef
        guard hadPreviousAccount || accountRef == nil else { return }
        accountEpoch &+= 1
        for task in healthTasks.values { task.cancel() }
        healthTasks.removeAll()
        lists = nil
        health = nil
        loadError = nil
        saveError = nil
        saveErrorTarget = nil
        isCheckingRelays = false
        checkStatusMessage = nil
        dismissingWarningIDs.removeAll()
        isClearingDismissedWarnings = false
        isProposingRepair = false
        isApplyingRepair = false
        repairProposal = nil
        repairProposalAccountRef = nil
        staleProposalNotice = nil
        repairNotice = nil
        repairOutcome = nil
        repairError = nil
    }

    private func matchesAccount(_ accountRef: String, epoch: Int, using dataSource: any RelaysViewModelDataSource) -> Bool {
        accountEpoch == epoch && dataSource.activeAccountRef == accountRef
    }

    private func requestReloadAfterSave() {
        reloadRequestedAfterSave = true
    }

    private func drainDeferredReload(using dataSource: any RelaysViewModelDataSource) async {
        guard reloadRequestedAfterSave else { return }
        reloadRequestedAfterSave = false
        await reload(using: dataSource)
    }

    private func deferOrReload(using dataSource: any RelaysViewModelDataSource) async {
        if actionGate.isRunning {
            requestReloadAfterSave()
        } else {
            await reload(using: dataSource)
        }
    }

    private func canApplyReload(
        startedAt ticket: Int,
        accountRef: String?,
        epoch: Int,
        using dataSource: any RelaysViewModelDataSource
    ) -> Bool {
        actionGate.canApplyReload(startedAt: ticket)
            && accountEpoch == epoch
            && dataSource.activeAccountRef == accountRef
    }

    func reload(using dataSource: any RelaysViewModelDataSource) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        let epoch = accountEpoch
        guard let reloadTicket = actionGate.reloadTicket() else {
            requestReloadAfterSave()
            return
        }
        guard let ref = accountRef else {
            lists = nil
            health = nil
            loadError = nil
            return
        }
        do {
            let loadedLists = try await dataSource.loadAccountRelayLists(accountRef: ref)
            guard canApplyReload(startedAt: reloadTicket, accountRef: accountRef, epoch: epoch, using: dataSource) else {
                await deferOrReload(using: dataSource)
                return
            }
            lists = loadedLists
            loadError = nil
        } catch {
            guard canApplyReload(startedAt: reloadTicket, accountRef: accountRef, epoch: epoch, using: dataSource) else {
                await deferOrReload(using: dataSource)
                return
            }
            // Keep the last-known list on a transient reload failure rather than
            // blanking an already-loaded screen back to the loading state.
            if lists == nil {
                loadError = UserFacingError.message(for: error)
            }
        }
        await reloadHealth(using: dataSource)
    }

    /// Refreshes local relay health projection (no network I/O). Invoked on
    /// screen load, manual edits, and `MarmotEventFfi.relayHealthChanged`.
    func reloadHealth(using dataSource: any RelaysViewModelDataSource) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        let epoch = accountEpoch
        guard let ref = accountRef else { return }
        guard let loadedHealth = try? await dataSource.loadAccountRelayHealth(accountRef: ref),
              matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
        health = loadedHealth
        dataSource.publishRelayHealth(loadedHealth, forAccountRef: ref)
    }

    // MARK: - Explicit Check Relays

    func triggerCheckRelays(using dataSource: any RelaysViewModelDataSource) {
        trackHealthTask { [weak self] in
            guard let self else { return }
            await self.checkRelays(using: dataSource)
        }
    }

    func checkRelays(using dataSource: any RelaysViewModelDataSource) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard !isCheckingRelays, let ref = accountRef else { return }
        let epoch = accountEpoch
        isCheckingRelays = true
        checkStatusMessage = nil

        do {
            let updatedHealth = try await dataSource.checkAccountRelays(accountRef: ref)
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isCheckingRelays = false
            health = updatedHealth
            dataSource.publishRelayHealth(updatedHealth, forAccountRef: ref)
            Haptics.success()
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isCheckingRelays = false
            if let marmotError = error as? MarmotKitError, case .RelayCheckRunning = marmotError {
                checkStatusMessage = UserFacingError.message(for: error)
                await reloadHealth(using: dataSource)
                return
            }
            Haptics.error()
            checkStatusMessage = UserFacingError.message(for: error)
            dataSource.present(UserFacingError.toast(title: L10n.string("Relay check failed"), error: error))
        }
    }

    // MARK: - Warning Dismissal & Restore

    func triggerDismissWarning(
        _ warning: RelayHealthPresentation.WarningItem,
        using dataSource: any RelaysViewModelDataSource
    ) {
        trackHealthTask { [weak self] in
            guard let self else { return }
            await self.dismissWarning(warning, using: dataSource)
        }
    }

    @discardableResult
    func dismissWarning(
        _ warning: RelayHealthPresentation.WarningItem,
        using dataSource: any RelaysViewModelDataSource
    ) async -> Bool {
        guard warning.isDismissible else { return false }
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard let ref = accountRef,
              !dismissingWarningIDs.contains(warning.id) else { return false }
        let epoch = accountEpoch
        dismissingWarningIDs.insert(warning.id)

        do {
            let updatedHealth = try await dataSource.dismissRelayWarning(
                accountRef: ref,
                kind: warning.kind,
                affectedRelaysFingerprint: warning.affectedRelaysFingerprint
            )
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            dismissingWarningIDs.remove(warning.id)
            health = updatedHealth
            dataSource.publishRelayHealth(updatedHealth, forAccountRef: ref)
            return true
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            dismissingWarningIDs.remove(warning.id)
            Haptics.error()
            dataSource.present(UserFacingError.toast(title: L10n.string("Couldn’t dismiss warning"), error: error))
            return false
        }
    }

    func triggerClearDismissedWarnings(using dataSource: any RelaysViewModelDataSource) {
        trackHealthTask { [weak self] in
            guard let self else { return }
            await self.clearDismissedWarnings(using: dataSource)
        }
    }

    @discardableResult
    func clearDismissedWarnings(using dataSource: any RelaysViewModelDataSource) async -> Bool {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard !isClearingDismissedWarnings, let ref = accountRef else { return false }
        let epoch = accountEpoch
        isClearingDismissedWarnings = true

        do {
            let updatedHealth = try await dataSource.clearDismissedRelayWarnings(accountRef: ref)
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            isClearingDismissedWarnings = false
            health = updatedHealth
            dataSource.publishRelayHealth(updatedHealth, forAccountRef: ref)
            return true
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            isClearingDismissedWarnings = false
            Haptics.error()
            dataSource.present(UserFacingError.toast(title: L10n.string("Couldn’t restore warnings"), error: error))
            return false
        }
    }

    // MARK: - Consent-Gated Relay Repair

    func triggerProposeRepair(
        scope: RelayRepairScopeFfi = .all,
        using dataSource: any RelaysViewModelDataSource
    ) {
        trackHealthTask { [weak self] in
            guard let self else { return }
            await self.proposeRepair(scope: scope, using: dataSource)
        }
    }

    /// Computes a local repair proposal (zero network I/O) and stages it for
    /// explicit user confirmation. Never calls `applyRelayRepair`.
    func proposeRepair(
        scope: RelayRepairScopeFfi = .all,
        using dataSource: any RelaysViewModelDataSource
    ) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard !isProposingRepair, !isApplyingRepair, let ref = accountRef else { return }
        let epoch = accountEpoch
        isProposingRepair = true
        repairError = nil
        repairNotice = nil
        staleProposalNotice = nil

        do {
            let proposal = try await dataSource.proposeRelayRepair(accountRef: ref, scope: scope)
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isProposingRepair = false
            let presentation = RelayRepairProposalPresentation(proposal: proposal)
            if presentation.isNoChanges {
                repairProposal = nil
                repairProposalAccountRef = nil
                repairNotice = L10n.string("Your relay lists don’t need automatic changes right now.")
            } else {
                repairProposal = presentation
                repairProposalAccountRef = ref
            }
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isProposingRepair = false
            Haptics.error()
            repairError = UserFacingError.message(for: error)
            dataSource.present(UserFacingError.toast(title: L10n.string("Couldn’t prepare relay fix"), error: error))
        }
    }

    func dismissRepairProposal() {
        guard !isApplyingRepair else { return }
        repairProposal = nil
        repairProposalAccountRef = nil
        staleProposalNotice = nil
    }

    func triggerApplyConfirmedRepair(using dataSource: any RelaysViewModelDataSource) {
        trackHealthTask { [weak self] in
            guard let self else { return }
            _ = await self.applyConfirmedRepair(using: dataSource)
        }
    }

    /// Applies the currently displayed `.applicable` repair proposal after
    /// explicit user confirmation. Never applies `.manualReview` or `.noChanges`,
    /// and on `StaleRelayRepairProposal` refreshes the proposal and requires
    /// fresh user confirmation rather than retrying blindly.
    @discardableResult
    func applyConfirmedRepair(using dataSource: any RelaysViewModelDataSource) async -> Bool {
        guard !isApplyingRepair,
              let currentPresentation = repairProposal,
              currentPresentation.canApply,
              let ref = dataSource.activeAccountRef,
              repairProposalAccountRef == ref else { return false }
        let epoch = accountEpoch
        isApplyingRepair = true
        repairError = nil
        staleProposalNotice = nil

        do {
            let outcome = try await dataSource.applyRelayRepair(
                accountRef: ref,
                proposal: currentPresentation.proposal
            )
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            isApplyingRepair = false
            health = outcome.health
            dataSource.publishRelayHealth(outcome.health, forAccountRef: ref)
            repairProposal = nil
            repairProposalAccountRef = nil

            let outcomePresentation = RelayRepairApplyOutcomePresentation(outcome: outcome)
            if let reloadedLists = try? await dataSource.loadAccountRelayLists(accountRef: ref),
               matchesAccount(ref, epoch: epoch, using: dataSource) {
                lists = reloadedLists
            }

            switch outcomePresentation.kind {
            case .succeeded:
                repairOutcome = nil
                Haptics.success()
                dataSource.present(.success(outcomePresentation.title, message: outcomePresentation.message))
                return true
            case .partialFailure, .failed:
                repairOutcome = outcomePresentation
                Haptics.error()
                dataSource.present(.error(outcomePresentation.title, message: outcomePresentation.message))
                return false
            }
        } catch let marmotError as MarmotKitError where isStaleProposalError(marmotError) {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            // Never retry `applyRelayRepair` automatically. Refresh the proposal
            // and require fresh user confirmation.
            do {
                let refreshed = try await dataSource.proposeRelayRepair(
                    accountRef: ref,
                    scope: currentPresentation.proposal.scope
                )
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
                isApplyingRepair = false
                let refreshedPresentation = RelayRepairProposalPresentation(proposal: refreshed)
                if refreshedPresentation.isNoChanges {
                    repairProposal = nil
                    repairProposalAccountRef = nil
                    staleProposalNotice = nil
                    repairNotice = L10n.string("Your relay lists don’t need automatic changes right now.")
                } else {
                    repairProposal = refreshedPresentation
                    repairProposalAccountRef = ref
                    staleProposalNotice = UserFacingError.message(for: marmotError)
                }
                if let reloadedLists = try? await dataSource.loadAccountRelayLists(accountRef: ref),
                   matchesAccount(ref, epoch: epoch, using: dataSource) {
                    lists = reloadedLists
                }
                await reloadHealth(using: dataSource)
            } catch {
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
                isApplyingRepair = false
                repairProposal = nil
                repairProposalAccountRef = nil
                repairError = UserFacingError.message(for: error)
                dataSource.present(UserFacingError.toast(title: L10n.string("Relay repair failed"), error: error))
            }
            return false
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return false }
            isApplyingRepair = false
            Haptics.error()
            repairError = UserFacingError.message(for: error)
            dataSource.present(UserFacingError.toast(title: L10n.string("Relay repair failed"), error: error))
            return false
        }
    }

    private func isStaleProposalError(_ error: MarmotKitError) -> Bool {
        if case .StaleRelayRepairProposal = error {
            return true
        }
        return false
    }

    // MARK: - Manual Relay Editing

    func addPending(to target: RelayListTarget = .nip65, using dataSource: any RelaysViewModelDataSource) {
        guard let normalized = RelaySettings.normalizedRelayURL(pendingUrl), canAdd(to: target) else { return }
        trackActionTask { [weak self] in
            guard let self else { return }
            if await self.save(self.relays(for: target) + [normalized], to: target, using: dataSource) {
                self.pendingUrl = ""
            }
        }
    }

    func deleteRelays(
        at indexSet: IndexSet,
        from target: RelayListTarget = .nip65,
        using dataSource: any RelaysViewModelDataSource
    ) {
        let relays = self.relays(for: target)
        let urls = indexSet.compactMap { index in
            relays.indices.contains(index) ? relays[index] : nil
        }
        guard !urls.isEmpty else { return }
        if isSaving {
            queueRelayDeletes(urls, from: target, using: dataSource)
            return
        }
        trackActionTask { [weak self] in
            guard let self else { return }
            _ = await self.deleteRelayURLs(urls, from: target, using: dataSource)
        }
    }

    /// Fire-and-forget UI actions get tracked, weakly-capturing tasks so a
    /// dismissed screen doesn't stay alive issuing relay-save FFI; `deinit`
    /// cancels whatever is still in flight.
    private func trackActionTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        actionTasks[id] = Task { @MainActor [weak self] in
            await operation()
            self?.actionTasks[id] = nil
        }
    }

    private func trackHealthTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        healthTasks[id] = Task { @MainActor [weak self] in
            await operation()
            self?.healthTasks[id] = nil
        }
    }

    @discardableResult
    func save(
        _ relays: [String],
        to target: RelayListTarget = .nip65,
        using dataSource: any RelaysViewModelDataSource
    ) async -> Bool {
        // Serialize saves: an overlapping save would compute its next list from
        // stale `lists`/`currentRelays` and clobber the in-flight write.
        guard actionGate.tryBegin() else { return false }
        guard let accountRef = dataSource.activeAccountRef else {
            actionGate.end()
            await drainDeferredReload(using: dataSource)
            return false
        }
        let locallyNormalized = RelaySettings.normalizedRelayURLs(relays)
        guard !locallyNormalized.isEmpty else {
            actionGate.end()
            await drainDeferredReload(using: dataSource)
            saveError = L10n.string("Keep at least one relay.")
            saveErrorTarget = target
            Haptics.error()
            return false
        }

        saveError = nil
        saveErrorTarget = nil

        do {
            let classifications = try await dataSource.classifyRelayEndpoints(locallyNormalized)
            let normalized = try RelayEndpointPreflight.validatedRelays(
                inputs: locallyNormalized,
                classifications: classifications
            )
            guard !normalized.isEmpty else {
                throw RelayEndpointPreflight.Rejection(policy: nil, endpoint: nil)
            }
            guard dataSource.activeAccountRef == accountRef else {
                requestReloadAfterSave()
                actionGate.end()
                await drainDeferredReload(using: dataSource)
                return false
            }
            let savedLists = try await dataSource.saveAccountRelayLists(
                accountRef: accountRef,
                relays: normalized,
                target: target,
                currentLists: lists
            )
            guard dataSource.activeAccountRef == accountRef else {
                requestReloadAfterSave()
                actionGate.end()
                await drainDeferredReload(using: dataSource)
                return false
            }
            lists = savedLists
            savedAt = Date()
            repairOutcome = nil
            repairNotice = nil
            Haptics.success()
            dataSource.present(.success(L10n.string("Relay lists updated")))
            actionGate.end()
            await reloadHealth(using: dataSource)
            await drainQueuedRelayDeletes(using: dataSource)
            await drainDeferredReload(using: dataSource)
            return true
        } catch {
            if let failure = error as? RelaySettingsSaveFailure,
               let reloadedLists = failure.reloadedLists {
                lists = reloadedLists
            }
            Haptics.error()
            saveError = UserFacingError.message(for: error)
            saveErrorTarget = target
            dataSource.present(UserFacingError.toast(title: L10n.string("Relay update failed"), error: error))
            actionGate.end()
            await drainDeferredReload(using: dataSource)
            return false
        }
    }

    private func queueRelayDeletes(
        _ urls: [String],
        from target: RelayListTarget,
        using dataSource: any RelaysViewModelDataSource,
        expectedRelays: [String]? = nil
    ) {
        guard let accountRef = dataSource.activeAccountRef else { return }
        if let index = queuedRelayDeletes.firstIndex(
            where: {
                $0.target == target && $0.accountRef == accountRef && $0.expectedRelays == expectedRelays
            }
        ) {
            for url in urls where !queuedRelayDeletes[index].urls.contains(url) {
                queuedRelayDeletes[index].urls.append(url)
            }
        } else {
            queuedRelayDeletes.append(
                QueuedRelayDelete(
                    urls: urls,
                    target: target,
                    accountRef: accountRef,
                    expectedRelays: expectedRelays
                )
            )
        }
    }

    @discardableResult
    private func deleteRelayURLs(
        _ urls: [String],
        from target: RelayListTarget,
        using dataSource: any RelaysViewModelDataSource
    ) async -> Bool {
        guard !isSaving else {
            queueRelayDeletes(urls, from: target, using: dataSource)
            return false
        }
        let deleteSet = Set(urls)
        let relays = self.relays(for: target)
        let next = relays.filter { !deleteSet.contains($0) }
        guard next != relays else { return true }
        return await save(next, to: target, using: dataSource)
    }

    private func drainQueuedRelayDeletes(using dataSource: any RelaysViewModelDataSource) async {
        guard !queuedRelayDeletes.isEmpty else { return }
        let deletes = queuedRelayDeletes
        queuedRelayDeletes.removeAll()
        for queuedDelete in deletes {
            let relays = self.relays(for: queuedDelete.target)
            guard queuedDelete.canApply(
                accountRef: dataSource.activeAccountRef,
                relays: relays
            ) else { continue }
            let deleted = await deleteRelayURLs(queuedDelete.urls, from: queuedDelete.target, using: dataSource)
            if !deleted {
                queueRelayDeletes(
                    queuedDelete.urls,
                    from: queuedDelete.target,
                    using: dataSource,
                    expectedRelays: relays
                )
            }
        }
    }
}
