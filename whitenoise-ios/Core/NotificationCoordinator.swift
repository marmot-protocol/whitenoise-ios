import Foundation
import Observation
import OSLog
import MarmotKit

struct NativePushDisableCoordinator {
    let setNativePushEnabled: (Bool) async throws -> NotificationSettingsFfi
    let clearPushRegistration: () async throws -> Void
    let restorePushRegistration: () async -> Void

    func disable() async throws -> NotificationSettingsFfi {
        let disabledSettings = try await setNativePushEnabled(false)
        do {
            try await clearPushRegistration()
            return disabledSettings
        } catch {
            if (try? await setNativePushEnabled(true)) != nil {
                await restorePushRegistration()
            }
            throw error
        }
    }
}

struct NativePushEnableCoordinator {
    let setNativePushEnabled: (Bool) async throws -> NotificationSettingsFfi
    let syncPushRegistration: () async throws -> Void

    func enable() async throws -> NotificationSettingsFfi {
        let enabledSettings = try await setNativePushEnabled(true)
        do {
            try await syncPushRegistration()
            return enabledSettings
        } catch NotificationSettingsActionError.missingApnsToken {
            // APNS token delivery is asynchronous; the app delegate will retry
            // registration as soon as iOS provides the token.
            return enabledSettings
        } catch {
            _ = try? await setNativePushEnabled(false)
            throw error
        }
    }
}

nonisolated enum NativePushRegistrationErrorDisposition {
    case stopSync
    case recordFailure

    static func disposition(for error: Error) -> Self {
        if error is CancellationError { return .stopSync }
        if let settingsError = error as? NotificationSettingsActionError,
           case .missingApnsToken = settingsError {
            return .stopSync
        }
        return .recordFailure
    }
}

nonisolated enum NativePushRelayHintPolicy {
    static func relayHint(
        from config: NativePushServerConfig,
        seedRelays: [String] = AppContainerConfig.seedRelays,
        defaultRelayHint: String = AppContainerConfig.pushNotificationRelayHint
    ) -> String {
        let allowedRelayHints = Set(seedRelays.compactMap(RelayURL.normalized))
        if let relayHint = config.relayHint,
           allowedRelayHints.contains(relayHint) {
            return relayHint
        }
        return RelayURL.normalized(defaultRelayHint) ?? defaultRelayHint
    }
}

nonisolated enum NotificationPresentationRuntimeGate {
    static func canPresent(
        isTaskCancelled: Bool,
        canUseLiveRuntime: Bool,
        isSigningOut: Bool
    ) -> Bool {
        !isTaskCancelled && canUseLiveRuntime && !isSigningOut
    }
}

nonisolated struct NotificationArchivedKeysCache {
    private struct Entry {
        let keys: Set<String>
        let readAt: ContinuousClock.Instant
    }

    private var entries: [String: Entry] = [:]

    mutating func keys(
        for accountRef: String,
        now: ContinuousClock.Instant,
        lifetime: Duration
    ) -> Set<String>? {
        guard let entry = entries[accountRef], now - entry.readAt < lifetime else {
            entries.removeValue(forKey: accountRef)
            return nil
        }
        return entry.keys
    }

    mutating func store(
        _ keys: Set<String>,
        for accountRef: String,
        readAt: ContinuousClock.Instant,
        lifetime: Duration
    ) {
        entries = entries.filter { readAt - $0.value.readAt < lifetime }
        entries[accountRef] = Entry(keys: keys, readAt: readAt)
    }
}

nonisolated enum SettingsReadRuntimeGate {
    static func canRead(
        isTaskCancelled: Bool,
        isAppSceneActive: Bool,
        runtimeSuspendedForBackground: Bool,
        isRuntimeSuspending: Bool,
        hasRuntimeClient: Bool
    ) -> Bool {
        !isTaskCancelled
            && isAppSceneActive
            && !runtimeSuspendedForBackground
            && !isRuntimeSuspending
            && hasRuntimeClient
    }
}

