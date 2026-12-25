import SwiftUI
import MarmotKit

@MainActor
protocol RelaysViewModelDataSource: AnyObject {
    var activeAccountRef: String? { get }
    /// Single authoritative relay health snapshot for the active account
    /// (owned by `AppState.relayHealth` in production).
    var relayHealthSnapshot: AccountRelayHealthFfi? { get }

    func loadAccountRelayLists(accountRef: String) async throws -> AccountRelayListsFfi
    func classifyRelayEndpoints(_ endpoints: [String]) async throws -> [RelayEndpointClassificationFfi]
    func saveAccountRelayLists(
        accountRef: String,
        relays: [String],
        target: RelayListTarget,
        currentLists: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi
    func refreshRelayHealth(accountRef: String) async
    func commitRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef accountRef: String)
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
    func present(_ toast: Toast)
    /// Shows a notice after the ones before it, instead of replacing them.
    func enqueue(_ toast: Toast, accountRef: String)
}

extension AppState: RelaysViewModelDataSource {
    func enqueue(_ toast: Toast, accountRef: String) {
        // Signing out discards a profile's queued notices by its public key.
        let account = accounts.first { $0.label == accountRef || $0.accountIdHex == accountRef }
        toastState.enqueue(toast, accountID: account?.accountIdHex ?? accountRef)
    }

    var relayHealthSnapshot: AccountRelayHealthFfi? {
        relayHealth.health
    }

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

    func refreshRelayHealth(accountRef: String) async {
        guard activeAccountRef == accountRef else { return }
        await relayHealth.refresh(using: self)
    }

