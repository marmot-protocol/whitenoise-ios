import Foundation
import ObjectiveC
import UserNotifications
import MarmotKit
@testable import whitenoise_ios

extension RuntimeLaunchGate {
    /// Opens at launch whatever the App Group root holds, so tests build their
    /// runtime through `runtimeClientFactory` as before.
    nonisolated static let opensAtLaunch = RuntimeLaunchGate { true }

    /// Reads a test's own root, as `production` reads the App Group root.
    nonisolated static func reading(rootPath: String) -> RuntimeLaunchGate {
        RuntimeLaunchGate { holdsData(contentsOf: URL(fileURLWithPath: rootPath, isDirectory: true)) }
    }
}

extension NetworkPolicyCalls {
    /// Saves nothing and reports nothing saved, as on an empty root, so no
    /// test reaches MDK's process-wide network policy by default.
    nonisolated static let inert = NetworkPolicyCalls(
        savedOnRoot: { _ in nil },
        savedOnClient: { _ in nil },
        saveOnRoot: { _, _ in .installed },
        saveOnClient: { _, _ in .installed },
        live: { nil },
        check: { _ in .off }
    )
}

extension NetworkSettingsStore {
    @MainActor
    static func test(calls: NetworkPolicyCalls = .inert) -> NetworkSettingsStore {
        NetworkSettingsStore(calls: calls, backgroundAssertion: { _ in {} })
    }
}

extension AppState {
    /// Test instance with isolated host state. Unless a test passes its own:
    /// - account and preference defaults share one uniquely named suite, and
    ///   erasure recovery gets a second one;
    /// - conversation and sign-up drafts live in temporary directories;
    /// - notifications go through `AppNotifications.test()` instead of `.shared`;
    /// - attachment policy uses one fresh bridge across runtime rebuilds;
    /// - launch always opens a runtime (`RuntimeLaunchGate.opensAtLaunch`)
    ///   rather than reading the App Group root to decide;
    /// - network-policy calls are `NetworkPolicyCalls.inert`.
    /// The suites and directories are removed when the state is released.
    ///
    /// Not isolated:
    /// - authorization, category and scheduling calls still go to the system
    ///   `UNUserNotificationCenter` unless a test injects handlers;
    /// - without a `client`, `bootstrap()` builds its runtime through
    ///   `runtimeClientFactory`, which defaults to
    ///   `AppContainerConfig.productionMarmotRoot()`;
    /// - `eraseAppData` still clears `UserDefaults.standard`, the app group
    ///   suite and the process-wide media/link stores;
    /// - runtime retries use the production backoff. Pass
    ///   `runtimeRetrySleeper: AppStateTestResources.immediateRetry` only
    ///   when the test does not exercise ownership contention or
    ///   background/resume timing.
    @MainActor
    static func test(
        client: MarmotClient? = nil,
        notifications: AppNotifications? = nil,
        attachmentPolicyBridge: AttachmentPolicyBridge = AttachmentPolicyBridge(),
        conversationDraftStore: ConversationDraftStore? = nil,
        signUpDraftStore: SignUpDraftStore? = nil,
        accountDefaults: UserDefaults? = nil,
        erasureDefaults: UserDefaults? = nil,
        preferenceDefaults: UserDefaults? = nil,
        suspendedRuntimeTelemetryBuildConfig: TelemetryBuildConfig = TelemetryBuildConfig.current(),
        runtimeClientFactory: @escaping RuntimeLifecycle.RuntimeClientFactory = RuntimeLifecycle.defaultRuntimeClientFactory,
        runtimeStarter: @escaping RuntimeLifecycle.RuntimeStarter = RuntimeLifecycle.defaultRuntimeStarter,
        runtimeCloser: @escaping RuntimeLifecycle.RuntimeCloser = RuntimeLifecycle.defaultRuntimeCloser,
        runtimeRetrySleeper: @escaping RuntimeLifecycle.RetrySleeper = { delay in try await Task.sleep(for: delay) },
        runtimeConstructionRetryPolicy: RuntimeConstructionRetryPolicy = .foreground,
        mutationDrainSleeper: @escaping RuntimeLifecycle.RetrySleeper = { delay in try await Task.sleep(for: delay) },
        notificationCatchUpCalls: NotificationCatchUpCalls = .live,
        notificationMentionNameRead: NotificationMentionNameRead = .live,
        hostPerformanceRecorder: @escaping RuntimeLifecycle.HostPerformanceRecorder =
            RuntimeLifecycle.recordHostPerformanceOnClient,
        moderationReportingAvailability: @escaping @MainActor (MarmotClient?) -> Bool = AppState.moderationReportingAvailable(on:),
        retentionSweepSleep: @escaping MessageRetentionSweeper.Sleep = MessageRetentionSweeper.taskSleep,
        mediaCachesDirectory: URL? = nil,
        readMediaRemovals: @escaping MessageRetentionSweeper.ReadMediaRemovals = MessageRetentionSweeper.liveMediaRemovals,
        accountRefreshReads: AccountRefreshReads = .live,
        nativePushRestoreOperations: NativePushRestoreOperations = .live,
        runtimeLaunchGate: RuntimeLaunchGate = .opensAtLaunch,
        networkSettings: NetworkSettingsStore? = nil
    ) -> AppState {
        let resources = AppStateTestResources()
        let isolatedDefaults = accountDefaults ?? resources.makeDefaults("AppStateTest")
        let state = AppState(
            client: client,
            notifications: notifications ?? AppNotifications.test(),
            attachmentPolicyBridge: attachmentPolicyBridge,
            conversationDraftStore: conversationDraftStore ?? ConversationDraftStore(
                legacyFileURL: resources.makeDirectory("ConversationDraftTests")
                    .appendingPathComponent("conversation-drafts.json", isDirectory: false)
            ),
            signUpDraftStore: signUpDraftStore ?? SignUpDraftStore(
                directory: resources.makeDirectory("SignUpDraftTests")
            ),
            accountDefaults: isolatedDefaults,
            erasureDefaults: erasureDefaults ?? resources.makeDefaults("AppStateTestErasure"),
            preferenceDefaults: preferenceDefaults ?? isolatedDefaults,
            suspendedRuntimeTelemetryBuildConfig: suspendedRuntimeTelemetryBuildConfig,
            runtimeClientFactory: runtimeClientFactory,
            runtimeStarter: runtimeStarter,
            runtimeCloser: runtimeCloser,
            runtimeRetrySleeper: runtimeRetrySleeper,
            runtimeConstructionRetryPolicy: runtimeConstructionRetryPolicy,
            mutationDrainSleeper: mutationDrainSleeper,
            notificationCatchUpCalls: notificationCatchUpCalls,
            notificationMentionNameRead: notificationMentionNameRead,
            hostPerformanceRecorder: hostPerformanceRecorder,
            moderationReportingAvailability: moderationReportingAvailability,
            retentionSweeper: MessageRetentionSweeper(
                sleep: retentionSweepSleep, cachesDirectory: mediaCachesDirectory, readMediaRemovals: readMediaRemovals),
            accountRefreshReads: accountRefreshReads,
            nativePushRestoreOperations: nativePushRestoreOperations,
            runtimeLaunchGate: runtimeLaunchGate,
            networkSettings: networkSettings ?? .test()
        )
        objc_setAssociatedObject(state, &AppStateTestResources.key, resources, .OBJC_ASSOCIATION_RETAIN)
        return state
    }
}