/// Decision point for whether `scheduleNativePushRegistrationIfEnabled()` may
/// spawn a fresh registration sync. Pure so the guard — including the
/// sign-out window (#320) — is observable in tests without reaching into
/// MainActor-private state. A token-driven reschedule must be suppressed while
/// the scene is inactive, the runtime is suspended/suspending, or a sign-out is
/// tearing down the departing account.
nonisolated enum NativePushRegistrationScheduleGate {
    static func canSchedule(
        isAppSceneActive: Bool,
        runtimeSuspendedForBackground: Bool,
        isRuntimeSuspending: Bool,
        isSigningOut: Bool
    ) -> Bool {
        isAppSceneActive
            && !runtimeSuspendedForBackground
            && !isRuntimeSuspending
            && !isSigningOut
    }
}

@MainActor
protocol NotificationCoordinatorHost: AnyObject {
    var phase: AppState.Phase { get }
    var activeAccountRef: String? { get }
    var accounts: [AccountSummaryFfi] { get }
    var client: MarmotClient? { get }
    var notifications: AppNotifications { get }
    var isAppSceneActive: Bool { get }
    var canUseLiveRuntime: Bool { get }
    var runtimeSuspendedForBackground: Bool { get }
    var isRuntimeSuspendingForNotificationCoordinator: Bool { get }
    var isSigningOutForNotificationCoordinator: Bool { get }
    var visibleChat: VisibleChatRoute? { get }

    func currentMarmotClient() throws -> MarmotClient
    func configureNotifications()
    func present(_ toast: Toast)
    func restorePendingNativePush() async
    /// If it was turned away because the app is inactive, the next return to
    /// the app makes up for it.
    func foregroundWorkWasTurnedAway()
}

/// The Marmot calls behind the coordinator's best-effort catch-ups.
nonisolated struct NotificationCatchUpCalls: Sendable {
    var catchUpAccounts: @MainActor (NotificationCoordinatorHost) async throws -> Void
    var notifyConnectivityRestored: @MainActor (NotificationCoordinatorHost) async throws -> Void

    static let live = NotificationCatchUpCalls(
        catchUpAccounts: { host in try await host.currentMarmotClient().catchUpAccounts() },
        notifyConnectivityRestored: { host in try await host.currentMarmotClient().notifyConnectivityRestored() }
    )
}

/// Names the accounts a foreground notification's preview mentions, from MDK's
/// local identity cache. Nothing is read when the preview mode hides text.
nonisolated struct NotificationMentionNameRead: Sendable {
    var read: @MainActor (MarmotClient, NotificationUpdateFfi) async -> [String: String]

    static let live = NotificationMentionNameRead { client, update in
        let accountIdHexes = LocalNotificationProjection.mentionLookupAccountIdHexes(
            in: [update],
            previewMode: NotificationPreviewStore.mode()
        )
        guard !accountIdHexes.isEmpty else { return [:] }
        return await client.profileProjections(
            for: accountIdHexes.map { ProfileProjectionRequest(accountIdHex: $0, localAccountLabel: nil) }
        ).compactMapValues(\.knownDisplayName)
    }
}

/// Confirms a previously deleted conversation still exists in MDK before
/// presenting a notification update, so updates buffered before local deletion
/// cannot resurrect alerts while a genuinely recreated chat still notifies.
nonisolated struct NotificationConversationExistenceRead: Sendable {
    var exists: @MainActor (MarmotClient, NotificationUpdateFfi) async -> Bool

    static let live = NotificationConversationExistenceRead { client, update in
        guard let rows = try? await client.chatList(
            accountRef: update.accountRef,
            includeArchived: true
        ) else { return false }
        return rows.contains { $0.groupIdHex.caseInsensitiveCompare(update.groupIdHex) == .orderedSame }
    }
}

@MainActor
@Observable
final class NotificationCoordinator {
    @ObservationIgnored private let catchUpCalls: NotificationCatchUpCalls
    @ObservationIgnored private let mentionNameRead: NotificationMentionNameRead
    @ObservationIgnored private let conversationExistenceRead: NotificationConversationExistenceRead
    @ObservationIgnored private let notificationDriver = NotificationDriver()
    @ObservationIgnored private var nativePushRegistrationTask: Task<Void, Never>?
    @ObservationIgnored private var connectivityCatchUpTask: Task<Void, Never>?
    private var connectivityCatchUpTaskID = UUID()
    private var connectivityRestoredPending = false
    private(set) var isForegroundCatchUpRunning = false
    private var notificationSubscriptionFailureToastPresented = false
    private var nativePushRegistrationFailureToastPresented = false
    init(
        catchUpCalls: NotificationCatchUpCalls = .live,
        mentionNameRead: NotificationMentionNameRead = .live,
        conversationExistenceRead: NotificationConversationExistenceRead = .live
    ) {
        self.catchUpCalls = catchUpCalls
        self.mentionNameRead = mentionNameRead
        self.conversationExistenceRead = conversationExistenceRead
    }

