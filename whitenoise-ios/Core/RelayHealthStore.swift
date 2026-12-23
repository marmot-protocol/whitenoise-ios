import Foundation
import MarmotKit
import Observation

/// Single source of truth for the active account's relay health projection on
/// `AppState`.
///
/// MDK owns persisted reachability observations, NIP-11 cache, and warning
/// dismissals. This store serializes snapshots with a monotonic commit counter
/// so an older in-flight read can never overwrite a newer check, dismissal,
/// restore, or repair result.
@MainActor @Observable
final class RelayHealthStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var health: AccountRelayHealthFfi?
    /// Increments ONLY when MDK emits `MarmotEventFfi.relayHealthChanged` for
    /// the active account, so `RelaysView` reloads its editable relay lists
    /// (e.g. after remote edits from another device) without a feedback loop.
    private(set) var relayHealthChangedRevision = 0
    @ObservationIgnored private var accountRef: String?
    @ObservationIgnored private var runtimeGeneration: Int?
    @ObservationIgnored private var readTicket = UUID()
    /// Monotonic counter incremented on every authoritative mutation commit
    /// (`apply`) or account/runtime reset, preventing older reads from
    /// regressing newer state.
    @ObservationIgnored private var commitGeneration = 0

    /// Highest severity among active (non-dismissed) warnings for the active account.
    var activeHighestSeverity: RelayWarningSeverityFfi? {
        health?.activeHighestSeverity
    }

    /// Compact banner model for `ChatsListView`, non-nil ONLY when
    /// `activeHighestSeverity == .critical`.
    var criticalBanner: RelayHealthCriticalBannerPresentation? {
        RelayHealthPresentation.criticalBanner(for: health)
    }

    func handleRelayHealthChangedEvent(using appState: AppState) async {
        guard appState.canUseLiveRuntime, appState.activeAccountRef != nil else { return }
        relayHealthChangedRevision &+= 1
        await refresh(using: appState)
    }

    func refresh(using appState: AppState) async {
        guard appState.canUseLiveRuntime,
              let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            clear()
            return
        }
        let generation = appState.runtimeGeneration
        await refresh(
            accountRef: account,
            runtimeGeneration: generation,
            isStillCurrent: { [weak appState] in
                guard let appState else { return false }
                return appState.canUseLiveRuntime
                    && appState.activeAccountRef == account
                    && appState.runtimeGeneration == generation
            },
            fetch: { try await client.accountRelayHealth(accountRef: account) }
        )
    }

    /// Core ordered refresh used by both live `AppState` and unit tests.
    /// Discards the fetched snapshot if a newer read, authoritative `apply`,
    /// account switch, or runtime reset occurred while `fetch` was suspended.
    func refresh(
        accountRef account: String,
        runtimeGeneration generation: Int,
        isStillCurrent: () -> Bool = { true },
        fetch: () async throws -> AccountRelayHealthFfi
    ) async {
        if accountRef != account || runtimeGeneration != generation {
            clear()
            accountRef = account
            runtimeGeneration = generation
        }
        let ticket = UUID()
        readTicket = ticket
        let startGeneration = commitGeneration

        guard let next = try? await fetch(),
              readTicket == ticket,
              commitGeneration == startGeneration,
              accountRef == account,
              runtimeGeneration == generation,
              isStillCurrent() else { return }
        if health != next {
            health = next
        }
    }

    /// Commits an authoritative `AccountRelayHealthFfi` returned directly by a
    /// check, dismissal, restore, or repair mutation. Invalidates any older
    /// in-flight `refresh` read so stale reads cannot regress the UI.
    func apply(
        _ next: AccountRelayHealthFfi,
        forAccountRef ref: String,
        using appState: AppState
    ) {
        guard appState.canUseLiveRuntime,
              appState.activeAccountRef == ref else { return }
        apply(next, forAccountRef: ref, runtimeGeneration: appState.runtimeGeneration)
    }

    func apply(
        _ next: AccountRelayHealthFfi,
        forAccountRef ref: String,
        runtimeGeneration generation: Int
    ) {
        accountRef = ref
        runtimeGeneration = generation
        commitGeneration &+= 1
        readTicket = UUID()
        if health != next {
            health = next
        }
    }

    func clear() {
        if health != nil {
            health = nil
        }
        accountRef = nil
        runtimeGeneration = nil
        commitGeneration &+= 1
        readTicket = UUID()
    }
}
