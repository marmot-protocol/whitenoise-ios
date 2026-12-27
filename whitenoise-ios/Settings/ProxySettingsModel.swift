import Foundation
import MarmotKit
import Observation

/// The proxy screen's draft, test and save.
///
/// On a Welcome with no runtime yet, Save keeps the choice in memory and the
/// Welcome exit saves it, so changing it there never needs a restart.
/// Everywhere else Save goes to MDK at once.
@MainActor
@Observable
final class ProxySettingsModel {
    enum LoadState: Equatable {
        case loading
        case loaded
        /// The saved policy couldn't be read; the draft starts from the route
        /// in use, and saving replaces whatever is saved.
        case savedUnreadable
        /// The root was held (the notification extension, or the runtime
        /// starting or stopping); nothing is known to save over.
        case busy
    }

    /// A finished Test Connection, kept with the draft it tested.
    struct CheckResult: Equatable {
        let choice: NetworkChoice
        let outcome: NetworkCheckOutcomeFfi
    }

    private(set) var draft = NetworkChoice.direct
    private(set) var loadState = LoadState.loading
    /// The draft as loaded, to tell whether anything changed.
    private(set) var original = NetworkChoice.direct
    /// The policy this process routes by, or `nil` before any is installed.
    private(set) var live: NetworkStatusFfi?
    /// MDK holds a sealed login for the saved policy. After Erase App Data a
    /// login can belong to the route in use while nothing is saved.
    private(set) var hasStoredLogin = false
    private(set) var isChecking = false
    private(set) var lastCheck: CheckResult?
    private(set) var isSaving = false
    private(set) var saveFailure: NetworkPolicyFailure?
    /// What MDK answered to this screen's last save; `nil` before one, and
    /// for a choice kept for the Welcome exit.
    private(set) var savedResult: NetworkPolicySaveFfi?

    @ObservationIgnored let store: NetworkSettingsStore
    @ObservationIgnored private let target: @MainActor () -> NetworkPolicyTarget
    @ObservationIgnored private let keepsDraftUntilWelcomeExit: Bool

    init(
        store: NetworkSettingsStore,
        keepsDraftUntilWelcomeExit: Bool,
        target: @escaping @MainActor () -> NetworkPolicyTarget
    ) {
        self.store = store
        self.keepsDraftUntilWelcomeExit = keepsDraftUntilWelcomeExit
        self.target = target
    }

    nonisolated deinit {}

    var hasChanges: Bool { !draft.hasSameEffect(as: original) }

    var canSave: Bool {
        guard !isSaving, draft.problem == nil else { return false }
        switch loadState {
        case .loaded: return hasChanges
        case .savedUnreadable: return true
        case .loading, .busy: return false
        }
    }

    /// Off is only the starting point when the saved policy couldn't be read,
    /// which may have been a proxy; saving it then needs a clear yes.
    var savingConnectsDirectlyUnasked: Bool {
        loadState == .savedUnreadable && draft.kind == .direct && !hasChanges
    }

    var canCheck: Bool {
        draft.kind != .direct && draft.problem == nil && !isChecking
    }

    /// The test result, while the draft is still the one tested.
    var currentCheck: NetworkCheckOutcomeFfi? {
        guard let lastCheck, lastCheck.choice.hasSameEffect(as: draft) else { return nil }
        return lastCheck.outcome
    }

    /// Whether this process keeps its route until White Noise reopens, either
    /// because a save already said so or because saving this draft would.
    /// A login MDK sealed can't be compared, so a draft with one says nothing
    /// until the save answers.
    var routeInUseDiffers: Bool {
        if store.restartPending, !hasChanges { return true }
        guard let live else { return false }
        let inUse = NetworkChoice(status: live)
        if inUse.kind != draft.kind { return true }
        guard draft.kind != .direct else { return false }
        if !NetworkChoice.sameEndpoint(inUse.endpoint, draft.endpoint) { return true }
        return live.authenticated != draft.usesLogin
    }

    func load() async {
        live = await store.live()
        if keepsDraftUntilWelcomeExit {
            // Nothing is saved before the Welcome exit; an in-app erase
            // removed anything saved earlier.
            setLoaded(store.welcomeDraft ?? NetworkChoice(status: live), state: .loaded, storedLogin: false)
            return
        }
        switch await store.saved(on: target()) {
        case .success(let saved):
            setLoaded(NetworkChoice(status: saved ?? live), state: .loaded, storedLogin: saved?.authenticated ?? false)
        case .failure(.busy):
            setLoaded(NetworkChoice(status: live), state: .busy, storedLogin: false)
        case .failure:
            setLoaded(NetworkChoice(status: live), state: .savedUnreadable, storedLogin: false)
        }
    }

    private func setLoaded(_ choice: NetworkChoice, state: LoadState, storedLogin: Bool) {
        draft = choice
        original = choice
        hasStoredLogin = storedLogin
        loadState = state
    }

    func setKind(_ kind: NetworkChoice.Kind) {
        if kind == .direct { forgetTypedLogin() }
        draft.kind = kind
    }

    func setEndpoint(_ endpoint: String) {
        draft.endpoint = endpoint
    }

    /// Turning the login off drops what was typed, so nothing secret stays
    /// behind a hidden field.
    func setUsesLogin(_ usesLogin: Bool) {
        if !usesLogin { forgetTypedLogin() }
        draft.usesLogin = usesLogin
    }

    func setUsername(_ username: String) {
        draft.username = username
    }

    func setPassword(_ password: String) {
        draft.password = password
    }

    /// Runs Test Connection and returns its outcome, or `nil` when the draft
    /// can't be tested.
    func check() async -> NetworkCheckOutcomeFfi? {
        guard canCheck else { return nil }
        let tested = draft
        isChecking = true
        let outcome = await store.check(tested)
        isChecking = false
        lastCheck = CheckResult(choice: tested, outcome: outcome)
        return outcome
    }

    /// Drops the typed username and password once the screen is done with
    /// them.
    func forgetTypedLogin() {
        draft.username = ""
        draft.password = ""
    }

    /// Saves the draft; `true` when it is saved, or kept for the Welcome exit.
    func save() async -> Bool {
        guard canSave else { return false }
        saveFailure = nil
        if keepsDraftUntilWelcomeExit {
            store.keepForWelcomeExit(draft)
            original = draft
            return true
        }
        isSaving = true
        let submitted = draft
        let result = await store.save(submitted, on: target())
        isSaving = false
        switch result {
        case .success(let saved):
            // The saved choice, even if the draft changed while MDK answered.
            original = submitted
            loadState = .loaded
            savedResult = saved
            return true
        case .failure(let failure):
            saveFailure = failure
            return false
        }
    }
}