    private static let notificationSubscriptionInitialRetryDelayNanoseconds: UInt64 = 1_000_000_000
    private static let notificationSubscriptionMaximumRetryDelayNanoseconds: UInt64 = 60_000_000_000
    private static let pushRegistrationLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "push-registration"
    )
    private static let foregroundCatchUpLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "foreground-resume"
    )

    var notificationSubscriptionActive: Bool { notificationDriver.isRunning }

    // Task cancellation needs no actor hop; avoid the older runtime's isolated-deinit crash.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {
        nativePushRegistrationTask?.cancel()
        connectivityCatchUpTask?.cancel()
    }

    func startReadyForegroundMaintenance(
        host: NotificationCoordinatorHost,
        scheduleNativePushRegistration: Bool = true
    ) {
        host.configureNotifications()
        startNotificationSubscription(host: host)
        if scheduleNativePushRegistration {
            scheduleNativePushRegistrationIfEnabled(host: host)
        }
    }

    func startNotificationSubscription(host: NotificationCoordinatorHost) {
        guard let client = host.client else { return }
        let marmot = client.marmot
        let runner = NotificationSubscriptionRunner(
            initialRetryDelayNanoseconds: Self.notificationSubscriptionInitialRetryDelayNanoseconds,
            maximumRetryDelayNanoseconds: Self.notificationSubscriptionMaximumRetryDelayNanoseconds,
            subscribe: {
                let subscription = try await marmot.subscribeNotifications()
                return SubscriptionDriver.notifications(subscription)
            },
            present: { [weak self, weak host] update in
                guard let self, let host else { return }
                await self.presentRuntimeNotificationUpdate(update, host: host)
            },
            reportError: { [weak self, weak host] error in
                guard let self, let host else { return }
                await MainActor.run {
                    self.reportNotificationSubscriptionError(error, host: host)
                }
            }
        )
        notificationDriver.start(runner: runner)
    }

    /// Every read happens before the last eligibility check, so nothing that
    /// changes during a read (scene, runtime, sign-out, visible chat) is missed.
    func presentRuntimeNotificationUpdate(
        _ update: NotificationUpdateFfi,
        host: NotificationCoordinatorHost
    ) async {
        guard canPresentRuntimeNotificationUpdate(host: host) else { return }
        let cleanupGeneration = await MainActor.run {
            host.notifications.conversationCleanupGeneration(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef,
                groupIdHex: update.groupIdHex
            )
        }
        if cleanupGeneration > 0 {
            let exists = await conversationExistsForPresentation(update: update, host: host)
            guard exists else { return }
        }
        let localNotificationsEnabled = await localNotificationsEnabledForPresentation(
            accountRef: update.accountRef,
            host: host
        )
        let isArchived = await chatIsArchivedForPresentation(update: update, host: host)
        let knownNames = await mentionedNamesForPresentation(update: update, host: host)
        guard canPresentRuntimeNotificationUpdate(host: host) else { return }
        let shouldPresent = await MainActor.run {
            guard self.canPresentRuntimeNotificationUpdate(host: host) else { return false }
            // Read at the decision point so a mode change during the
            // off-main settings read can't present against a stale value.
            let notifyMode = ChatMuteStore.notifyMode(
                accountIdHex: update.accountIdHex,
                groupIdHex: update.groupIdHex
            )
            let mentionsBreakThroughMute = MutedChatMentionsStore.mentionsBreakThroughMute()
            self.noteNotificationSubscriptionDelivery()
            return self.shouldPresentLocalNotification(
                update,
                localNotificationsEnabled: localNotificationsEnabled,
                isArchived: isArchived,
                notifyMode: notifyMode,
                mentionsBreakThroughMute: mentionsBreakThroughMute,
                host: host
            )
        }
        guard shouldPresent else { return }
        guard canPresentRuntimeNotificationUpdate(host: host) else { return }
        await host.notifications.present(
            update: update,
            knownNames: knownNames,
            expectedConversationCleanupGeneration: cleanupGeneration
        )
    }

    @discardableResult
    func stopNotificationSubscription() -> Task<Void, Never>? {
        notificationDriver.stop()
    }

    func reportNotificationSubscriptionError(_ error: Error, host: NotificationCoordinatorHost) {
        guard !notificationSubscriptionFailureToastPresented else { return }
        notificationSubscriptionFailureToastPresented = true
        host.present(
            .error(
                L10n.string("Notifications unavailable"),
                message: L10n.string("We'll keep trying in the background.")
            )
        )
    }

    func noteNotificationSubscriptionDelivery() {
        notificationSubscriptionFailureToastPresented = false
    }

    private func shouldPresentLocalNotification(
        _ update: NotificationUpdateFfi,
        localNotificationsEnabled: Bool,
        isArchived: Bool,
        notifyMode: ChatNotifyMode,
        mentionsBreakThroughMute: Bool,
        host: NotificationCoordinatorHost
    ) -> Bool {
        LocalNotificationSuppressionPolicy.shouldPresent(
            localNotificationsEnabled: localNotificationsEnabled,
            isArchived: isArchived,
            notifyMode: notifyMode,
            isMention: update.isMention,
            mentionsBreakThroughMute: mentionsBreakThroughMute,
            appSceneActive: host.isAppSceneActive,
            updateAccountRef: update.accountRef,
            updateGroupIdHex: update.groupIdHex,
            visibleChat: host.visibleChat
        )
    }

    private func canPresentRuntimeNotificationUpdate(host: NotificationCoordinatorHost) -> Bool {
        NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: Task.isCancelled,
            canUseLiveRuntime: host.canUseLiveRuntime,
            isSigningOut: host.isSigningOutForNotificationCoordinator
        )
    }

    private var archivedKeysCache = NotificationArchivedKeysCache()
    /// Long enough to cover a foreground catch-up burst draining buffered
    /// updates back-to-back, short enough that archiving a chat takes effect
    /// on the next real message. Archiving from this device also cancels its
    /// own presentations, so staleness only delays suppression, never data.
    static let archivedKeysCacheLifetime: Duration = .seconds(2)

    static func archivedKeys(from rows: [ChatListRowFfi]) -> Set<String> {
        Set(rows.filter(\.archived).map(\.groupIdHex))
    }

    /// Archived chats keep their history but shed notification attention;
    /// a failed read fails open (presents). The full projection is read once
    /// per burst, not once per update — a catch-up drain delivers many
    /// updates back-to-back and each read is O(all chats).
    private func chatIsArchivedForPresentation(
        update: NotificationUpdateFfi,
        host: NotificationCoordinatorHost
    ) async -> Bool {
        guard !Task.isCancelled,
              host.canUseLiveRuntime,
              let client = host.client
        else { return false }
        let now = ContinuousClock.now
        if let keys = archivedKeysCache.keys(
            for: update.accountRef,
            now: now,
            lifetime: Self.archivedKeysCacheLifetime
        ) {
            return keys.contains(update.groupIdHex)
        }
        guard let rows = try? await client.chatList(
            accountRef: update.accountRef,
            includeArchived: true
        ) else { return false }
        let keys = Self.archivedKeys(from: rows)
        archivedKeysCache.store(
            keys,
            for: update.accountRef,
            readAt: ContinuousClock.now,
            lifetime: Self.archivedKeysCacheLifetime
        )
        return keys.contains(update.groupIdHex)
    }

    private func localNotificationsEnabledForPresentation(
        accountRef: String,
        host: NotificationCoordinatorHost
    ) async -> Bool {
        guard !Task.isCancelled,
              host.canUseLiveRuntime,
              let client = host.client
        else { return true }
        return await client.localNotificationsEnabledForPresentation(accountRef: accountRef)
    }

    private func mentionedNamesForPresentation(
        update: NotificationUpdateFfi,
        host: NotificationCoordinatorHost
    ) async -> [String: String] {
        guard !Task.isCancelled,
              host.canUseLiveRuntime,
              let client = host.client
        else { return [:] }
        return await mentionNameRead.read(client, update)
    }

    private func conversationExistsForPresentation(
        update: NotificationUpdateFfi,
        host: NotificationCoordinatorHost
    ) async -> Bool {
        guard !Task.isCancelled,
              host.canUseLiveRuntime,
              let client = host.client
        else { return false }
        return await conversationExistenceRead.exists(client, update)
    }

    func notificationSettings(
        for accountRef: String,
        host: NotificationCoordinatorHost
    ) async -> NotificationSettingsFfi? {
        guard let client = foregroundSettingsReadClient(host: host) else { return nil }
        return try? await client.notificationSettings(accountRef: accountRef)
    }

    func pushRegistration(
        for accountRef: String,
        host: NotificationCoordinatorHost
    ) async -> PushRegistrationFfi? {
        guard let client = foregroundSettingsReadClient(host: host) else { return nil }
        return try? await client.pushRegistration(accountRef: accountRef)
    }

    /// Returns the already-live foreground runtime for settings reads, or nil
    /// while the app is inactive/suspending/suspended. Settings reload tasks can
    /// resume during the background transition; using this helper avoids the
    /// rebuilding `marmot` / `runtimeClient()` accessors so they cannot re-open
    /// the App Group SQLite store after suspension deliberately released it.
    private func foregroundSettingsReadClient(host: NotificationCoordinatorHost) -> MarmotClient? {
        let liveClient = host.client
        guard SettingsReadRuntimeGate.canRead(
            isTaskCancelled: Task.isCancelled,
            isAppSceneActive: host.isAppSceneActive,
            runtimeSuspendedForBackground: host.runtimeSuspendedForBackground,
            isRuntimeSuspending: host.isRuntimeSuspendingForNotificationCoordinator,
            hasRuntimeClient: liveClient != nil
        ), let liveClient
        else { return nil }
        return liveClient
    }

    @discardableResult
    func setLocalNotificationsEnabled(
        _ enabled: Bool,
        accountRef: String? = nil,
        host: NotificationCoordinatorHost
    ) async throws -> NotificationSettingsFfi {
        guard let accountRef = accountRef ?? host.activeAccountRef else {
            throw NotificationSettingsActionError.noActiveAccount
        }
        if enabled {
            let granted = try await host.notifications.requestAuthorization()
            guard granted else { throw NotificationSettingsActionError.permissionDenied }
        }
        let client = try host.currentMarmotClient()
        return try await client.setLocalNotificationsEnabled(accountRef: accountRef, enabled: enabled)
    }

    @discardableResult
    func setNativePushEnabled(
        _ enabled: Bool,
        accountRef: String? = nil,
        host: NotificationCoordinatorHost
    ) async throws -> NotificationSettingsFfi {
        Self.tracePushToggle(enabled ? "enable.begin" : "disable.begin")
        guard let accountRef = accountRef ?? host.activeAccountRef else {
            throw NotificationSettingsActionError.noActiveAccount
        }

        if enabled {
            guard NativePushServerConfig.current() != nil else {
                throw NotificationSettingsActionError.nativePushNotConfigured
            }
            Self.tracePushToggle("authorization.begin")
            let granted = try await host.notifications.requestAuthorizationAndRegister()
            Self.tracePushToggle(granted ? "authorization.granted" : "authorization.denied")
            guard granted else { throw NotificationSettingsActionError.permissionDenied }
            return try await enableNativePush(accountRef: accountRef, host: host)
        } else {
            Self.tracePushToggle("disable.drain.begin")
            await cancelNativePushRegistrationTask()
            Self.tracePushToggle("disable.drain.end")
            return try await disableNativePush(accountRef: accountRef, host: host)
        }
    }

    private func enableNativePush(
        accountRef: String,
        host: NotificationCoordinatorHost
    ) async throws -> NotificationSettingsFfi {
        // Mirror the disable path: a background registration sync already in
        // flight must finish (or be cancelled) before this enable issues its
        // own upsert, or two concurrent upsertPushRegistration calls race.
        Self.tracePushToggle("enable.drain.begin")
        await cancelNativePushRegistrationTask()
        Self.tracePushToggle("enable.drain.end")
        let client = try host.currentMarmotClient()
        Self.tracePushToggle("enable.runtime.available")
        let marmot = client.marmot
        let coordinator = NativePushEnableCoordinator(
            setNativePushEnabled: { enabled in
                Self.tracePushToggle(enabled ? "enable.preference.on.begin" : "enable.rollback.off.begin")
                let settings = try await marmot.setNativePushEnabled(accountRef: accountRef, enabled: enabled)
                Self.tracePushToggle(enabled ? "enable.preference.on.end" : "enable.rollback.off.end")
                return settings
            },
            // This callback is awaited locally, not stored on either owner.
            // Keep both alive across the preference write and registration.
            syncPushRegistration: { [self, host] in
                Self.tracePushToggle("enable.registration.begin")
                _ = try await self.syncNativePushRegistration(accountRef: accountRef, host: host)
                Self.tracePushToggle("enable.registration.end")
            }
        )
        return try await coordinator.enable()
    }

    private func disableNativePush(
        accountRef: String,
        host: NotificationCoordinatorHost
    ) async throws -> NotificationSettingsFfi {
        let client = try host.currentMarmotClient()
        let marmot = client.marmot
        let coordinator = NativePushDisableCoordinator(
            setNativePushEnabled: { enabled in
                Self.tracePushToggle(enabled ? "disable.rollback.on.begin" : "disable.preference.off.begin")
                let settings = try await marmot.setNativePushEnabled(accountRef: accountRef, enabled: enabled)
                Self.tracePushToggle(enabled ? "disable.rollback.on.end" : "disable.preference.off.end")
                return settings
            },
            clearPushRegistration: {
                Self.tracePushToggle("disable.registration.clear.begin")
                _ = try await marmot.clearPushRegistration(accountRef: accountRef)
                Self.tracePushToggle("disable.registration.clear.end")
            },
            // Awaited locally via the tracked foreground registration task so
            // sign-out and suspension can still cancel and drain the restore.
            restorePushRegistration: { [self, host] in
                await self.restoreNativePushRegistration(host: host)
            }
        )
        return try await coordinator.disable()
    }

    func restoreNativePushRegistration(host: NotificationCoordinatorHost) async {
        Self.tracePushToggle("disable.rollback.registration.begin")
        await scheduleNativePushRegistrationIfEnabled(host: host)?.value
        Self.tracePushToggle("disable.rollback.registration.end")
    }

    private static func tracePushToggle(_ stage: String) {
        #if DEBUG
        pushRegistrationLog.notice("Push toggle: \(stage, privacy: .public), cancelled=\(Task.isCancelled)")
        #endif
    }

    /// Applies first-time notification defaults for a newly activated profile.
    /// Returns `true` once the authorization outcome has been persisted so
    /// callers clear any pending-defaults retry intent only after completion.
    /// Does not roll `nativePushEnabled` back on registration sync errors; the
    /// normal foreground push sync retries and surfaces attention state instead.
    @discardableResult
    func enableNotificationsByDefault(
        for accountRef: String,
        host: NotificationCoordinatorHost
    ) async -> Bool {
        do {
            await cancelNativePushRegistrationTask()
            try Task.checkCancellation()
            let granted = try await host.notifications.requestAuthorization()
            try Task.checkCancellation()
            let client = try host.currentMarmotClient()
            guard granted else {
                _ = try await client.setLocalNotificationsEnabled(accountRef: accountRef, enabled: false)
                return true
            }

            _ = try await client.setLocalNotificationsEnabled(accountRef: accountRef, enabled: true)
            try Task.checkCancellation()

            guard NativePushServerConfig.current() != nil else { return true }
            host.notifications.registerForRemoteNotifications()
            _ = try await client.marmot.setNativePushEnabled(accountRef: accountRef, enabled: true)
            return true
        } catch {
            // Notification defaults are best-effort: account activation should
            // still succeed if iOS permission or preference persistence fails.
            return false
        }
    }

    @discardableResult
    func syncNativePushRegistration(
        accountRef: String,
        host: NotificationCoordinatorHost
    ) async throws -> PushRegistrationFfi {
        guard let config = NativePushServerConfig.current() else {
            throw NotificationSettingsActionError.nativePushNotConfigured
        }
        guard let tokenHex = host.notifications.apnsTokenHex, !tokenHex.isEmpty else {
            throw NotificationSettingsActionError.missingApnsToken
        }
        let client = try host.currentMarmotClient()
        // TODO(marmotkit-next-rc): Review push-v2 key items arriving in the next MarmotKit RC;
        // MarmotDeployment.whiteNoise() currently carries both push servers' push-v2 KEM keys.
        return try await client.marmot.upsertPushRegistration(
            accountRef: accountRef,
            platform: .apns,
            rawToken: tokenHex,
            serverPubkeyHex: config.serverPubkeyHex,
            relayHint: NativePushRelayHintPolicy.relayHint(from: config)
        ).registration
    }

    func syncNativePushRegistrationIfEnabled(host: NotificationCoordinatorHost) async {
        guard host.isAppSceneActive,
              !host.runtimeSuspendedForBackground,
              !host.isRuntimeSuspendingForNotificationCoordinator,
              !Task.isCancelled
        else { return }

        // An account exit interrupted by suspension leaves push off for a
        // profile that stayed; turn it back on before choosing accounts.
        await host.restorePendingNativePush()
        guard !Task.isCancelled else { return }
        let accountRefs = await nativePushEnabledAccountRefs(host: host)
        guard !Task.isCancelled,
              !accountRefs.isEmpty,
              NativePushServerConfig.current() != nil
        else { return }

        if NativePushRegistrationPolicy.shouldRequestRemoteToken(
            accountRefs: accountRefs,
            currentToken: host.notifications.apnsTokenHex,
            hasRegistrationError: host.notifications.lastRegistrationError != nil
        ) {
            await host.notifications.registerForRemoteNotificationsIfAuthorized()
        }

        guard host.notifications.apnsTokenHex?.isEmpty == false else { return }

        var lastError: Error?
        for accountRef in accountRefs {
            guard host.isAppSceneActive,
                  !host.runtimeSuspendedForBackground,
                  !host.isRuntimeSuspendingForNotificationCoordinator,
                  !Task.isCancelled
            else { return }

            do {
                _ = try await syncNativePushRegistration(accountRef: accountRef, host: host)
            } catch {
                switch NativePushRegistrationErrorDisposition.disposition(for: error) {
                case .stopSync:
                    return
                case .recordFailure:
                    lastError = error
                }
            }
        }

        if let lastError {
            Self.pushRegistrationLog.warning(
                "Native push registration sync failed: \(String(describing: lastError), privacy: .private)"
            )
            guard !nativePushRegistrationFailureToastPresented else { return }
            nativePushRegistrationFailureToastPresented = true
            host.present(.error(
                L10n.string("Push registration failed"),
                message: L10n.string("We'll keep trying in the background.")
            ))
        } else {
            nativePushRegistrationFailureToastPresented = false
        }
    }

    @discardableResult
    func scheduleNativePushRegistrationIfEnabled(host: NotificationCoordinatorHost) -> Task<Void, Never>? {
        guard NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: host.isAppSceneActive,
            runtimeSuspendedForBackground: host.runtimeSuspendedForBackground,
            isRuntimeSuspending: host.isRuntimeSuspendingForNotificationCoordinator,
            isSigningOut: host.isSigningOutForNotificationCoordinator
        ) else {
            host.foregroundWorkWasTurnedAway()
            return nil
        }
        let previousTask = nativePushRegistrationTask
        previousTask?.cancel()
        let task = Task { [weak self, weak host] in
            // Drain the prior (now-cancelled) registration task before starting
            // a fresh sync so overlapping per-account upsertPushRegistration FFI
            // writes cannot run concurrently. The per-account loop only checks
            // Task.isCancelled *between* accounts, so without this await a
            // reschedule (e.g. on token arrival) could issue two concurrent
            // upsertPushRegistration calls. Mirrors cancelNativePushRegistrationTask().
            await previousTask?.value
            guard let self, let host else { return }
            await self.syncNativePushRegistrationIfEnabled(host: host)
            // A replaced task was cancelled first, so this one is the current one.
            if !Task.isCancelled { self.nativePushRegistrationTask = nil }
        }
        nativePushRegistrationTask = task
        return task
    }

    /// Returns whether a registration was still under way.
    @discardableResult
    func cancelNativePushRegistrationTaskWithoutAwaiting() -> Bool {
        nativePushRegistrationTask?.cancel()
        return nativePushRegistrationTask != nil
    }

    func cancelNativePushRegistrationTask() async {
        while let task = nativePushRegistrationTask {
            task.cancel()
            await task.value
            if nativePushRegistrationTask == task {
                nativePushRegistrationTask = nil
            }
        }
    }

    func catchUpAfterForegroundActivation(host: NotificationCoordinatorHost) async {
        guard ForegroundNotificationSyncPolicy.shouldCatchUp(
            appPhase: host.phase,
            isCatchUpRunning: isForegroundCatchUpRunning,
            isAppSceneActive: host.isAppSceneActive,
            runtimeSuspendedForBackground: host.runtimeSuspendedForBackground,
            isRuntimeSuspending: host.isRuntimeSuspendingForNotificationCoordinator
        ) else {
            host.foregroundWorkWasTurnedAway()
            return
        }

        isForegroundCatchUpRunning = true
        defer { isForegroundCatchUpRunning = false }
        let startedAt = ContinuousClock.now
        var outcome = "cancelled"
        defer {
            let elapsed = startedAt.duration(to: ContinuousClock.now).components
            let elapsedMilliseconds = Double(elapsed.seconds) * 1_000
                + Double(elapsed.attoseconds) / 1_000_000_000_000_000
            Self.foregroundCatchUpLog.info(
                "catch_up outcome=\(outcome, privacy: .public) duration_ms=\(elapsedMilliseconds, format: .fixed(precision: 0), privacy: .public)"
            )
        }

        guard !Task.isCancelled else { return }

        do {
            try await catchUpCalls.catchUpAccounts(host)
            try Task.checkCancellation()
            outcome = "succeeded"
        } catch is CancellationError {
            outcome = "cancelled"
        } catch {
            outcome = "failed"
            // Foreground catch-up is a best-effort safety net. The live
            // subscription and NSE path continue to handle notification flow.
        }
    }

    func scheduleConnectivityCatchUp(
        host: NotificationCoordinatorHost,
        connectivityRestored: Bool = false
    ) {
        connectivityRestoredPending = connectivityRestoredPending || connectivityRestored
        if connectivityRestored {
            scheduleNativePushRegistrationIfEnabled(host: host)
        }
        guard connectivityCatchUpTask == nil else { return }
        let id = UUID()
        connectivityCatchUpTaskID = id
        connectivityCatchUpTask = Task { [weak self, weak host] in
            guard let self else { return }
            defer { self.clearCompletedConnectivityCatchUp(id: id) }
            guard let host else { return }
            repeat {
                guard self.connectivityCatchUpTaskID == id else { return }
                let shouldWakeDurableRetries = self.connectivityRestoredPending
                self.connectivityRestoredPending = false
                if shouldWakeDurableRetries {
                    await self.notifyConnectivityRestored(host: host)
                }
                await self.catchUpAfterForegroundActivation(host: host)
            } while self.connectivityCatchUpTaskID == id && self.connectivityRestoredPending
        }
    }

    private func notifyConnectivityRestored(host: NotificationCoordinatorHost) async {
        do {
            try await catchUpCalls.notifyConnectivityRestored(host)
        } catch {
            // Best effort. The following catch-up and MDK's durable retry
            // scheduler remain available if the runtime changed underneath us.
        }
    }

    func cancelConnectivityCatchUpWithoutAwaiting() -> Task<Void, Never>? {
        let task = connectivityCatchUpTask
        connectivityCatchUpTask = nil
        connectivityCatchUpTaskID = UUID()
        connectivityRestoredPending = false
        task?.cancel()
        return task
    }

    private func clearCompletedConnectivityCatchUp(id: UUID) {
        guard connectivityCatchUpTaskID == id else { return }
        connectivityCatchUpTask = nil
    }

    static func nativePushEnabledAccountRefs(
        accountRefs: [String],
        runtimeClient: () throws -> MarmotClient
    ) async -> [String] {
        do {
            let client = try runtimeClient()
            return await client.nativePushEnabledAccountRefs(accountRefs: accountRefs)
        } catch {
            // Native push sync is best-effort; skip this pass and retry on the
            // next foreground/token event once runtime rebuild succeeds.
            return []
        }
    }

    private func nativePushEnabledAccountRefs(host: NotificationCoordinatorHost) async -> [String] {
        guard let client = foregroundSettingsReadClient(host: host) else { return [] }
        return await client.nativePushEnabledAccountRefs(accountRefs: host.accounts.map(\.label))
    }
}
