import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct AppStateGateTests {
    @Test func toastSleepDurationIsClampedBeforeNanosecondConversion() {
        #expect(ToastState.sleepNanoseconds(forDuration: -1) == 0)
        #expect(ToastState.sleepNanoseconds(forDuration: .nan) == 0)
        #expect(ToastState.sleepNanoseconds(forDuration: .infinity) == UInt64.max)
        #expect(ToastState.sleepNanoseconds(forDuration: 1.25) == 1_250_000_000)
        #expect(ToastState.sleepNanoseconds(
            forDuration: TimeInterval(UInt64.max) / 1_000_000_000
        ) == UInt64.max)
        #expect(ToastState.sleepNanoseconds(forDuration: .greatestFiniteMagnitude) == UInt64.max)
    }

    @Test func notificationPresentationRuntimeGateRequiresLiveRuntime() {
        #expect(NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: false,
            hasRuntimeClient: true
        ))
        #expect(!NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: false,
            hasRuntimeClient: true
        ))
        #expect(!NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: false,
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false,
            isSigningOut: false,
            hasRuntimeClient: true
        ))
        #expect(!NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true,
            isSigningOut: false,
            hasRuntimeClient: true
        ))
        #expect(!NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: true,
            hasRuntimeClient: true
        ))
        #expect(!NotificationPresentationRuntimeGate.canPresent(
            isTaskCancelled: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: false,
            hasRuntimeClient: false
        ))
    }

    /// The mention-name read awaits before presenting; the eligibility check
    /// must run after it, so background suspension during the read presents nothing.
    @Test(.marmotRuntimeConcurrencyLimit)
    func foregroundNotificationIsRecheckedAfterTheMentionNameRead() async throws {
        try await withTestClient { client in
            var scheduled: [UNNotificationRequest] = []
            let heldRead = Mutex<(entered: TestLatch, release: TestLatch)?>(nil)
            let appState = AppState.test(
                client: client,
                notifications: AppNotifications(
                    requestAuthorizationHandler: { false },
                    authorizationStatusProvider: { .denied },
                    remoteNotificationRegistrar: {},
                    notificationRequestScheduler: { scheduled.append($0) }
                ),
                notificationMentionNameRead: NotificationMentionNameRead { _, _ in
                    if let hold = heldRead.withLock({ $0 }) {
                        hold.entered.signal()
                        await hold.release.hold()
                    }
                    return [:]
                }
            )
            await appState.bootstrap()
            let coordinator = appState.notificationCoordinator

            await coordinator.presentRuntimeNotificationUpdate(
                notificationUpdate(notificationKey: "presented"),
                host: appState
            )
            #expect(scheduled.count == 1)

            let hold = (entered: TestLatch(), release: TestLatch())
            heldRead.withLock { $0 = hold }
            let presenting = Task {
                await coordinator.presentRuntimeNotificationUpdate(
                    notificationUpdate(notificationKey: "left-app"),
                    host: appState
                )
            }
            try await hold.entered.wait()
            let suspension = appState.startRuntimeSuspension()
            hold.release.signal()
            await presenting.value
            await suspension.value

            #expect(scheduled.count == 1)
        }
    }

    /// Regression for #1607: while `scenePhase == .inactive` (App Switcher,
    /// Notification/Control Center, Face ID sheet, incoming call), the main
    /// app still owns the runtime lock so the NSE cannot enrich pushes. The
    /// live foreground presenter must still deliver alerts — even for the
    /// previously open chat — while still honoring `localNotificationsEnabled`.
    @Test(.marmotRuntimeConcurrencyLimit)
    func inactiveSceneWithLiveRuntimeStillPresentsAndHonorsSettings() async throws {
        try await withTestClient { client in
            var scheduled: [UNNotificationRequest] = []
            let mentionReadCount = Mutex(0)
            let appState = AppState.test(
                client: client,
                notifications: AppNotifications(
                    requestAuthorizationHandler: { false },
                    authorizationStatusProvider: { .denied },
                    remoteNotificationRegistrar: {},
                    notificationRequestScheduler: { scheduled.append($0) }
                ),
                notificationMentionNameRead: NotificationMentionNameRead { _, _ in
                    mentionReadCount.withLock { $0 += 1 }
                    return [:]
                }
            )
            await appState.bootstrap()
            let account = try await appState.createIdentity()
            try await eventually {
                await appState.notificationSettings(for: account.label)?.localNotificationsEnabled == false
            }
            _ = try await client.setLocalNotificationsEnabled(accountRef: account.label, enabled: true)
            let update = notificationUpdate(
                notificationKey: "inactive-visible-chat",
                accountRef: account.label,
                accountIdHex: account.accountIdHex,
                groupIdHex: hex("44")
            )
            _ = appState.beginViewingChat(groupIdHex: update.groupIdHex)
            appState.setAppSceneActive(false)

            await appState.notificationCoordinator.presentRuntimeNotificationUpdate(update, host: appState)
            #expect(scheduled.count == 1)
            #expect(mentionReadCount.withLock { $0 } == 1)

            // Presentation reads must still run while inactive so disabled
            // local notifications stay suppressed.
            _ = try await client.setLocalNotificationsEnabled(accountRef: account.label, enabled: false)
            await appState.notificationCoordinator.presentRuntimeNotificationUpdate(
                notificationUpdate(
                    notificationKey: "inactive-disabled",
                    accountRef: account.label,
                    accountIdHex: account.accountIdHex,
                    groupIdHex: hex("44")
                ),
                host: appState
            )
            #expect(scheduled.count == 1)

            await appState.startRuntimeSuspension().value
        }
    }

    @Test func archivedNotificationCacheKeepsEntriesForInterleavedAccounts() {
        var cache = NotificationArchivedKeysCache()
        let now = ContinuousClock.now
        let lifetime: Duration = .seconds(2)
        cache.store(["group-a"], for: "account-a", readAt: now, lifetime: lifetime)
        cache.store(["group-b"], for: "account-b", readAt: now, lifetime: lifetime)

        #expect(cache.keys(for: "account-a", now: now, lifetime: lifetime) == ["group-a"])
        #expect(cache.keys(for: "account-b", now: now, lifetime: lifetime) == ["group-b"])
    }

    @Test func settingsReadRuntimeGateRejectsSuspensionWindows() {
        #expect(SettingsReadRuntimeGate.canRead(
            isTaskCancelled: false,
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!SettingsReadRuntimeGate.canRead(
            isTaskCancelled: true,
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!SettingsReadRuntimeGate.canRead(
            isTaskCancelled: false,
            isAppSceneActive: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!SettingsReadRuntimeGate.canRead(
            isTaskCancelled: false,
            isAppSceneActive: true,
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!SettingsReadRuntimeGate.canRead(
            isTaskCancelled: false,
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true,
            hasRuntimeClient: true
        ))
        #expect(!SettingsReadRuntimeGate.canRead(
            isTaskCancelled: false,
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: false
        ))
    }

    @Test func foregroundRuntimeWorkIsGatedDuringBackgroundSuspension() {
        #expect(ForegroundRuntimeWorkGate.canUseLocalForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLocalForegroundWork(
            isAppSceneActive: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLocalForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLocalForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLocalForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: false
        ))

        #expect(ForegroundRuntimeWorkGate.canUseForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseForegroundWork(
            isAppSceneActive: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseForegroundWork(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true
        ))

        // Live-runtime gates remain true across transient `.inactive` focus
        // loss and only close on background suspension, teardown, or missing client.
        #expect(ForegroundRuntimeWorkGate.canUseLiveRuntime(
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLiveRuntime(
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLiveRuntime(
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true,
            hasRuntimeClient: true
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLiveRuntime(
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            hasRuntimeClient: false
        ))
        #expect(ForegroundRuntimeWorkGate.canUseLiveRuntimeWork(
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLiveRuntimeWork(
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false
        ))
        #expect(!ForegroundRuntimeWorkGate.canUseLiveRuntimeWork(
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true
        ))
    }

    @Test func chatListSubscriptionScopeChangesOnRuntimeAvailabilityNotTransientInactive() {
        let suspended = ChatsListView.SubscriptionScope(
            accountRef: "account-a",
            runtimeGeneration: 4,
            isRuntimeAvailable: false
        )
        let live = ChatsListView.SubscriptionScope(
            accountRef: "account-a",
            runtimeGeneration: 4,
            isRuntimeAvailable: true
        )
        let nextGeneration = ChatsListView.SubscriptionScope(
            accountRef: "account-a",
            runtimeGeneration: 5,
            isRuntimeAvailable: true
        )

        #expect(suspended != live)
        #expect(live != nextGeneration)
    }

    @Test func nativePushRegistrationScheduleGateBlocksDuringSignOut() {
        // Regression for issue #320: a system-driven APNS device-token callback
        // (`recordDeviceToken`) can land on one of `signOut()`'s `await`
        // suspension points and call `scheduleNativePushRegistrationIfEnabled()`.
        // While the departing account is still on disk (push enabled) and still
        // in the in-memory `accounts` list, that fresh sync would
        // re-`upsertPushRegistration` it — resurrecting a server-side push
        // registration for a signed-out account (residual of #7/#111). The
        // sign-out guard must suppress scheduling, exactly like the existing
        // scene-inactive / runtime-suspended guards.
        #expect(NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: false
        ))
        #expect(!NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: true
        ))
        // The pre-existing guards must keep blocking regardless of the new flag.
        #expect(!NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: false,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: false,
            isSigningOut: false
        ))
        #expect(!NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: true,
            isRuntimeSuspending: false,
            isSigningOut: false
        ))
        #expect(!NativePushRegistrationScheduleGate.canSchedule(
            isAppSceneActive: true,
            runtimeSuspendedForBackground: false,
            isRuntimeSuspending: true,
            isSigningOut: false
        ))
    }
}