extension AppNotifications {
    /// Notifications that never wait for SpringBoard to set the app badge or
    /// list notifications. `AppState` awaits those calls during suspension and
    /// sign-out, and a freshly booted simulator can take minutes to answer.
    @MainActor
    static func test(
        requestAuthorizationHandler: (() async throws -> Bool)? = nil,
        authorizationStatusProvider: (() async -> UNAuthorizationStatus)? = nil,
        remoteNotificationRegistrar: (() -> Void)? = nil,
        applicationBadgeCountSetter: @escaping (Int) async throws -> Void = { _ in },
        pendingNotificationDescriptorsProvider: @escaping () async -> [DeliveredNotificationDescriptor] = { [] },
        deliveredNotificationDescriptorsProvider: @escaping () async -> [DeliveredNotificationDescriptor] = { [] },
        pendingNotificationRequestsRemover: (@Sendable ([String]) -> Void)? = nil,
        deliveredNotificationIdentifiersRemover: (@Sendable ([String]) -> Void)? = nil,
        notificationRequestScheduler: ((UNNotificationRequest) async throws -> Void)? = nil,
        notificationClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        actionClock: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) -> AppNotifications {
        AppNotifications(
            requestAuthorizationHandler: requestAuthorizationHandler,
            authorizationStatusProvider: authorizationStatusProvider,
            remoteNotificationRegistrar: remoteNotificationRegistrar,
            applicationBadgeCountSetter: applicationBadgeCountSetter,
            pendingNotificationDescriptorsProvider: pendingNotificationDescriptorsProvider,
            deliveredNotificationDescriptorsProvider: deliveredNotificationDescriptorsProvider,
            pendingNotificationRequestsRemover: pendingNotificationRequestsRemover,
            deliveredNotificationIdentifiersRemover: deliveredNotificationIdentifiersRemover,
            notificationRequestScheduler: notificationRequestScheduler,
            notificationClock: notificationClock,
            actionClock: actionClock
        )
    }
}

/// Owns the isolated defaults suites and directories of one `AppState.test()`
/// instance and removes them when that instance is deallocated.
final class AppStateTestResources {
    nonisolated(unsafe) static var key: UInt8 = 0

    /// Opt-in retry sleeper that skips the backoff delay.
    static let immediateRetry: RuntimeLifecycle.RetrySleeper = { _ in
        try Task.checkCancellation()
        await Task.yield()
    }

    private var suiteNames: [String] = []
    private var directories: [URL] = []

    func makeDefaults(_ prefix: String) -> UserDefaults {
        let name = "\(prefix).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else {
            preconditionFailure("Cannot open test defaults suite \(name)")
        }
        suiteNames.append(name)
        return defaults
    }

    func makeDirectory(_ prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        directories.append(url)
        return url
    }

    deinit {
        for name in suiteNames {
            UserDefaults().removePersistentDomain(forName: name)
        }
        for url in directories {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
