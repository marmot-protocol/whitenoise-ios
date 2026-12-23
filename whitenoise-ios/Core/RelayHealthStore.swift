import Foundation
import MarmotKit
import Observation

/// Active account's relay health projection on `AppState`.
///
/// MDK owns persisted reachability observations, NIP-11 cache, and warning
/// dismissals. This store mirrors the active account's `AccountRelayHealthFfi`
/// so `ChatsListView` can surface Critical-only banners, `SettingsView` can
/// show a subtle relay status indicator, and `RelaysView` refreshes live when
/// `MarmotEventFfi.relayHealthChanged` arrives.
@MainActor @Observable
final class RelayHealthStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var health: AccountRelayHealthFfi?
    /// Increments only when `refresh(using:)` reads updated health from MDK
    /// (for example on `MarmotEventFfi.relayHealthChanged`), never from local
    /// `apply(...)` calls made by `RelaysViewModel`, so `RelaysView` can
    /// observe external updates without triggering a refresh loop.
    private(set) var externalChangeRevision = 0
    @ObservationIgnored private var accountRef: String?
    @ObservationIgnored private var runtimeGeneration: Int?
    @ObservationIgnored private var readTicket = UUID()

    /// Highest severity among active (non-dismissed) warnings for the active account.
    var activeHighestSeverity: RelayWarningSeverityFfi? {
        health?.activeHighestSeverity
    }

    /// Compact banner model for `ChatsListView`, non-nil ONLY when
    /// `activeHighestSeverity == .critical`.
    var criticalBanner: RelayHealthCriticalBannerPresentation? {
        RelayHealthPresentation.criticalBanner(for: health)
    }

    func refresh(using appState: AppState) async {
        guard appState.canUseLiveRuntime,
              let account = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            clear()
            return
        }
        if accountRef != account || runtimeGeneration != appState.runtimeGeneration {
            clear()
            accountRef = account
            runtimeGeneration = appState.runtimeGeneration
        }
        let ticket = UUID()
        readTicket = ticket
        guard let next = try? await client.accountRelayHealth(accountRef: account),
              readTicket == ticket,
              matches(appState) else { return }
        if health != next {
            health = next
        }
        externalChangeRevision &+= 1
    }

    /// Synchronizes an authoritative `AccountRelayHealthFfi` already fetched by
    /// `RelaysViewModel` (e.g. after a check, dismissal, restore, or repair) so
    /// the Chats banner and Settings row update without an extra FFI round-trip
    /// or re-triggering `RelaysView`'s external-change observer.
    func apply(
        _ next: AccountRelayHealthFfi,
        forAccountRef ref: String,
        using appState: AppState
    ) {
        guard appState.canUseLiveRuntime,
              appState.activeAccountRef == ref else { return }
        accountRef = ref
        runtimeGeneration = appState.runtimeGeneration
        readTicket = UUID()
        if health != next {
            health = next
        }
    }

    func clear() {
        let hadHealth = health != nil
        if hadHealth {
            health = nil
            externalChangeRevision &+= 1
        }
        accountRef = nil
        runtimeGeneration = nil
        readTicket = UUID()
    }

    private func matches(_ appState: AppState) -> Bool {
        appState.canUseLiveRuntime
            && appState.activeAccountRef == accountRef
            && appState.runtimeGeneration == runtimeGeneration
    }
}