    func commitRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef accountRef: String) {
        relayHealth.apply(health, forAccountRef: accountRef, using: self)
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

    struct NoRelayLeft: LocalizedError {
        var errorDescription: String? { L10n.string("Keep at least one relay.") }
    }

    /// The relays to save for an edited list. One that MDK stopped allowing
    /// after it was added is left out, so it can't block every later edit. One
    /// that is being added is refused.
    static func validatedRelays(
        inputs: [String],
        classifications: [RelayEndpointClassificationFfi],
        alreadyListed: Set<String>
    ) throws -> (relays: [String], leftOut: [String]) {
        guard classifications.count == inputs.count else {
            throw Rejection(policy: nil, endpoint: nil)
        }

        var seen = Set<String>()
        var relays: [String] = []
        var leftOut: [String] = []
        for (input, classification) in zip(inputs, classifications) {
            guard classification.endpoint == input else {
                throw Rejection(policy: nil, endpoint: nil)
            }
            guard classification.policy == .allowed else {
                guard alreadyListed.contains(input) else {
                    throw Rejection(policy: classification.policy, endpoint: input)
                }
                leftOut.append(input)
                continue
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
        return (relays, leftOut)
    }
}

/// Screen store for `RelaysView`. Holds relay-editing and repair-sheet UI state
/// while `AppState.relayHealth` (`RelayHealthStore`) remains the single source
/// of truth for `AccountRelayHealthFfi` snapshots.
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
    var pendingUrl = ""
    @ObservationIgnored private var actionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var healthTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var checkObserveTask: Task<Void, Never>?
    @ObservationIgnored private var isObservingRunningCheck = false
    @ObservationIgnored private var listReadTicket = UUID()
    @ObservationIgnored private var boundAccountRef: String?
    @ObservationIgnored private var accountEpoch = 0
    @ObservationIgnored private let checkObservePollInterval: Duration
    @ObservationIgnored private let checkObserveMaxPolls: Int

    init(
        checkObservePollInterval: Duration = .seconds(2),
        checkObserveMaxPolls: Int = 15
    ) {
        self.checkObservePollInterval = checkObservePollInterval
        self.checkObserveMaxPolls = checkObserveMaxPolls
    }

    deinit {
        for task in actionTasks.values { task.cancel() }
        for task in healthTasks.values { task.cancel() }
        checkObserveTask?.cancel()
    }

    var saveError: String?
    /// The list whose save produced `saveError`, so the error shows in its section.
    var saveErrorTarget: RelayListTarget?
    var savedAt: Date?
    var loadError: String?
    /// Sticky staleness flag set when MDK notifies of an external relay change
    /// (`relayHealthChanged`); blocks manual edits and clears only once an
    /// authoritative list read succeeds.
    var listsStale = false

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
    @ObservationIgnored private var externalChangePending = false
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

    var canCheckRelays: Bool {
        lists != nil && !isCheckingRelays && !isApplyingRepair
    }

    var canSuggestFix: Bool {
        lists != nil && !listsStale && !isSaving && !isProposingRepair && !isApplyingRepair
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
              !listsStale,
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
        checkObserveTask?.cancel()
        checkObserveTask = nil
        isObservingRunningCheck = false
        listReadTicket = UUID()
        listsStale = false
        externalChangePending = false
        queuedRelayDeletes.removeAll()
        lists = nil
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

    /// Clears a transient "relay check already running" status notice once
    /// health shows no active checking rows.
    func reconcileCheckStatus(with health: AccountRelayHealthFfi?) {
        guard let health, !health.rows.contains(where: \.checking) else { return }
        if isObservingRunningCheck {
            checkStatusMessage = nil
        }
        isObservingRunningCheck = false
        checkObserveTask?.cancel()
        checkObserveTask = nil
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
        await reloadLists(using: dataSource)
    }

    private func deferOrReloadLists(using dataSource: any RelaysViewModelDataSource) async {
        if actionGate.isRunning {
            requestReloadAfterSave()
        } else {
            await reloadLists(using: dataSource)
        }
    }

    private func canApplyReload(
        startedAt ticket: Int,
        readTicket: UUID,
        accountRef: String?,
        epoch: Int,
        using dataSource: any RelaysViewModelDataSource
    ) -> Bool {
        actionGate.canApplyReload(startedAt: ticket)
            && listReadTicket == readTicket
            && accountEpoch == epoch
            && dataSource.activeAccountRef == accountRef
    }

    /// Loads both relay lists and the shared health store (screen entry / pull-to-refresh).
    func reload(using dataSource: any RelaysViewModelDataSource) async {
        await reloadLists(using: dataSource)
        let accountRef = dataSource.activeAccountRef
        guard let ref = accountRef else { return }
        let epoch = accountEpoch
        await dataSource.refreshRelayHealth(accountRef: ref)
        guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
        if dataSource.relayHealthSnapshot?.rows.contains(where: \.checking) == true {
            startObservingRunningCheck(accountRef: ref, epoch: epoch, using: dataSource)
        } else {
            reconcileCheckStatus(with: dataSource.relayHealthSnapshot)
        }
    }

    /// Marks the currently displayed lists stale before starting an external
    /// `relayHealthChanged` refresh, preventing manual edits from publishing
    /// pre-event lists while the read is in flight or after a failed read.
    func handleExternalListChange(using dataSource: any RelaysViewModelDataSource) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard accountRef != nil else { return }
        listsStale = true
        externalChangePending = true
        await reloadLists(using: dataSource)
    }

    /// Reloads only `AccountRelayListsFfi` through `actionGate` with a
    /// latest-request ticket so overlapping reads never regress newer lists.
    /// Sticky `listsStale` clears only when an authoritative read succeeds, and
    /// persists across any superseding read.
    func reloadLists(using dataSource: any RelaysViewModelDataSource) async {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        let epoch = accountEpoch
        guard let reloadTicket = actionGate.reloadTicket() else {
            requestReloadAfterSave()
            return
        }
        guard let ref = accountRef else {
            lists = nil
            loadError = nil
            listsStale = false
            externalChangePending = false
            return
        }
        externalChangePending = false
        let readTicket = UUID()
        listReadTicket = readTicket
        do {
            let loadedLists = try await dataSource.loadAccountRelayLists(accountRef: ref)
            guard listReadTicket == readTicket else { return }
            guard canApplyReload(
                startedAt: reloadTicket,
                readTicket: readTicket,
                accountRef: accountRef,
                epoch: epoch,
                using: dataSource
            ) else {
                await deferOrReloadLists(using: dataSource)
                return
            }
            lists = loadedLists
            loadError = nil
            listsStale = false
        } catch {
            guard listReadTicket == readTicket else { return }
            guard canApplyReload(
                startedAt: reloadTicket,
                readTicket: readTicket,
                accountRef: accountRef,
                epoch: epoch,
                using: dataSource
            ) else {
                await deferOrReloadLists(using: dataSource)
                return
            }
            if listsStale || lists == nil {
                lists = nil
                queuedRelayDeletes.removeAll()
                loadError = UserFacingError.message(for: error)
            }
        }
    }

    // MARK: - Explicit Check Relays

    func triggerCheckRelays(using dataSource: any RelaysViewModelDataSource) {
        trackHealthTask(using: dataSource) { [weak self] in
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
        isObservingRunningCheck = false
        checkObserveTask?.cancel()
        checkObserveTask = nil

        do {
            let updatedHealth = try await dataSource.checkAccountRelays(accountRef: ref)
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isCheckingRelays = false
            checkStatusMessage = nil
            dataSource.commitRelayHealth(updatedHealth, forAccountRef: ref)
            Haptics.success()
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            isCheckingRelays = false
            if let marmotError = error as? MarmotKitError, case .RelayCheckRunning = marmotError {
                checkStatusMessage = UserFacingError.message(for: error)
                isObservingRunningCheck = true
                await dataSource.refreshRelayHealth(accountRef: ref)
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
                if dataSource.relayHealthSnapshot?.rows.contains(where: \.checking) == true {
                    startObservingRunningCheck(accountRef: ref, epoch: epoch, using: dataSource)
                } else {
                    isObservingRunningCheck = false
                    checkStatusMessage = nil
                }
                return
            }
            Haptics.error()
            checkStatusMessage = UserFacingError.message(for: error)
            dataSource.present(UserFacingError.toast(title: L10n.string("Relay check failed"), error: error))
        }
    }

    /// Bounded, cancellable follow-up refresh while observing an already-running
    /// MDK relay check (`RelayCheckRunning`), since MDK omits `RelayHealthChanged`
    /// if the check finishes without changing health outcomes.
    private func startObservingRunningCheck(
        accountRef ref: String,
        epoch: Int,
        using dataSource: any RelaysViewModelDataSource
    ) {
        checkObserveTask?.cancel()
        let interval = checkObservePollInterval
        let maxPolls = checkObserveMaxPolls
        checkObserveTask = Task { @MainActor [weak self, weak dataSource] in
            for _ in 0..<maxPolls {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled,
                      let self,
                      let dataSource,
                      self.matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
                await dataSource.refreshRelayHealth(accountRef: ref)
                guard !Task.isCancelled,
                      self.matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
                if dataSource.relayHealthSnapshot?.rows.contains(where: \.checking) != true {
                    if self.isObservingRunningCheck {
                        self.checkStatusMessage = nil
                    }
                    self.isObservingRunningCheck = false
                    self.checkObserveTask = nil
                    return
                }
            }
            if let self, self.accountEpoch == epoch {
                if self.isObservingRunningCheck {
                    self.checkStatusMessage = nil
                }
                self.isObservingRunningCheck = false
                self.checkObserveTask = nil
            }
        }
    }

    // MARK: - Warning Dismissal & Restore

    func triggerDismissWarning(
        _ warning: RelayHealthPresentation.WarningItem,
        using dataSource: any RelaysViewModelDataSource
    ) {
        trackHealthTask(using: dataSource) { [weak self] in
            guard let self else { return }
            _ = await self.dismissWarning(warning, using: dataSource)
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
            dataSource.commitRelayHealth(updatedHealth, forAccountRef: ref)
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
        trackHealthTask(using: dataSource) { [weak self] in
            guard let self else { return }
            _ = await self.clearDismissedWarnings(using: dataSource)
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
            dataSource.commitRelayHealth(updatedHealth, forAccountRef: ref)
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
        trackHealthTask(using: dataSource) { [weak self] in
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
        trackHealthTask(using: dataSource) { [weak self] in
            guard let self else { return }
            _ = await self.applyConfirmedRepair(using: dataSource)
        }
    }

    /// Applies the currently displayed `.applicable` repair proposal after
    /// explicit user confirmation, serialized with manual saves through
    /// `actionGate`. Never applies `.manualReview` or `.noChanges`, keeps
    /// editing disabled until authoritative lists reload after publication, and
    /// on `StaleRelayRepairProposal` refreshes the proposal for fresh consent.
    @discardableResult
    func applyConfirmedRepair(using dataSource: any RelaysViewModelDataSource) async -> Bool {
        guard !isApplyingRepair,
              let currentPresentation = repairProposal,
              currentPresentation.canApply,
              let ref = dataSource.activeAccountRef,
              repairProposalAccountRef == ref,
              actionGate.tryBegin() else { return false }

        let epoch = accountEpoch
        isApplyingRepair = true
        repairError = nil
        staleProposalNotice = nil

        func finishGate() async {
            actionGate.end()
            await drainDeferredReload(using: dataSource)
        }

        do {
            let outcome = try await dataSource.applyRelayRepair(
                accountRef: ref,
                proposal: currentPresentation.proposal
            )
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                await finishGate()
                return false
            }

            dataSource.commitRelayHealth(outcome.health, forAccountRef: ref)
            let outcomePresentation = RelayRepairApplyOutcomePresentation(outcome: outcome)
            let publishedAnyList = outcome.inboxPublished || outcome.nip65Published

            do {
                let reloadedLists = try await dataSource.loadAccountRelayLists(accountRef: ref)
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
                lists = reloadedLists
                loadError = nil
                listsStale = externalChangePending
            } catch {
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
                if publishedAnyList {
                    // Never leave pre-repair lists editable after a confirmed
                    // publish when the authoritative reload failed.
                    lists = nil
                    listsStale = true
                    loadError = UserFacingError.message(for: error)
                }
            }

            isApplyingRepair = false
            repairProposal = nil
            repairProposalAccountRef = nil
            queuedRelayDeletes.removeAll()

            switch outcomePresentation.kind {
            case .succeeded:
                repairOutcome = nil
                Haptics.success()
                dataSource.present(.success(outcomePresentation.title, message: outcomePresentation.message))
                await finishGate()
                return true
            case .partialFailure, .failed:
                repairOutcome = outcomePresentation
                Haptics.error()
                dataSource.present(.error(outcomePresentation.title, message: outcomePresentation.message))
                await finishGate()
                return false
            }
        } catch let marmotError as MarmotKitError where isStaleProposalError(marmotError) {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                await finishGate()
                return false
            }
            // MDK confirmed cached relay lists or health changed underneath us.
            // Mark lists stale immediately so manual edits stay blocked until
            // an authoritative reload succeeds, even if re-proposing fails.
            listsStale = true
            // Never retry `applyRelayRepair` automatically. Refresh the proposal
            // and require fresh user confirmation.
            do {
                let refreshed = try await dataSource.proposeRelayRepair(
                    accountRef: ref,
                    scope: currentPresentation.proposal.scope
                )
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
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
            } catch {
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
                repairProposal = nil
                repairProposalAccountRef = nil
                repairError = UserFacingError.message(for: error)
                dataSource.present(UserFacingError.toast(title: L10n.string("Relay repair failed"), error: error))
            }

            do {
                let reloadedLists = try await dataSource.loadAccountRelayLists(accountRef: ref)
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
                lists = reloadedLists
                loadError = nil
                listsStale = externalChangePending
            } catch {
                guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                    await finishGate()
                    return false
                }
                lists = nil
                listsStale = true
                loadError = UserFacingError.message(for: error)
            }

            isApplyingRepair = false
            queuedRelayDeletes.removeAll()
            await dataSource.refreshRelayHealth(accountRef: ref)
            await finishGate()
            return false
        } catch {
            guard matchesAccount(ref, epoch: epoch, using: dataSource) else {
                await finishGate()
                return false
            }
            isApplyingRepair = false
            Haptics.error()
            repairError = UserFacingError.message(for: error)
            dataSource.present(UserFacingError.toast(title: L10n.string("Relay repair failed"), error: error))
            await finishGate()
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
        trackActionTask(using: dataSource) { [weak self] in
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
        guard !listsStale else { return }
        let relays = self.relays(for: target)
        let urls = indexSet.compactMap { index in
            relays.indices.contains(index) ? relays[index] : nil
        }
        guard !urls.isEmpty else { return }
        if isSaving {
            queueRelayDeletes(urls, from: target, using: dataSource)
            return
        }
        trackActionTask(using: dataSource) { [weak self] in
            guard let self else { return }
            _ = await self.deleteRelayURLs(urls, from: target, using: dataSource)
        }
    }

    /// Fire-and-forget UI actions get tracked, weakly-capturing tasks bound
    /// synchronously to the tapped account and epoch so an account switch or
    /// screen dismissal before the task starts cannot run against another account.
    private func trackActionTask(
        using dataSource: any RelaysViewModelDataSource,
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard let ref = accountRef else { return }
        let epoch = accountEpoch
        let id = UUID()
        actionTasks[id] = Task { @MainActor [weak self] in
            defer { self?.actionTasks[id] = nil }
            guard !Task.isCancelled,
                  let self,
                  self.matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            await operation()
        }
    }

    private func trackHealthTask(
        using dataSource: any RelaysViewModelDataSource,
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let accountRef = dataSource.activeAccountRef
        resetForAccountChangeIfNeeded(to: accountRef)
        guard let ref = accountRef else { return }
        let epoch = accountEpoch
        let id = UUID()
        healthTasks[id] = Task { @MainActor [weak self] in
            defer { self?.healthTasks[id] = nil }
            guard !Task.isCancelled,
                  let self,
                  self.matchesAccount(ref, epoch: epoch, using: dataSource) else { return }
            await operation()
        }
    }

    @discardableResult
    func save(
        _ relays: [String],
        to target: RelayListTarget = .nip65,
        using dataSource: any RelaysViewModelDataSource
    ) async -> Bool {
        // Never publish edits computed from lists marked stale by an external
        // change until an authoritative reload succeeds.
        guard !listsStale else { return false }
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
        let alreadyListed = Set(self.relays(for: target))

        do {
            let classifications = try await dataSource.classifyRelayEndpoints(locallyNormalized)
            guard dataSource.activeAccountRef == accountRef, !listsStale else {
                requestReloadAfterSave()
                actionGate.end()
                await drainDeferredReload(using: dataSource)
                return false
            }
            let (normalized, leftOut) = try RelayEndpointPreflight.validatedRelays(
                inputs: locallyNormalized,
                classifications: classifications,
                alreadyListed: alreadyListed
            )
            guard !normalized.isEmpty else { throw RelayEndpointPreflight.NoRelayLeft() }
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
            if leftOut.isEmpty {
                dataSource.present(.success(L10n.string("Relay lists updated")))
            } else {
                // The result of a delete queued behind this save must not replace it.
                dataSource.enqueue(.warning(L10n.string("Relay lists updated"), message: L10n.formatted(
                    "Unusable relays also removed: %@",
                    leftOut.map(RelaySettings.editableRelayDisplay).joined(separator: ", ")
                )), accountRef: accountRef)
            }
            // Safety net for accounts without a running worker (which don't emit RelayHealthChanged).
            // Keep actionGate held through the health refresh so any RelayHealthChanged
            // arriving during this await queues behind the gate rather than starting an
            // independent reload before queued deletes drain.
            await dataSource.refreshRelayHealth(accountRef: accountRef)
            actionGate.end()
            await drainDeferredReload(using: dataSource)
            await drainQueuedRelayDeletes(using: dataSource)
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
