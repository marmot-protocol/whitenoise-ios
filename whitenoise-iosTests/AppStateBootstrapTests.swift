import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

private let notificationDefaultsTestGate = AsyncTestGate()

/// Smoke coverage for the iOS-side glue layer.
///
/// Full functional tests require running against a Nostr relay (handled by
/// `marmot-uniffi`'s Rust integration tests). These tests just exercise the
/// boundary between MarmotKit and the iOS code, plus pure-Swift helpers.
@MainActor
// Keep .marmotRuntimeConcurrencyLimit before .closesTestRuntimes so cleanup runs inside the gate.
@Suite(.marmotRuntimeConcurrencyLimit, .closesTestRuntimes)
struct AppStateBootstrapTests {

    private let accountDefaults = IsolatedAccountDefaults.make()

    @Test func bootstrapWithoutAccountsTransitionsToOnboarding() async throws {
        // Use a fresh AppState backed by a tempdir-based MarmotClient so
        // we don't collide with the user's real Application Support data.
        let appState = try testAppState()
        await appState.bootstrap()
        #expect(appState.phase == .onboarding)
        #expect(appState.accounts.isEmpty)
    }

    @Test func erasurePreparationDrainsMaintenanceAndReleasesRootLease() async throws {
        let sweeps = ControlledSleeper()
        let seeded = try await readyAppStateWithCreatedIdentities(sweepSleeper: sweeps)
        let appState = seeded.appState
        let client = try #require(appState.client)
        let root = URL(fileURLWithPath: client.rootPath, isDirectory: true)
        // The retention sweep ran its first pass and waits for the next one.
        try await eventually { sweeps.sleepingCount == 1 }
        let cancelledSweeps = sweeps.cancelledCount
        await appState.runtimeLifecycle.prepareForAppErasure()
        #expect(!appState.notificationSubscriptionActive)
        // Preparation awaits the sweep loop, so it has already ended.
        #expect(sweeps.sleepingCount == 0)
        #expect(sweeps.cancelledCount == cancelledSweeps + 1)
        for account in try await client.listAccounts() {
            try await client.marmot.removeAccount(accountRef: account.label)
        }
        #expect(try await client.listAccounts().isEmpty)
        try await appState.runtimeLifecycle.closeForAppErasure()
        #expect(appState.client == nil)
        try AppDataErasure.eraseClosedRuntime(at: root)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(remaining == [AppDataErasure.runtimeLockName])
    }

    @Test(.sharedAvatarCacheAccess)
    func destructiveWipeWithSurvivingProfileStillPurgesGroupAndProfileAvatarCaches() async throws {
        let survivingAccountID = Mutex<String?>(nil)
        let reads = AccountRefreshReads(
            listAccounts: AccountRefreshReads.live.listAccounts,
            onboardingSnapshot: { client, accountID in
                if accountID == survivingAccountID.withLock({ $0 }) { return nil }
                return try await AccountRefreshReads.live.onboardingSnapshot(client, accountID)
            }
        )
        let notifiedAccountIDs = Mutex<[String]>([])
        let withdrawn = Mutex<[String]>([])
        let unreadableDrafts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("unreadable".utf8).write(to: unreadableDrafts)
        defer { try? FileManager.default.removeItem(at: unreadableDrafts) }
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: .test(
                requestAuthorizationHandler: { false },
                authorizationStatusProvider: { .denied },
                remoteNotificationRegistrar: {},
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: {
                    notifiedAccountIDs.withLock { $0 }.map {
                        DeliveredNotificationDescriptor(
                            identifier: $0, route: nil, isMessageNotification: true, isActionFailure: false, accountIdHex: $0)
                    }
                },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { ids in withdrawn.withLock { $0 += ids } }
            ),
            conversationDraftStore: ConversationDraftStore(legacyFileURL: unreadableDrafts),
            accountDefaults: accountDefaults,
            accountRefreshReads: reads
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let wipedAccount = try await appState.createIdentity()
        let client = try #require(appState.client)
        let importedSnapshot = try await client.marmot.beginOnboarding(
            nsec: TestKeys.randomNsec(),
            options: AccountSetupOptions.importOptions(runtimeRelays: client.relayUrls)
        )
        survivingAccountID.withLock { $0 = importedSnapshot.accountIdHex }
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        appState.activeAccountRef = wipedAccount.label

        let avatarURL = try #require(URL(string: "https://example.com/wipe-surviving-\(UUID().uuidString).png"))
        let png = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        _ = try await RemoteAvatarImageLoader.image(for: avatarURL, maxPixelSize: 16, scale: 1) { _ in png }
        let preview = LinkPreviewLoader.Key(accountID: wipedAccount.accountIdHex, url: avatarURL)
        _ = try await LinkPreviewLoader.image(for: preview) { _ in png }
        let rawGroupKey = GroupAvatarCacheKey.rawData(accountRef: wipedAccount.label, imageHashHex: hex("77"))
        let thumbGroupKey = GroupAvatarCacheKey.thumbnail(
            accountRef: wipedAccount.label,
            imageHashHex: hex("77"),
            maxPixelSize: 16
        )
        await RemoteAvatarDiskCache.groupShared.store(png, forKey: rawGroupKey)
        await RemoteAvatarDiskCache.groupThumbnailShared.store(png, forKey: thumbGroupKey)
        #expect(await RemoteAvatarDiskCache.groupShared.data(forKey: rawGroupKey) == png)
        #expect(await RemoteAvatarDiskCache.groupThumbnailShared.data(forKey: thumbGroupKey) == png)

        notifiedAccountIDs.withLock { $0 = [wipedAccount.accountIdHex, importedSnapshot.accountIdHex] }
        #expect(await appState.signOutAndWipeActiveAccount())

        #expect(withdrawn.withLock { $0 } == [wipedAccount.accountIdHex])
        // Drafts that were never moved into MDK may still be in this file.
        #expect(appState.pendingWipeReport?.stages.flatMap(\.failures).contains { $0.kind == .drafts } == true)
        // Profile B remains signed in, yet profile A's cached avatars are purged.
        #expect(appState.phase == .ready)
        #expect(appState.accounts.contains { $0.accountIdHex == importedSnapshot.accountIdHex })
        #expect(RemoteAvatarImageLoader.cachedImage(for: avatarURL, maxPixelSize: 16) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: avatarURL) == nil)
        await #expect(throws: URLError(.notConnectedToInternet)) {
            _ = try await LinkPreviewLoader.image(for: preview) { _ in throw URLError(.notConnectedToInternet) }
        }
        #expect(await RemoteAvatarDiskCache.groupShared.data(forKey: rawGroupKey) == nil)
        #expect(await RemoteAvatarDiskCache.groupThumbnailShared.data(forKey: thumbGroupKey) == nil)

        await stopReadyRuntime(appState)
    }

    /// A maintenance pass can be following MDK's removals when the user wipes the profile.
    @Test(.sharedAvatarCacheAccess)
    func aWipeLeavesNoTraceOfAPassUnderWay() async throws {
        let caches = try #require(MessageMediaCache.defaultCachesDirectory)
        let sweeps = ControlledSleeper()
        let isReading = TestLatch()
        let wasStopped = Mutex(false)
        let isWiping = Mutex(false)
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            retentionSweepSleep: { try await sweeps.sleep(.nanoseconds($0)) },
            mediaCachesDirectory: caches,
            readMediaRemovals: { client, account, cursor in
                let page = try await client.attachmentRemovals(accountRef: account, cursor: cursor)
                let epoch = MessageMediaCache.currentProducerEpoch()
                isReading.signal()
                // Ends once the wipe stops the pass, or else once it has cleared the cache.
                try? await eventually { Task.isCancelled || MessageMediaCache.currentProducerEpoch() != epoch }
                wasStopped.withLock { $0 = Task.isCancelled }
                return page
            },
            accountRefreshReads: AccountRefreshReads(
                listAccounts: { client in
                    // The wipe refreshes the accounts after clearing the cache. A pass
                    // it hasn't stopped finishes here.
                    if isWiping.withLock({ $0 }) {
                        try await eventually {
                            if wasStopped.withLock({ $0 }) { return true }
                            return await sweeps.sleepingCount + sweeps.cancelledCount > 0
                        }
                    }
                    return try await AccountRefreshReads.live.listAccounts(client)
                },
                onboardingSnapshot: AccountRefreshReads.live.onboardingSnapshot)
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let account = try await appState.createIdentity()
        try await isReading.wait()

        isWiping.withLock { $0 = true }
        #expect(await appState.signOutAndWipeActiveAccount())
        #expect(MessageMediaCache.removalCursors(cachesDirectory: caches)[account.accountIdHex] == nil)

        await stopReadyRuntime(appState)
    }

    @Test(.sharedAvatarCacheAccess) func eraseAppDataWhenBackgroundedKeepsSQLCipherClosedAndRecoversOnForeground() async throws {
        let rebuildCount = Mutex(0)
        let factory: RuntimeLifecycle.RuntimeClientFactory = { rootPath, relayUrls, cursorPersistence, telemetryConfig in
            rebuildCount.withLock { $0 += 1 }
            return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                rootPath: rootPath,
                relayUrls: relayUrls,
                cursorPersistence: cursorPersistence,
                telemetryConfig: telemetryConfig
            )
        }
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: factory
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let account = try await appState.createIdentity()
        #expect(appState.phase == .ready)
        #expect(appState.activeAccountRef == account.label)

        // Hold a foreground mutation lease so `eraseAppData()` pauses inside
        // `prepareForAppErasure()`, letting us deliver a real background
        // suspension mid-erasure before storage teardown finishes.
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let eraseTask = Task { @MainActor in
            try await appState.eraseAppData()
        }
        try await eventually { appState.isErasingAppData }

        let suspension = appState.startRuntimeSuspension()
        try await eventually { appState.client == nil && appState.runtimeSuspendedForBackground }

        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await #expect(throws: (any Error).self) {
            try await eraseTask.value
        }
        await suspension.value

        // SQLCipher must stay closed while backgrounded (no 0xdead10cc reopen).
        #expect(rebuildCount.withLock { $0 } == 0)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.erasureState.needsRecovery)

        // Foreground return rebuilds cleanly straight into erasure recovery
        // without activating the surviving account or starting maintenance.
        await appState.startForegroundActivation().value
        #expect(rebuildCount.withLock { $0 } == 1)
        #expect(appState.client != nil)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.activeAccountRef == nil)
        #expect(!appState.notificationSubscriptionActive)
        #expect(appState.runtimeEventsGeneration == nil)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork
        ))

        // Opening and closing Control Center (`.inactive` -> `.active` with the
        // live client still open) must keep the surviving account out of
        // foreground maintenance and event observation until recovery finishes.
        appState.setAppSceneActive(false)
        await appState.startForegroundActivation().value
        #expect(rebuildCount.withLock { $0 } == 1)
        #expect(appState.client != nil)
        #expect(appState.activeAccountRef == nil)
        #expect(!appState.notificationSubscriptionActive)
        #expect(appState.runtimeEventsGeneration == nil)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork
        ))

        await stopReadyRuntime(appState)
    }

    @Test(.sharedAvatarCacheAccess) func closeForAppErasureDoesNotDeadlockWithBackgroundSuspension() async throws {
        let closeEntered = TestLatch()
        let closeRelease = TestLatch()
        defer { closeRelease.signal() }
        let shouldParkClose = Mutex(false)
        let heldLockFD = Mutex<Int32?>(nil)
        let initialClient = try ownedTestClient()
        let initialMarmot = initialClient.marmot
        let lockPath = URL(fileURLWithPath: initialClient.rootPath, isDirectory: true)
            .appendingPathComponent(AppDataErasure.runtimeLockName)
            .path
        defer {
            if let fd = heldLockFD.withLock({ fd -> Int32? in
                defer { fd = nil }
                return fd
            }) {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeCloser: { client in
                if shouldParkClose.withLock({ $0 }) {
                    shouldParkClose.withLock { $0 = false }
                    closeEntered.signal()
                    await closeRelease.hold()
                    try await client.marmot.shutdownAndClose()
                    // Hold `.marmot-runtime.lock` right after storage closes so
                    // `eraseClosedRuntime` fails with EBUSY before
                    // `clearContainerFiles()` touches shared `temporaryDirectory`.
                    let fd = open(lockPath, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
                    if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        heldLockFD.withLock { $0 = fd }
                    } else if fd >= 0 {
                        close(fd)
                    }
                    return
                }
                try await client.marmot.shutdownAndClose()
            },
            mutationDrainSleeper: { _ in }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let account = try await appState.createIdentity()
        #expect(appState.phase == .ready)
        let stickerPacks = StickerDefaultPackLedger(defaults: accountDefaults)
        stickerPacks.record(["pack"], accountRef: account.label)

        // Pause `eraseAppData()` in `prepareForAppErasure()`, then start
        // background suspension so it claims the storage-close gate and parks
        // BEFORE `shutdownAndClose()`. While `initialMarmot` is still open,
        // release the mutation lease so erasure removes accounts and reaches
        // `closeForAppErasure()` while suspension still owns the close gate.
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let eraseFinished = TestLatch()
        let eraseTask = Task { @MainActor in
            defer { eraseFinished.signal() }
            try await appState.eraseAppData()
        }
        try await eventually { appState.isErasingAppData }

        shouldParkClose.withLock { $0 = true }
        let suspensionFinished = TestLatch()
        let suspension = Task { @MainActor in
            defer { suspensionFinished.signal() }
            await appState.startRuntimeSuspension().value
        }
        try await closeEntered.wait()
        #expect(appState.runtimeLifecycle.isRuntimeSuspendingNow)

        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        // Wait until `eraseAppData()` has removed all local accounts and reached
        // `closeForAppErasure()` waiting on the suspension's close gate.
        try await eventually { (try? await initialClient.listAccounts().isEmpty) == true }
        #expect(appState.isErasingAppData)
        #expect(appState.runtimeLifecycle.isRuntimeSuspendingNow)

        // Release the suspension's close: `prepareForBackgroundSuspension` must
        // release the storage-close gate before awaiting `waitForAccountExitToFinish()`,
        // letting `closeForAppErasure()` return and both tasks finish cleanly.
        closeRelease.signal()
        try await eraseFinished.wait()
        do {
            try await eraseTask.value
            Issue.record("Expected EBUSY from eraseClosedRuntime")
        } catch let error as POSIXError {
            #expect(error.code == .EBUSY)
        }
        try await suspensionFinished.wait()
        await suspension.value
        // The profile was removed before the erasure failed, and its data with it.
        #expect(stickerPacks.offered(accountRef: account.label).isEmpty)

        #expect(initialMarmot.storageIsClosed())
        #expect(!appState.isErasingAppData)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
    }

    @Test(.sharedAvatarCacheAccess, arguments: [false, true])
    func inactiveErasureFailureParksStorageCloseBehindTrackedSuspension(
        returnToForeground: Bool
    ) async throws {
        let rebuildCount = Mutex(0)
        let rebuildEntered = TestLatch()
        let closeEntered = TestLatch()
        let closeRelease = TestLatch()
        let initialClient = try ownedTestClient()
        let initialMarmot = initialClient.marmot
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildCount.withLock { $0 += 1 }
                rebuildEntered.signal()
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                closeEntered.signal()
                await closeRelease.hold()
                try await client.marmot.shutdownAndClose()
                throw URLError(.cannotCloseFile)
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        #expect(appState.phase == .ready)

        // Hold a mutation lease so `eraseAppData()` pauses in `prepareForAppErasure()`,
        // then move the scene to `.inactive` before letting `closeForAppErasure()`
        // enter `runtimeCloser` under `isBackgroundStorageCloseInProgress`.
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let eraseTask = Task { @MainActor in
            try await appState.eraseAppData()
        }
        try await eventually { appState.isErasingAppData }
        appState.setAppSceneActive(false)
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)

        try await closeEntered.wait()
        #expect(!initialMarmot.storageIsClosed())
        #expect(appState.runtimeLifecycle.isRuntimeSuspendingNow)

        let suspensionWaitReached = TestLatch()
        appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = { waitKind, isWaiting in
            if waitKind == .runtimeWork, isWaiting {
                suspensionWaitReached.signal()
            }
        }
        defer { appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = nil }

        let transitionCompleted = TestLatch()
        let transitionTask: Task<Void, Never>
        if returnToForeground {
            // While `isErasingAppData` is true, foreground activation records
            // `.active`; the actual rebuild runs in `finishAppErasureRuntimeTransition`
            // only AFTER `closeForAppErasure()` releases the storage-close gate.
            transitionTask = appState.startForegroundActivation()
            await transitionTask.value
            #expect(appState.isAppSceneActive)
            #expect(!rebuildEntered.isSignalled)
            #expect(rebuildCount.withLock { $0 } == 0)
            #expect(!initialMarmot.storageIsClosed())
        } else {
            transitionTask = appState.startRuntimeSuspension()
            let observer = Task { @MainActor in
                await transitionTask.value
                transitionCompleted.signal()
            }
            // Wait for the exact `prepareForBackgroundSuspension` wait boundary
            // before asserting that suspension stays parked until `closeRelease`.
            try await suspensionWaitReached.wait()
            #expect(!transitionCompleted.isSignalled)
            #expect(!initialMarmot.storageIsClosed())
            closeRelease.signal()
            do {
                try await eraseTask.value
                Issue.record("Expected injected close error")
            } catch let error as URLError {
                #expect(error.code == .cannotCloseFile)
            }
            await observer.value
            #expect(transitionCompleted.isSignalled)
            #expect(initialMarmot.storageIsClosed())
            #expect(appState.erasureState.needsRecovery)
            #expect(rebuildCount.withLock { $0 } == 0)
            #expect(appState.client == nil)
            #expect(appState.runtimeSuspendedForBackground)
            return
        }

        closeRelease.signal()
        do {
            try await eraseTask.value
            Issue.record("Expected injected close error")
        } catch let error as URLError {
            #expect(error.code == .cannotCloseFile)
        }

        #expect(initialMarmot.storageIsClosed())
        #expect(rebuildEntered.isSignalled)
        #expect(rebuildCount.withLock { $0 } == 1)
        #expect(appState.client != nil)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.activeAccountRef == nil)
        #expect(!appState.notificationSubscriptionActive)
        #expect(appState.runtimeEventsGeneration == nil)
        #expect(appState.erasureState.needsRecovery)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork
        ))
        await appState.startRuntimeSuspension().value
    }

    @Test(.sharedAvatarCacheAccess, arguments: [false, true])
    func foregroundErasureRecoveryWaitsForInFlightBackgroundCloseBeforeRebuilding(
        foregroundAfterErasureStartsWaiting: Bool
    ) async throws {
        let rebuildCount = Mutex(0)
        let closeEntered = TestLatch()
        let closeRelease = TestLatch()
        defer { closeRelease.signal() }
        let shouldParkClose = Mutex(false)
        let initialClient = try ownedTestClient()
        let initialMarmot = initialClient.marmot
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildCount.withLock { $0 += 1 }
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                try await client.marmot.shutdownAndClose()
                if shouldParkClose.withLock({ $0 }) {
                    shouldParkClose.withLock { $0 = false }
                    closeEntered.signal()
                    await closeRelease.hold()
                }
            },
            mutationDrainSleeper: { _ in }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        #expect(appState.phase == .ready)

        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let eraseTask = Task { @MainActor in
            try await appState.eraseAppData()
        }
        try await eventually { appState.isErasingAppData }

        shouldParkClose.withLock { $0 = true }
        let suspension = appState.startRuntimeSuspension()
        try await closeEntered.wait()
        #expect(appState.isErasingAppData)
        #expect(appState.runtimeLifecycle.isRuntimeSuspendingNow)

        if !foregroundAfterErasureStartsWaiting {
            await appState.startForegroundActivation().value
            #expect(appState.isAppSceneActive)
        }

        // Release erasure: `erasingClient.listAccounts()` fails because storage is
        // already closed, jumping into `finishErasureRuntimeTransition`.
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        try await eventually { !appState.isErasingAppData }

        // A concurrent scene foreground activation arriving after `isErasingAppData`
        // clears must join the single startup owner (never build two runtimes).
        let concurrentActivation = appState.startForegroundActivation()
        #expect(rebuildCount.withLock { $0 } == 0)

        closeRelease.signal()

        await #expect(throws: (any Error).self) {
            try await eraseTask.value
        }
        await suspension.value
        await concurrentActivation.value

        #expect(initialMarmot.storageIsClosed())
        #expect(rebuildCount.withLock { $0 } == 1)
        #expect(appState.client != nil)
        #expect(appState.activeAccountRef == nil)
        #expect(!appState.notificationSubscriptionActive)
        #expect(appState.runtimeEventsGeneration == nil)
        #expect(appState.erasureState.needsRecovery)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork
        ))

        await appState.startRuntimeSuspension().value
    }

    @Test(.sharedAvatarCacheAccess) func failedRecoveryRetryKeepsRecoverySheetLatchedDuringRuntimeRebuild() async throws {
        let rebuildCount = Mutex(0)
        let rebuildEntered = TestLatch()
        let rebuildRelease = TestLatch()
        defer { rebuildRelease.signal() }
        let shouldFailClose = Mutex(true)
        let initialClient = try ownedTestClient()
        let initialMarmot = initialClient.marmot
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildCount.withLock { $0 += 1 }
                rebuildEntered.signal()
                await rebuildRelease.hold()
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                // Model MDK's documented contract: `shutdownAndClose()` leaves
                // every database closed even when it throws an error.
                try await client.marmot.shutdownAndClose()
                if shouldFailClose.withLock({ $0 }) {
                    shouldFailClose.withLock { $0 = false }
                    throw MarmotKitError.Io(details: "injected recovery close failure")
                }
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        appState.erasureState.begin()
        appState.erasureState.failed()
        appState.erasureState.noteRecoveryPresented()
        #expect(appState.erasureState.needsRecovery)

        let retryTask = Task { @MainActor in
            try await appState.eraseAppData()
        }
        try await rebuildEntered.wait()

        #expect(initialMarmot.storageIsClosed())
        #expect(appState.client == nil)
        #expect(!appState.canUseRuntimeForLocalForegroundWork)
        #expect(appState.erasureState.recoveryInProgress)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork,
            phaseOwnsLiveRuntime: appState.phaseOwnsLiveRuntime
        ))

        rebuildRelease.signal()

        do {
            try await retryTask.value
            Issue.record("Expected injected close failure from runtimeCloser")
        } catch let error as MarmotKitError {
            guard case .Io = error else {
                Issue.record("Unexpected MarmotKitError: \(error)")
                return
            }
        }

        // Foreground recovery must have replaced the closed handle with a fresh
        // usable runtime rather than keeping the spent `StorageClosed` client.
        #expect(rebuildCount.withLock { $0 } == 1)
        let replacement = try #require(appState.client)
        #expect(replacement !== initialClient)
        #expect(!replacement.marmot.storageIsClosed())
        #expect(try await replacement.listAccounts().isEmpty)
        #expect(appState.canUseRuntimeForLocalForegroundWork)
        #expect(!appState.erasureState.recoveryInProgress)
        #expect(appState.erasureState.needsRecovery)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork,
            phaseOwnsLiveRuntime: appState.phaseOwnsLiveRuntime
        ))

        await appState.startRuntimeSuspension().value
    }

    @Test(.sharedAvatarCacheAccess) func failedRecoveryRetryKeepsSheetMountedWhenSceneStaysInactive() async throws {
        let rebuildEntered = TestLatch()
        let rebuildRelease = TestLatch()
        defer { rebuildRelease.signal() }
        let shouldFailClose = Mutex(true)
        let initialClient = try ownedTestClient()
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildEntered.signal()
                await rebuildRelease.hold()
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                try await client.marmot.shutdownAndClose()
                if shouldFailClose.withLock({ $0 }) {
                    shouldFailClose.withLock { $0 = false }
                    throw MarmotKitError.Io(details: "injected inactive retry close failure")
                }
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        appState.erasureState.begin()
        appState.erasureState.failed()
        appState.erasureState.noteRecoveryPresented()

        let retryTask = Task { @MainActor in
            try await appState.eraseAppData()
        }
        try await rebuildEntered.wait()

        // Move the scene to `.inactive` (e.g. Control Center) during Retry's
        // rebuild and keep it inactive until `eraseAppData()` returns.
        appState.setAppSceneActive(false)
        rebuildRelease.signal()

        await #expect(throws: MarmotKitError.self) {
            try await retryTask.value
        }

        // The rebuild tore down its handle because the scene stayed `.inactive`,
        // yet the already-open recovery sheet must stay mounted (with Retry
        // disabled while `!canUseRuntimeForLocalForegroundWork`) instead of
        // dismissing and losing its inline error.
        #expect(appState.client == nil)
        #expect(!appState.canUseRuntimeForLocalForegroundWork)
        #expect(appState.erasureState.needsRecovery)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork,
            phaseOwnsLiveRuntime: appState.phaseOwnsLiveRuntime
        ))
        // Explicit handoff to startup recovery if the phase transitions to `.failed`.
        #expect(!appState.erasureState.shouldPresentRecovery(
            runtimeReady: false,
            phaseOwnsLiveRuntime: false
        ))

        // Returning to foreground rebuilds the runtime so Retry re-enables.
        await appState.startForegroundActivation().value
        #expect(appState.canUseRuntimeForLocalForegroundWork)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork,
            phaseOwnsLiveRuntime: appState.phaseOwnsLiveRuntime
        ))

        await appState.startRuntimeSuspension().value
    }

    @Test func pendingErasureRecoveryBlocksAndRevokesAutomaticAttachmentPermissions() async throws {
        @MainActor
        final class AllEnabledPermissionSource: AttachmentPermissionSource {
            private(set) var appliedCount = 0
            var runtimeNetworkClass: RuntimeNetworkClassFfi { .unmetered }
            func automaticFetchPolicy(accountID: String, existing: AutomaticFetchPolicyFfi) -> AutomaticFetchPolicyUpdate {
                AutomaticFetchPolicyUpdate(
                    policy: AutomaticFetchPolicyFfi(
                        images: .always,
                        videos: .always,
                        audio: .always,
                        files: .always,
                        remoteAvatars: existing.remoteAvatars,
                        senderAudience: existing.senderAudience,
                        hostPolicy: existing.hostPolicy
                    ),
                    clearsBaseline: false
                )
            }
            func didApplyAttachmentPermission() {
                appliedCount += 1
            }
        }

        let seeded = try await readyAppStateWithCreatedIdentities()
        let rootPath = try #require(seeded.appState.client).rootPath
        let relayUrls = try #require(seeded.appState.client).relayUrls
        await stopReadyRuntime(seeded.appState)

        let erasureSuite = "AttachmentPolicyErasure.\(UUID().uuidString)"
        let erasureDefaults = try #require(UserDefaults(suiteName: erasureSuite))
        defer { erasureDefaults.removePersistentDomain(forName: erasureSuite) }
        AppDataErasureState(defaults: erasureDefaults).begin()

        let relaunched = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            erasureDefaults: erasureDefaults
        )
        relaunched.setAppSceneActive(true)
        await relaunched.bootstrap()

        let client = try #require(relaunched.client)
        let permissions = AllEnabledPermissionSource()
        let bridge = AttachmentPolicyBridge(permissions: { permissions })

        // Pending erasure recovery must block both post-start automatic
        // attachment grants and relay profile refreshes even with a surviving
        // signed-in profile.
        #expect(!relaunched.allowsAutomaticAttachmentPolicySync)
        #expect(!relaunched.canRefreshProfiles)
        try await relaunched.synchronizeAutomaticAttachmentPolicyIfAllowed(bridge: bridge)
        #expect(permissions.appliedCount == 0)
        #expect(!bridge.isAttached(to: client))

        // Completing recovery re-enables attachment policy sync and profile refreshes.
        relaunched.erasureState.complete()
        #expect(relaunched.allowsAutomaticAttachmentPolicySync)
        #expect(relaunched.canRefreshProfiles)
        try await relaunched.synchronizeAutomaticAttachmentPolicyIfAllowed(bridge: bridge)
        #expect(permissions.appliedCount == 1)
        #expect(bridge.isAttached(to: client))

        // Revoking and detaching on erasure clears bridge attachment against the
        // live client and revokes MDK's permission generation without granting.
        await bridge.revokeAndDetach(client: client)
        #expect(!bridge.isAttached(to: client))
        #expect(permissions.appliedCount == 1)

        await stopReadyRuntime(relaunched)
    }

    @Test func pendingErasureRecoveryBlocksSignInAndProfileCreationDuringAndAfterForegroundRebuild() async throws {
        let rebuildEntered = TestLatch()
        let rebuildRelease = TestLatch()
        defer { rebuildRelease.signal() }
        let initialClient = try ownedTestClient()
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildEntered.signal()
                await rebuildRelease.hold()
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(appState.phase == .onboarding)

        appState.erasureState.begin()
        appState.erasureState.failed()
        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        // Start foreground rebuild under pending erasure recovery and park in
        // `runtimeClientFactory`. A user-initiated sign-in attempt arriving mid-
        // rebuild must be refused immediately without waiting on the rebuild.
        let activation = appState.startForegroundActivation()
        try await rebuildEntered.wait()

        let nsec = TestKeys.randomNsec()
        let importFinished = TestLatch()
        let importTask = Task { @MainActor in
            defer { importFinished.signal() }
            try await appState.importIdentity(nsec)
        }
        try await importFinished.wait()
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            try await importTask.value
        }
        rebuildRelease.signal()
        await activation.value

        let rebuiltClient = try #require(appState.client)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.pendingAccountSetup == nil)
        #expect(try await rebuiltClient.listAccounts().isEmpty)

        // Even once the runtime is rebuilt for retry, sign-in and identity
        // creation remain blocked until erasure recovery finishes.
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            try await appState.importIdentity(nsec)
        }
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            try await appState.createIdentity()
        }
        #expect(appState.activeAccountRef == nil)
        #expect(try await rebuiltClient.listAccounts().isEmpty)

        await appState.startRuntimeSuspension().value
    }

    @Test func foregroundActivationRecoversWhenSceneReturnsActiveDuringInactiveTeardown() async throws {
        let rebuildCount = Mutex(0)
        let teardownEntered = TestLatch()
        let teardownRelease = TestLatch()
        defer { teardownRelease.signal() }
        let shouldParkInactiveTeardown = Mutex(false)
        let initialClient = try ownedTestClient()
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildCount.withLock { $0 += 1 }
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                if shouldParkInactiveTeardown.withLock({ $0 }) {
                    shouldParkInactiveTeardown.withLock { $0 = false }
                    teardownEntered.signal()
                    await teardownRelease.hold()
                }
                try await client.marmot.shutdownAndClose()
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        #expect(appState.phase == .ready)
        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        // Simulate `.active` -> `.inactive` right after the first replacement
        // handle is constructed, pausing its teardown while `.active` returns.
        appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = {
            guard rebuildCount.withLock({ $0 }) == 1 else { return }
            shouldParkInactiveTeardown.withLock { $0 = true }
            appState.setAppSceneActive(false)
        }
        defer { appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = nil }

        let firstActivation = appState.startForegroundActivation()
        try await teardownEntered.wait()

        // Scene returns `.active` while the first activation is tearing down
        // the discarded handle; it joins the in-flight task, which must loop
        // and rebuild cleanly instead of leaving `client == nil`.
        let secondActivation = appState.startForegroundActivation()
        teardownRelease.signal()
        await firstActivation.value
        await secondActivation.value

        #expect(rebuildCount.withLock { $0 } == 2)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(!appState.runtimeSuspendedForBackground)

        await appState.startRuntimeSuspension().value
    }

    @Test func relaunchWithPendingErasureRecoverySkipsSignUpRestoration() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let rootPath = try #require(seeded.appState.client).rootPath
        let relayUrls = try #require(seeded.appState.client).relayUrls
        let surviving = seeded.accounts[0]
        await stopReadyRuntime(seeded.appState)

        let draftDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ErasureSignUpDraft-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: draftDir) }
        let draftStore = SignUpDraftStore(directory: draftDir)
        var draft = SignUpDraft()
        draft.stage = .publishing
        draft.accountID = surviving.accountIdHex
        draft.accountRef = surviving.label
        draft.displayName = "Interrupted Draft"
        try await draftStore.save(draft)

        let erasureSuite = "SignUpErasureRecovery.\(UUID().uuidString)"
        let erasureDefaults = try #require(UserDefaults(suiteName: erasureSuite))
        defer { erasureDefaults.removePersistentDomain(forName: erasureSuite) }
        AppDataErasureState(defaults: erasureDefaults).begin()

        let relaunched = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            signUpDraftStore: draftStore,
            erasureDefaults: erasureDefaults
        )
        relaunched.setAppSceneActive(true)
        await relaunched.bootstrap()

        // Erasure recovery must keep sign-up restoration suppressed so neither a
        // surviving identity is auto-selected nor the sign-up sheet competes
        // with `EraseAppDataView(isRecovery: true)`.
        #expect(relaunched.activeAccountRef == nil)
        #expect(!relaunched.hasRestoredSignUp)
        #expect(!relaunched.restoreSignUpPresentation)
        #expect(relaunched.erasureState.needsRecovery)
        #expect(relaunched.erasureState.shouldPresentRecovery(
            runtimeReady: relaunched.canUseRuntimeForLocalForegroundWork
        ))

        await stopReadyRuntime(relaunched)
    }

    /// Control Center opens and closes while the runtime keeps running.
    @Test func aBriefInterruptionOnlyDoesWorkThatWasTurnedAwayDuringIt() async throws {
        let catchUp = NotificationCatchUpStub()
        var catchUps = 0
        catchUp.onCatchUp = { catchUps += 1 }
        catchUp.onConnectivityRestored = {}
        let sweeps = ControlledSleeper()
        let appState = try await readyAppStateWithCreatedIdentities(
            notifications: deniedNotifications(), catchUp: catchUp, sweepSleeper: sweeps).appState
        try await eventually { sweeps.sleepingCount == 1 }
        await appState.cancelNativePushRegistrationTask()
        catchUps = 0
        let firstSweep = sweeps.requestedDelays.count
        func interrupt(_ meanwhile: () async throws -> Void) async throws {
            appState.setAppSceneActive(false)
            try await meanwhile()
            await appState.startForegroundActivation().value
        }

        // A sweep that comes due meanwhile is turned away. Its loop tries again.
        try await interrupt {
            sweeps.releaseAll()
            try await eventually { sweeps.requestedDelays.count == firstSweep + 1 && sweeps.sleepingCount == 1 }
        }
        // Every return ends with this, after a catch-up would have run.
        await appState.drainUnreadSummaryRefresh()
        #expect(catchUps == 0)
        #expect(sweeps.requestedDelays.count == firstSweep + 1)
        #expect(sweeps.sleepingCount == 1)

        try await interrupt { appState.scheduleConnectivityCatchUp(connectivityRestored: true) }
        try await eventually { catchUps > 0 && sweeps.requestedDelays.count > firstSweep + 1 }

        catchUps = 0
        await appState.startRuntimeSuspension().value
        await appState.startForegroundActivation().value
        try await eventually { catchUps > 0 && sweeps.sleepingCount == 1 }

        await stopReadyRuntime(appState)
    }

    @Test func pendingErasureRecoveryBlocksNotificationRoutingAndSystemCallbacks() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        let account = seeded.accounts[0]

        appState.erasureState.begin()
        appState.erasureState.failed()
        appState.activeAccountRef = nil
        let stoppedTask = appState.stopNotificationSubscription()
        await stoppedTask?.value
        await appState.cancelRetentionSweeps()

        let route = LocalNotificationRoute(
            accountRef: account.label,
            groupIdHex: hex("11"),
            notificationKey: "pending-erasure-notif",
            messageIdHex: "msg-1"
        )
        var catchUpCalls = 0
        var connectivityRestoredCalls = 0
        catchUp.onCatchUp = { catchUpCalls += 1 }
        catchUp.onConnectivityRestored = { connectivityRestoredCalls += 1 }

        appState.presentNotification(route: route)
        appState.presentProfile(npub: "npub1recoveryblocked")
        await appState.activateAccount(account.label)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.pendingChatId == nil)
        #expect(appState.pendingProfile == nil)

        var unreadRefreshEntered = false
        appState.beforeUnreadSummaryRefreshForTesting = { unreadRefreshEntered = true }
        defer { appState.beforeUnreadSummaryRefreshForTesting = nil }
        appState.scheduleAccountUnreadSummaryRefresh()
        await appState.refreshAccountUnreadSummaries()
        #expect(!unreadRefreshEntered)
        #expect(!appState.hasPendingUnreadSummaryRefreshForTesting)

        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
        await appState.catchUpAfterForegroundActivation()
        appState.scheduleNativePushRegistrationIfEnabled()
        await appState.syncNativePushRegistrationIfEnabled()
        appState.startReadyForegroundMaintenance()
        #expect(catchUpCalls == 0)
        #expect(connectivityRestoredCalls == 0)
        #expect(!appState.notificationSubscriptionActive)

        await #expect(throws: ForegroundRuntimeMutationError.self) {
            try await appState.removeUnlinkedAccount(accountRef: account.accountIdHex)
        }
        #expect(appState.deviceLinks.unlinkedNotice == nil)

        appState.erasureState.complete()
        await appState.activateAccount(account.label)
        #expect(appState.activeAccountRef == account.label)
        appState.presentNotification(route: route)
        #expect(appState.pendingChatId == hex("11"))

        await stopReadyRuntime(appState)
    }

    @Test func pendingErasureRecoveryBlocksNotificationActions() async throws {
        let rebuildCount = Mutex(0)
        let scheduledFailureNotifications = Mutex(0)
        let closeEntered = TestLatch()
        let closeRelease = TestLatch()
        defer { closeRelease.signal() }
        let shouldParkClose = Mutex(false)
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .denied },
            notificationRequestScheduler: { _ in
                scheduledFailureNotifications.withLock { $0 += 1 }
            }
        )
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: notifications,
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                rebuildCount.withLock { $0 += 1 }
                return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            },
            runtimeCloser: { client in
                if shouldParkClose.withLock({ $0 }) {
                    shouldParkClose.withLock { $0 = false }
                    closeEntered.signal()
                    await closeRelease.hold()
                }
                try await client.marmot.shutdownAndClose()
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let account = try await appState.createIdentity()
        let route = LocalNotificationRoute(
            accountRef: account.label,
            groupIdHex: hex("22"),
            notificationKey: "pending-erasure-action",
            messageIdHex: "msg-2"
        )

        // 1. Mid-wait race: `startRuntimeForNotificationAction()` has no entry
        // guard, so it awaits the parked background suspension first; erasure
        // recovery begins while the suspension is still parked, and the
        // post-wait guard rejects without constructing an ephemeral runtime.
        shouldParkClose.withLock { $0 = true }
        let suspension = appState.startRuntimeSuspension()
        try await closeEntered.wait()

        let leaseStarted = TestLatch()
        let leaseFinished = TestLatch()
        let waitingLeaseTask = Task { @MainActor () -> NotificationActionRuntimeLease in
            defer { leaseFinished.signal() }
            leaseStarted.signal()
            return try await appState.runtimeLifecycle.startRuntimeForNotificationAction()
        }
        try await leaseStarted.wait()
        // `waitingLeaseTask` runs on the MainActor: once `leaseStarted` fires,
        // `startRuntimeForNotificationAction()` has already entered its suspension
        // wait before returning control to this test task.
        appState.erasureState.begin()
        appState.erasureState.failed()
        #expect(!leaseFinished.isSignalled)

        closeRelease.signal()
        await suspension.value

        await #expect(throws: NotificationActionError.runtimeUnavailable) {
            _ = try await waitingLeaseTask.value
        }
        #expect(rebuildCount.withLock { $0 } == 0)

        // 2. While suspended in background with recovery pending, Reply, Mark Read,
        // rejectedReply, and direct lease requests must neither open an ephemeral
        // runtime nor schedule a failure notification referencing the wiped route.
        await appState.performNotificationAction(.reply(route, text: "stale"))
        await appState.performNotificationAction(.markRead(route, messageIdHex: "msg-2"))
        await appState.performNotificationAction(.rejectedReply(route, text: "stale"))
        await #expect(throws: NotificationActionError.runtimeUnavailable) {
            _ = try await appState.runtimeLifecycle.startRuntimeForNotificationAction()
        }
        #expect(rebuildCount.withLock { $0 } == 0)
        #expect(scheduledFailureNotifications.withLock { $0 } == 0)

        // 3. Even with a live foreground client open for recovery, Reply, Mark Read,
        // and direct lease requests stay blocked until erasure completes.
        await appState.startForegroundActivation().value
        #expect(rebuildCount.withLock { $0 } == 1)
        #expect(appState.client != nil)
        await appState.performNotificationAction(.reply(route, text: "stale"))
        await appState.performNotificationAction(.markRead(route, messageIdHex: "msg-2"))
        await #expect(throws: NotificationActionError.runtimeUnavailable) {
            _ = try await appState.runtimeLifecycle.startRuntimeForNotificationAction()
        }
        #expect(scheduledFailureNotifications.withLock { $0 } == 0)

        await appState.startRuntimeSuspension().value
    }

    @Test func bootstrapWithPendingErasureRecoverySkipsAutoSelectionAndMaintenance() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let rootPath = try #require(seeded.appState.client).rootPath
        let relayUrls = try #require(seeded.appState.client).relayUrls
        let surviving = seeded.accounts[0]
        await stopReadyRuntime(seeded.appState)

        let erasureSuite = "BootstrapErasureRecovery.\(UUID().uuidString)"
        let erasureDefaults = try #require(UserDefaults(suiteName: erasureSuite))
        defer { erasureDefaults.removePersistentDomain(forName: erasureSuite) }
        AppDataErasureState(defaults: erasureDefaults).begin()

        let relaunched = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            erasureDefaults: erasureDefaults
        )
        relaunched.setAppSceneActive(true)
        await relaunched.bootstrap()

        #expect(relaunched.accounts.contains { $0.accountIdHex == surviving.accountIdHex })
        #expect(relaunched.activeAccountRef == nil)
        #expect(!relaunched.notificationSubscriptionActive)
        #expect(relaunched.erasureState.needsRecovery)
        #expect(relaunched.erasureState.shouldPresentRecovery(
            runtimeReady: relaunched.canUseRuntimeForLocalForegroundWork
        ))

        await stopReadyRuntime(relaunched)
    }

    @Test func bootstrapWhileSuspendedInBackgroundDoesNotReopenSQLCipher() async throws {
        let rebuildCount = Mutex(0)
        let factory: RuntimeLifecycle.RuntimeClientFactory = { rootPath, relayUrls, cursorPersistence, telemetryConfig in
            rebuildCount.withLock { $0 += 1 }
            return try await RuntimeLifecycle.defaultRuntimeClientFactory(
                rootPath: rootPath,
                relayUrls: relayUrls,
                cursorPersistence: cursorPersistence,
                telemetryConfig: telemetryConfig
            )
        }
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: factory
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        await appState.startRuntimeSuspension().value

        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)

        await appState.bootstrap()

        #expect(rebuildCount.withLock { $0 } == 0)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
    }

    @Test func foregroundReturnDuringExplicitBootstrapTeardownRebuildsRuntime() async throws {
        let pauseNextRefresh = Mutex(false)
        let checkpoint = AsyncTestCheckpoint()
        let reads = AccountRefreshReadsStub()
        reads.beforeListAccounts = {
            guard pauseNextRefresh.withLock({ $0 }) else { return }
            pauseNextRefresh.withLock { $0 = false }
            await checkpoint.pause()
        }
        let appState = try testAppState(refreshReads: reads)
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(appState.phase == .onboarding)

        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)
        appState.setAppSceneActive(true)
        pauseNextRefresh.withLock { $0 = true }

        let restartTask = Task { @MainActor in
            await appState.bootstrap()
        }
        await checkpoint.waitUntilPaused()

        appState.setAppSceneActive(false)
        await checkpoint.release()
        await restartTask.value

        #expect(appState.phase == .onboarding)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await appState.startForegroundActivation().value

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)
        #expect(appState.canUseRuntimeForLocalForegroundWork)

        await appState.startRuntimeSuspension().value
    }

    @Test func backgroundSuspensionDuringExplicitBootstrapAwaitsStartupAndClosesStorage() async throws {
        let pauseReplacementMake = Mutex(false)
        let makeEntered = TestLatch()
        let makeRelease = TestLatch()
        let replacementMarmot = Mutex<Marmot?>(nil)
        let initialClient = try ownedTestClient()
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeClientFactory: { rootPath, relayUrls, cursorPersistence, telemetryConfig in
                let built = try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: rootPath,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
                if pauseReplacementMake.withLock({ $0 }) {
                    pauseReplacementMake.withLock { $0 = false }
                    replacementMarmot.withLock { $0 = built.marmot }
                    makeEntered.signal()
                    await makeRelease.hold()
                }
                return built
            }
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(appState.phase == .onboarding)

        await appState.startRuntimeSuspension().value
        #expect(appState.phase == .onboarding)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)

        appState.setAppSceneActive(true)
        pauseReplacementMake.withLock { $0 = true }
        let restartTask = Task { @MainActor in
            await appState.bootstrap()
        }
        try await makeEntered.wait()
        let openedMarmot = try #require(replacementMarmot.withLock { $0 })
        #expect(!openedMarmot.storageIsClosed())

        let waitingForBootstrap = TestLatch()
        appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = { waitKind, isWaiting in
            if waitKind == .bootstrap, isWaiting {
                waitingForBootstrap.signal()
            }
        }
        defer { appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = nil }

        var suspensionFinished = false
        let suspensionTask = Task { @MainActor in
            await appState.startRuntimeSuspension().value
            suspensionFinished = true
        }
        try await waitingForBootstrap.wait()
        #expect(!suspensionFinished)

        makeRelease.signal()
        await suspensionTask.value
        await restartTask.value

        #expect(suspensionFinished)
        #expect(openedMarmot.storageIsClosed())
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
    }

    @Test func runtimeEventsGenerationIsSuppressedWhileErasureRecoveryIsPending() async throws {
        let initialClient = try ownedTestClient()
        let rootPath = initialClient.rootPath
        let relayUrls = initialClient.relayUrls
        let appState = try ownedAppState(
            client: initialClient,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )
        appState.erasureState.begin()
        appState.erasureState.failed()
        #expect(appState.erasureState.blocksNormalAccountActivation)

        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(appState.client != nil)
        #expect(appState.runtimeEventsGeneration == nil)

        appState.erasureState.complete()
        #expect(appState.runtimeEventsGeneration == appState.runtimeGeneration)

        // Seed a real account on disk, then relaunch into pending erasure
        // recovery reporting that profile as unlinked: `refreshAccounts` must
        // not queue the Device Unlinked alert and `removeUnlinkedAccount` must
        // refuse while recovery is pending.
        let surviving = try await appState.createIdentity()
        await appState.startRuntimeSuspension().value

        let unlinkedSummary = AccountSummaryFfi(
            label: surviving.label,
            accountIdHex: surviving.accountIdHex,
            localSigning: true,
            externalSigning: false,
            signedOut: true,
            running: false,
            unlinked: true
        )
        let unlinkedReads = AccountRefreshReads(
            listAccounts: { _ in [unlinkedSummary] },
            onboardingSnapshot: { _, _ in nil }
        )
        let unlinkedAppState = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            accountRefreshReads: unlinkedReads
        )
        unlinkedAppState.erasureState.begin()
        unlinkedAppState.erasureState.failed()
        unlinkedAppState.setAppSceneActive(true)
        await unlinkedAppState.bootstrap()
        #expect(unlinkedAppState.deviceLinks.unlinkedNotice == nil)
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            try await unlinkedAppState.removeUnlinkedAccount(accountRef: unlinkedSummary.accountIdHex)
        }
        unlinkedAppState.erasureState.complete()
        try await unlinkedAppState.refreshAccounts(refreshUnreadSummaries: false)
        #expect(unlinkedAppState.deviceLinks.unlinkedNotice?.accountIdHex == unlinkedSummary.accountIdHex)

        await unlinkedAppState.startRuntimeSuspension().value
    }

    @Test func refreshAccountsSweepsUnlinkedAccountExcludedByCheckpointError() async throws {
        let unlinkedId = hex("cc")
        let removedDelivered = Mutex<[String]>([])
        let swept = TestLatch()
        let notifications = AppNotifications.test(
            authorizationStatusProvider: { .authorized },
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: {
                [
                    DeliveredNotificationDescriptor(
                        identifier: "unlinked-checkpoint-err",
                        route: LocalNotificationRoute(
                            accountRef: "carol",
                            groupIdHex: hex("30"),
                            notificationKey: "k-carol",
                            messageIdHex: nil
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: unlinkedId
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { _ in },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
                swept.signal()
            }
        )

        let unlinkedSummary = AccountSummaryFfi(
            label: "carol",
            accountIdHex: unlinkedId,
            localSigning: true,
            externalSigning: false,
            signedOut: true,
            running: false,
            unlinked: true
        )
        let reads = AccountRefreshReads(
            listAccounts: { _ in [unlinkedSummary] },
            onboardingSnapshot: { _, _ in
                struct CheckpointError: Error {}
                throw CheckpointError()
            }
        )

        try await withTestClient { client in
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: reads
            )

            try await appState.refreshAccounts(refreshUnreadSummaries: false)

            // Excluded from readyAccounts because checkpoint inspection failed, yet still swept.
            #expect(appState.accounts.isEmpty)
            #expect(appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "carol"))
            try await swept.wait()
            #expect(removedDelivered.withLock { $0 } == ["unlinked-checkpoint-err"])
        }
    }

    @Test func refreshAccountsSweepsUnlinkedNotificationsDuringPendingErasureRecovery() async throws {
        let unlinkedId = hex("dd")
        let removedDelivered = Mutex<[String]>([])
        let swept = TestLatch()
        let notifications = AppNotifications.test(
            authorizationStatusProvider: { .authorized },
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: {
                [
                    DeliveredNotificationDescriptor(
                        identifier: "unlinked-erasure-recovery",
                        route: LocalNotificationRoute(
                            accountRef: "dave",
                            groupIdHex: hex("40"),
                            notificationKey: "k-dave",
                            messageIdHex: nil
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: unlinkedId
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { _ in },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
                swept.signal()
            }
        )

        let unlinkedSummary = AccountSummaryFfi(
            label: "dave",
            accountIdHex: unlinkedId,
            localSigning: true,
            externalSigning: false,
            signedOut: true,
            running: false,
            unlinked: true
        )
        let reads = AccountRefreshReads(
            listAccounts: { _ in [unlinkedSummary] },
            onboardingSnapshot: { _, _ in nil }
        )

        try await withTestClient { client in
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: reads
            )
            appState.erasureState.begin()
            appState.erasureState.failed()
            #expect(appState.blocksAccountWork)

            try await appState.refreshAccounts(refreshUnreadSummaries: false)

            // Unlinked notifications are still swept during pending erasure recovery,
            // while the Device Unlinked reminder remains suppressed until erasure finishes.
            #expect(appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "dave"))
            #expect(appState.deviceLinks.unlinkedNotice == nil)
            try await swept.wait()
            #expect(removedDelivered.withLock { $0 } == ["unlinked-erasure-recovery"])
        }
    }

    @Test func refreshAccountsSweepsUnlinkedAccountBeforeRethrowingTransientReadinessFailure() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let created = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account
            let unlinkedId = created.accountIdHex
            let unlinkedLabel = created.label
            let removedDelivered = Mutex<[String]>([])
            let swept = TestLatch()
            let notifications = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: {
                    [
                        DeliveredNotificationDescriptor(
                            identifier: "unlinked-transient-err",
                            route: LocalNotificationRoute(
                                accountRef: unlinkedLabel,
                                groupIdHex: hex("50"),
                                notificationKey: "k-erin",
                                messageIdHex: nil
                            ),
                            isMessageNotification: true,
                            isActionFailure: false,
                            accountIdHex: unlinkedId
                        ),
                    ]
                },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                    swept.signal()
                }
            )

            let unlinkedSummary = AccountSummaryFfi(
                label: unlinkedLabel,
                accountIdHex: unlinkedId,
                localSigning: created.localSigning,
                externalSigning: created.externalSigning,
                signedOut: true,
                running: false,
                unlinked: true
            )
            let reads = AccountRefreshReads(
                listAccounts: { _ in [unlinkedSummary] },
                onboardingSnapshot: { _, _ in
                    throw MarmotKitError.StorageBusy(details: "transient startup lock")
                }
            )

            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: reads
            )

            do {
                try await appState.refreshAccounts(refreshUnreadSummaries: false)
                Issue.record("Expected transient startup readiness error to be rethrown")
            } catch let error as MarmotKitError {
                guard case .StorageBusy = error else {
                    Issue.record("Unexpected MarmotKitError: \(error)")
                    return
                }
            }

            // Account/setup routing remains uncommitted, while the observed unlinked
            // account is marked and swept so exhausted retries cannot leave stale alerts.
            #expect(appState.accounts.isEmpty)
            #expect(appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: unlinkedLabel))
            try await swept.wait()
            #expect(removedDelivered.withLock { $0 } == ["unlinked-transient-err"])
        }
    }

    @Test func refreshAccountsSkipsUnlinkedSweepOnTransientReadinessFailureWhenSuperseded() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let created = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account
            let unlinkedId = created.accountIdHex
            let unlinkedLabel = created.label
            let removedDelivered = Mutex<[String]>([])
            let snapshotEntered = TestLatch()
            let snapshotRelease = TestLatch()
            defer { snapshotRelease.signal() }

            let notifications = AppNotifications.test(
                authorizationStatusProvider: { .authorized },
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: {
                    [
                        DeliveredNotificationDescriptor(
                            identifier: "unlinked-superseded-err",
                            route: LocalNotificationRoute(
                                accountRef: unlinkedLabel,
                                groupIdHex: hex("51"),
                                notificationKey: "k-frank",
                                messageIdHex: nil
                            ),
                            isMessageNotification: true,
                            isActionFailure: false,
                            accountIdHex: unlinkedId
                        ),
                    ]
                },
                pendingNotificationRequestsRemover: { _ in },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                }
            )

            let unlinkedSummary = AccountSummaryFfi(
                label: unlinkedLabel,
                accountIdHex: unlinkedId,
                localSigning: created.localSigning,
                externalSigning: created.externalSigning,
                signedOut: true,
                running: false,
                unlinked: true
            )
            let reads = AccountRefreshReads(
                listAccounts: { _ in [unlinkedSummary] },
                onboardingSnapshot: { _, _ in
                    snapshotEntered.signal()
                    await snapshotRelease.hold()
                    throw MarmotKitError.StorageBusy(details: "transient startup lock")
                }
            )

            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountRefreshReads: reads
            )

            let refreshTask = Task { @MainActor in
                try await appState.refreshAccounts(refreshUnreadSummaries: false)
            }
            try await snapshotEntered.wait()

            // A new sign-in begins while the older refresh is awaiting storage.
            appState.pendingAccountSetup = AccountSetupModel(
                snapshot: OnboardingSnapshotFfi(
                    accountIdHex: unlinkedId,
                    recoveryEpoch: nil,
                    revision: 1,
                    ready: false,
                    steps: [],
                    proposal: nil,
                    singleDeviceNotice: nil,
                    cancellationPending: false
                )
            )
            snapshotRelease.signal()

            do {
                try await refreshTask.value
                Issue.record("Expected transient startup readiness error to be rethrown")
            } catch let error as MarmotKitError {
                guard case .StorageBusy = error else {
                    Issue.record("Unexpected MarmotKitError: \(error)")
                    return
                }
            }

            #expect(!appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: unlinkedLabel))
            #expect(removedDelivered.withLock { $0 }.isEmpty)
        }
    }

    @Test func interruptedImportStaysGatedWithoutRestoringSetup() async throws {
        let appState = try testAppState()
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let summary = try await appState.importIdentity(TestKeys.randomNsec())
        let setup = try #require(appState.pendingAccountSetup)
        #expect(setup.accountID == summary.accountIdHex)
        #expect(!setup.snapshot.ready)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.accounts.isEmpty)
        #expect(!appState.notificationSubscriptionActive)

        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)
        appState.pendingAccountSetup = nil
        appState.setAppSceneActive(true)
        await appState.startForegroundActivation().value
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.accountSetupSnapshots.contains { $0.accountIdHex == summary.accountIdHex })
        #expect(appState.accounts.isEmpty)
        #expect(!appState.notificationSubscriptionActive)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func pendingSecondImportDoesNotActivateOverExistingAccount() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let active = appState.activeAccountRef
        _ = try await appState.importIdentity(TestKeys.randomNsec())
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        #expect(appState.pendingAccountSetup != nil)
        #expect(appState.activeAccountRef == active)
        #expect(appState.accounts.count == 1)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func accountRefreshStartedBeforeImportCannotDiscardItsNewSetup() async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let active = appState.activeAccountRef
        let maintenance = appState.beginForegroundMaintenanceCancellation()
        for task in maintenance.mutationFollowups { await task.value }
        let checkpoint = AsyncTestCheckpoint()
        defer { Task { await checkpoint.release() } }
        reads.beforeOnboardingSnapshot = { _ in await checkpoint.pause() }
        let refresh = Task { try await appState.refreshAccounts(refreshUnreadSummaries: false) }
        await checkpoint.waitUntilPaused()
        reads.beforeOnboardingSnapshot = nil
        _ = try await appState.importIdentity(TestKeys.randomNsec())
        let imported = try #require(appState.pendingAccountSetup)
        await checkpoint.release()
        try await refresh.value
        #expect(appState.pendingAccountSetup === imported)
        #expect(appState.activeAccountRef == active)
        #expect(appState.accounts.count == 1)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func openChatsKeepsSetupWhenItsAccountIsExcludedAndCanRetry() async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let maintenance = appState.beginForegroundMaintenanceCancellation()
        for task in maintenance.mutationFollowups { await task.value }
        let completed = OnboardingSnapshotFfi(
            accountIdHex: account.accountIdHex, recoveryEpoch: nil, revision: 1, ready: true, steps: [],
            proposal: nil, singleDeviceNotice: nil, cancellationPending: false
        )
        let model = AccountSetupModel(snapshot: completed)
        await model.connect(CompletedAccountSetupTestClient(snapshot: completed))
        try await eventually { model.canFinish }
        try #require(model.canFinish)
        appState.activeAccountRef = nil
        appState.setPhase(.onboarding)
        appState.signInAttempts.begin(account.accountIdHex)
        appState.pendingAccountSetup = model
        appState.isAccountSetupPresented = true
        reads.beforeOnboardingSnapshot = { accountID in
            if accountID == account.accountIdHex { throw CocoaError(.fileReadCorruptFile) }
        }

        await appState.finishAccountSetup()

        #expect(appState.pendingAccountSetup === model)
        #expect(appState.isAccountSetupPresented)
        #expect(appState.signInAttempts.accountIDs.contains(account.accountIdHex))
        #expect(appState.accounts.isEmpty)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.phase == .onboarding)
        #expect(model.errorMessage != nil)
        #expect(!model.canFinish)
        #expect(!appState.isFinishingAccountSetup)

        reads.beforeOnboardingSnapshot = nil
        await model.connect(CompletedAccountSetupTestClient(snapshot: completed))
        try await eventually { model.canFinish }
        try #require(model.canFinish)
        await appState.finishAccountSetup()
        #expect(appState.pendingAccountSetup == nil)
        #expect(!appState.isAccountSetupPresented)
        #expect(!appState.signInAttempts.accountIDs.contains(account.accountIdHex))
        #expect(appState.activeAccountRef == account.label)
        #expect(appState.phase == .ready)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func olderRefreshCannotDiscardSetupRestoredAfterFinishFailure() async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let maintenance = appState.beginForegroundMaintenanceCancellation()
        for task in maintenance.mutationFollowups { await task.value }
        let completed = OnboardingSnapshotFfi(
            accountIdHex: account.accountIdHex, recoveryEpoch: nil, revision: 1, ready: true, steps: [],
            proposal: nil, singleDeviceNotice: nil, cancellationPending: false
        )
        let model = AccountSetupModel(snapshot: completed)
        await model.connect(CompletedAccountSetupTestClient(snapshot: completed))
        try await eventually { model.canFinish }
        try #require(model.canFinish)
        appState.signInAttempts.begin(account.accountIdHex)
        appState.pendingAccountSetup = model
        let checkpoint = AsyncTestCheckpoint()
        defer { Task { await checkpoint.release() } }
        reads.beforeOnboardingSnapshot = { _ in
            await checkpoint.pause()
            throw CocoaError(.fileReadCorruptFile)
        }
        let refresh = Task { try await appState.refreshAccounts(refreshUnreadSummaries: false) }
        await checkpoint.waitUntilPaused()
        reads.beforeListAccounts = { throw CocoaError(.fileReadCorruptFile) }
        await appState.finishAccountSetup()
        try #require(appState.pendingAccountSetup === model)
        reads.beforeListAccounts = nil
        reads.beforeOnboardingSnapshot = nil
        await checkpoint.release()
        try await refresh.value
        #expect(appState.pendingAccountSetup === model)
        #expect(appState.activeAccountRef == account.label)
        #expect(appState.signInAttempts.accountIDs.contains(account.accountIdHex))
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test(arguments: [false, true])
    func foregroundAccountRefreshRetriesAndReleasesFailedRuntime(exhaustRetries: Bool) async throws {
        let reads = AccountRefreshReadsStub()
        let appState = try ownedAppState(
            client: try ownedTestClient(), notifications: deniedNotifications(),
            accountDefaults: accountDefaults, runtimeRetrySleeper: { _ in },
            runtimeConstructionRetryPolicy: RuntimeConstructionRetryPolicy(delays: [.zero]),
            accountRefreshReads: reads.reads
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
        let generation = appState.runtimeGeneration
        var attempts = 0
        var retainedClient: MarmotClient?
        reads.beforeListAccounts = {
            attempts += 1
            retainedClient = appState.client
            if exhaustRetries || attempts == 1 { throw MarmotKitError.StorageBusy(details: "test contention") }
        }
        await appState.startForegroundActivation().value
        #expect(attempts == 2)
        if exhaustRetries {
            #expect(appState.client == nil)
            if case .failed = appState.phase {} else { Issue.record("Expected a recoverable startup failure") }
            reads.beforeListAccounts = nil
            // Keep the failed handle alive: Retry must still be able to reopen its root.
            #expect(retainedClient != nil)
            await appState.bootstrap()
        }
        #expect(appState.phase == .onboarding)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration > generation)
        #expect(appState.client != nil)
        reads.beforeListAccounts = nil
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test(arguments: [
        MarmotKitError.Runtime(details: "test checkpoint"),
        .Io(details: "test checkpoint"), .StorageClosed(details: "test checkpoint"),
        .SecretNotFound(details: "test checkpoint"), .OnboardingActionUnavailable,
        .AccountSetupRecoveryRequired,
    ])
    func unreadableCheckpointOnlyGatesItsOwnIdentity(error: MarmotKitError) async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let healthy = seeded.accounts[0]
        let broken = try await appState.importIdentity(TestKeys.randomNsec())
        reads.beforeOnboardingSnapshot = { accountID in
            if accountID == broken.accountIdHex { throw error }
        }
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        #expect(appState.accounts.map(\.accountIdHex) == [healthy.accountIdHex])
        #expect(appState.activeAccountRef == healthy.label)
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.accountSetupSnapshots.isEmpty)
        await appState.activateAccount(broken.label)
        #expect(appState.activeAccountRef == healthy.label)
        let durable = try await appState.client?.listAccounts()
        #expect(durable?.count == 2)

        // The failed read must not delete or reset the durable checkpoint.
        reads.beforeOnboardingSnapshot = nil
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.accountSetupSnapshots.contains { $0.accountIdHex == broken.accountIdHex && !$0.ready })
        #expect(appState.accounts.map(\.accountIdHex) == [healthy.accountIdHex])
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test(arguments: [false, true])
    func unreadableCheckpointDoesNotBlockLaunchResumeSignInOrSetupCompletion(healthyAvailable: Bool) async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let original = seeded.appState
        let healthy = seeded.accounts[0]
        let broken = try await original.importIdentity(TestKeys.randomNsec())
        let root = try #require(original.client?.rootPath)
        let relays = try #require(original.client?.relayUrls)
        original.setAppSceneActive(false)
        await original.startRuntimeSuspension().value
        accountDefaults.set(broken.label, forKey: AccountStore.activeAccountKey)
        let reads = AccountRefreshReadsStub()
        let appState = try ownedAppState(
            client: try reopenedClient(rootPath: root, relayUrls: relays),
            notifications: deniedNotifications(), accountDefaults: accountDefaults,
            accountRefreshReads: reads.reads
        )
        reads.beforeOnboardingSnapshot = { accountID in
            if !healthyAvailable || accountID == broken.accountIdHex {
                throw MarmotKitError.OnboardingActionUnavailable
            }
        }
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(appState.phase == (healthyAvailable ? .ready : .onboarding))
        #expect(appState.activeAccountRef == (healthyAvailable ? healthy.label : nil))
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.client != nil)

        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
        appState.setAppSceneActive(true)
        await appState.startForegroundActivation().value
        #expect(appState.phase == (healthyAvailable ? .ready : .onboarding))
        #expect(appState.activeAccountRef == (healthyAvailable ? healthy.label : nil))
        #expect(appState.canUseRuntimeForLocalForegroundWork)
        if !healthyAvailable {
            #expect(appState.accounts.isEmpty)
            #expect(appState.accountSetupSnapshots.isEmpty)
            reads.beforeOnboardingSnapshot = nil
            try await appState.refreshAccounts(refreshUnreadSummaries: false)
            #expect(appState.accounts.map(\.accountIdHex) == [healthy.accountIdHex])
            #expect(appState.pendingAccountSetup == nil)
            appState.setAppSceneActive(false)
            await appState.startRuntimeSuspension().value
            return
        }
        #expect(await appState.signOut())
        #expect(appState.accounts.first?.signedOut == true)
        await appState.activateAccount(healthy.label)
        #expect(appState.activeAccountRef == healthy.label)
        #expect(appState.accounts.first?.signedOut == false)

        // Model the completed checklist for a real, ready local identity.
        let completed = OnboardingSnapshotFfi(
            accountIdHex: healthy.accountIdHex, recoveryEpoch: nil, revision: 1, ready: true, steps: [],
            proposal: nil, singleDeviceNotice: nil, cancellationPending: false
        )
        let model = AccountSetupModel(snapshot: completed)
        await model.connect(CompletedAccountSetupTestClient(snapshot: completed))
        try await eventually { model.canFinish }
        #expect(model.canFinish)
        appState.activeAccountRef = nil
        appState.setPhase(.onboarding)
        appState.pendingAccountSetup = model
        await appState.finishAccountSetup()
        #expect(appState.phase == .ready)
        #expect(appState.activeAccountRef == healthy.label)
        #expect(appState.pendingAccountSetup == nil)
        #expect(model.errorMessage == nil)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test(arguments: [false, true])
    func unreadableIdentityCannotStaySelectedOrBeActivatedAfterSignIn(signIn: Bool) async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        if signIn { #expect(await appState.signOut()) }
        reads.beforeOnboardingSnapshot = { _ in
            throw MarmotKitError.Runtime(details: "test checkpoint")
        }
        if signIn {
            await appState.activateAccount(account.label)
        } else {
            try await appState.refreshAccounts(refreshUnreadSummaries: false)
        }
        #expect(appState.accounts.isEmpty)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.client != nil)
        #expect(RootPresentation.resolve(phase: appState.phase, activeAccountRef: nil) == (signIn ? .onboarding : .profileSelection))
        reads.beforeOnboardingSnapshot = nil
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        await appState.activateAccount(account.label)
        #expect(appState.activeAccountRef == account.label)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test(arguments: [
        MarmotKitError.RuntimeBusy,
        .StorageBusy(details: "test contention"), .KeystoreUnavailable(details: "test contention"),
    ])
    func transientCheckpointFailureStillRetriesAtLaunchAndResume(error: MarmotKitError) async throws {
        let reads = AccountRefreshReadsStub()
        let seedClient = try ownedTestClient()
        do {
            try await seedClient.startRuntime()
            _ = try await seedClient.marmot.createIdentityWithProfile(
                defaultRelays: seedClient.relayUrls, bootstrapRelays: seedClient.relayUrls
            )
        } catch {
            try? await seedClient.marmot.shutdownAndClose()
            throw error
        }
        // Cold launch must not restart a live runtime while its setup worker writes the journal.
        try await seedClient.marmot.shutdownAndClose()
        let appState = try ownedAppState(
            client: try TestRuntimeScope.own(seedClient.freshRuntime()), notifications: deniedNotifications(),
            accountDefaults: accountDefaults, runtimeRetrySleeper: { _ in },
            runtimeConstructionRetryPolicy: RuntimeConstructionRetryPolicy(delays: [.zero]),
            accountRefreshReads: reads.reads
        )
        var attempts = 0
        reads.beforeOnboardingSnapshot = { _ in
            attempts += 1
            if attempts == 1 { throw error }
        }
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        #expect(attempts == 2)
        #expect(appState.phase == .ready)
        #expect(appState.accounts.count == 1)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
        attempts = 0
        appState.setAppSceneActive(true)
        await appState.startForegroundActivation().value
        #expect(attempts == 2)
        #expect(appState.phase == .ready)
        #expect(appState.accounts.count == 1)
        #expect(appState.canUseRuntimeForLocalForegroundWork)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func cancelledCheckpointRefreshKeepsTheLastCompleteProjection() async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let originalIDs = appState.accounts.map(\.accountIdHex)
        reads.beforeOnboardingSnapshot = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            try await appState.refreshAccounts(refreshUnreadSummaries: false)
        }
        #expect(appState.accounts.map(\.accountIdHex) == originalIDs)
        #expect(appState.activeAccountRef == seeded.accounts[0].label)
        #expect(appState.pendingAccountSetup == nil)
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func refreshDoesNotSelectAnotherUnfinishedIdentity() async throws {
        let appState = try testAppState()
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        let first = try await appState.importIdentity(TestKeys.randomNsec())
        let second = try await appState.importIdentity(TestKeys.randomNsec())
        let client = try #require(appState.client)
        try await client.marmot.removeAccount(accountRef: second.accountIdHex)
        try await appState.refreshAccounts(refreshUnreadSummaries: false)
        #expect(appState.pendingAccountSetup == nil)
        #expect(appState.accountSetupSnapshots.map(\.accountIdHex) == [first.accountIdHex])
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value
    }

    @Test func bootstrapWithoutAccountsClearsPersistedActiveAccountRef() async throws {
        accountDefaults.set("legacy-darkmatter-account", forKey: AccountStore.activeAccountKey)
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )

        await appState.bootstrap()

        #expect(appState.phase == .onboarding)
        #expect(appState.accounts.isEmpty)
        #expect(appState.activeAccountRef == nil)
        #expect(accountDefaults.string(forKey: AccountStore.activeAccountKey) == nil)
    }

    @Test func concurrentBootstrapCallsShareOneInFlightRun() async throws {
        let appState = try testAppState()

        async let first: Void = appState.bootstrap()
        async let second: Void = appState.bootstrap()
        await first
        await second

        #expect(appState.phase == .onboarding)
        #expect(appState.accounts.isEmpty)
    }

    @Test func coldBootstrapBecomesReadyBeforeUnreadSummaryRefreshCompletes() async throws {
        resetPersistedActiveAccountRef()
        var originalClient: MarmotClient? = try ownedTestClient()
        let originalRootPath = originalClient!.rootPath
        let originalRelayUrls = originalClient!.relayUrls
        let original = try ownedAppState(
            client: originalClient!,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )
        await original.bootstrap()
        _ = try await original.createIdentity()
        await stopReadyRuntime(original)
        originalClient = nil

        let timings = HostPerformanceRecorderStub()
        let relaunched = try ownedAppState(
            client: try reopenedClient(
                rootPath: originalRootPath,
                relayUrls: originalRelayUrls
            ),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            hostPerformanceRecorder: timings.recorder
        )
        relaunched.setAppSceneActive(true)
        let checkpoint = AsyncTestCheckpoint()
        relaunched.beforeUnreadSummaryRefreshForTesting = {
            await checkpoint.pause()
        }
        var splashReadySuccesses = 0
        var phaseWhenSplashReadyWasRecorded: AppState.Phase?
        timings.onRecord = { operation, _, outcome in
            if case .splashReady = operation, case .success = outcome {
                splashReadySuccesses += 1
                phaseWhenSplashReadyWasRecorded = relaunched.phase
            }
        }

        let bootstrap = Task { @MainActor in
            await relaunched.bootstrap()
        }
        await checkpoint.waitUntilPaused()

        #expect(relaunched.phase == .ready)
        #expect(!relaunched.accounts.isEmpty)
        #expect(splashReadySuccesses == 1)
        #expect(phaseWhenSplashReadyWasRecorded == .ready)

        await checkpoint.release()
        await bootstrap.value
        await relaunched.drainUnreadSummaryRefresh()
        #expect(splashReadySuccesses == 1)
        relaunched.beforeUnreadSummaryRefreshForTesting = nil
        timings.onRecord = nil
        await stopReadyRuntime(relaunched)
    }

    @Test func combinedUsageConsentPersistsWithoutChangingAuditOrRuntime() async throws {
        let appState = try testAppState()
        await appState.bootstrap()
        _ = try await appState.createIdentity()

        let generation = appState.runtimeGeneration
        let auditBefore = try await appState.auditLogSettings()

        let saved = try await appState.saveUsageDiagnosticsConsent(false)

        #expect(saved.settings.decision == .declined)
        #expect(try await appState.auditLogSettings() == auditBefore)
        #expect(appState.runtimeGeneration == generation)
        let maybeReloaded = try await appState.deviceDiagnosticsSnapshot()
        let reloaded = try #require(maybeReloaded)
        #expect(reloaded.settings.decision == .declined)

        await stopReadyRuntime(appState)
    }

    @Test func suspendedRuntimeTelemetryBuildConfigUsesCachedFallback() async throws {
        let fallback = TelemetryBuildConfig(
            otlpEndpoint: "https://cached.example/v1/metrics",
            bearerToken: "cached-token",
            auditLogBearerToken: "cached-audit-token",
            deploymentEnvironment: "test",
            serviceVersion: "cached-version",
            osVersion: "cached-os",
            deviceModelIdentifier: "cached-device"
        )
        let appState = try testAppState(suspendedRuntimeTelemetryBuildConfig: fallback)

        await appState.bootstrap()
        _ = try await appState.createIdentity()
        #expect(appState.telemetryBuildConfig != fallback)

        await appState.startRuntimeSuspension().value

        #expect(appState.client == nil)
        #expect(appState.telemetryBuildConfig == fallback)
        #expect(appState.telemetryBuildConfig == fallback)
    }

    @Test func createIdentityFromOnboardingStartsNotificationSubscription() async throws {
        let appState = try testAppState()
        await appState.bootstrap()

        #expect(appState.phase == .onboarding)
        #expect(!appState.notificationSubscriptionActive)

        try await appState.createIdentity()

        #expect(appState.phase == .ready)
        #expect(appState.notificationSubscriptionActive)

        await stopReadyRuntime(appState)
    }

    @Test func profileSetupCreationDefersOnboardingCompletionUntilExplicitActivation() async throws {
        let appState = try testAppState()
        await appState.bootstrap()

        let creation = try await appState.createIdentityForProfileSetup()
        let summary = creation.account

        #expect(appState.phase == .onboarding)
        #expect(appState.activeAccount == nil)
        #expect(!appState.notificationSubscriptionActive)

        await appState.completeIdentityProfileSetup(summary)

        #expect(appState.phase == .ready)
        #expect(appState.activeAccount?.label == summary.label)
        #expect(appState.notificationSubscriptionActive)

        await stopReadyRuntime(appState)
    }

    /// MDK answers a second creation with the profile it is still setting up.
    /// The app's own list leaves that one out until its setup is finished, and
    /// two creations at once would both be too early to find it in MDK's.
    @Test func aProfileThatIsStillBeingSetUpIsNeverReturnedAsANewOne() async throws {
        let appState = try testAppState()
        await appState.bootstrap()
        func create(_ name: String) -> Task<IdentityCreationResultFfi, Error> {
            let profile = UserProfileMetadataFfi(name: name, displayName: name, about: nil, picture: nil,
                                                 banner: nil, nip05: nil, lud16: nil)
            return Task { try await appState.createIdentityForProfileSetup(initialProfile: profile) }
        }
        let creations = [create("Mine"), create("Johnny Appleseed")]
        let mine = try await creations[0].value.account
        await #expect(throws: MarmotKitError.AccountSetupRetryRequired) { try await creations[1].value }
        #expect(appState.accounts.isEmpty)
        await #expect(throws: MarmotKitError.AccountSetupRetryRequired) { try await create("Johnny Appleseed").value }

        let client = try appState.currentMarmotClient()
        #expect(try await client.listAccounts().map(\.label) == [mine.label])
        #expect(try await client.userProfileForEditing(accountIdHex: mine.accountIdHex)?.name == "Mine")

        await appState.startRuntimeSuspension().value
    }

    @Test func identityActivationReturnsBeforeNotificationDefaultsFinish() async throws {
        let checkpoint = AsyncTestCheckpoint()
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: {
                await checkpoint.pause()
                return false
            },
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: {}
        )
        let appState = try testAppState(notifications: notifications)
        await appState.bootstrap()
        let creation = try await appState.createIdentityForProfileSetup()
        let summary = creation.account

        await appState.completeIdentityProfileSetup(summary)

        #expect(appState.phase == .ready)
        #expect(appState.activeAccount?.label == summary.label)
        await checkpoint.waitUntilPaused()

        await checkpoint.release()
        await stopReadyRuntime(appState)
    }

    @Test func createIdentityPublishesEngineDefaultPseudonymProfile() async throws {
        let appState = try testAppState()
        await appState.bootstrap()

        let account = try await appState.createIdentity()
        let client = try appState.currentMarmotClient()
        let projections = await client.profileProjections(for: [
            ProfileProjectionRequest(accountIdHex: account.accountIdHex, localAccountLabel: nil)
        ])
        let projection = try #require(projections[account.accountIdHex])
        let profile = try #require(projection.profile)
        let name = try #require(profile.name)
        let displayName = try #require(profile.displayName)

        #expect(name == displayName)
        #expect(projection.projectedName == displayName)
        #expect(name.split(separator: " ").count == 2)
        #expect(name.range(of: #"^[A-Z][A-Za-z]+ [A-Z][A-Za-z]+$"#, options: .regularExpression) != nil)

        await stopReadyRuntime(appState)
    }

    @Test func createIdentityDefaultsNotificationsOnWhenPermissionIsGranted() async throws {
        try await notificationDefaultsTestGate.withLock {
            var authorizationRequestCount = 0
            var remoteRegistrationRequestCount = 0
            let notifications = grantedNotifications(
                onAuthorizationRequest: {
                    authorizationRequestCount += 1
                },
                remoteNotificationRegistrar: {
                    remoteRegistrationRequestCount += 1
                }
            )
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            // Enabling native push is the notification-defaults follow-up's last write.
            try await eventually { await appState.notificationSettings(for: account.label)?.nativePushEnabled == true }

            let maybeSettings = await appState.notificationSettings(for: account.label)
            let settings = try #require(maybeSettings)
            #expect(settings.localNotificationsEnabled)
            #expect(settings.nativePushEnabled)
            #expect(authorizationRequestCount == 1)
            #expect(remoteRegistrationRequestCount >= 1)

            let marmot = try #require(appState.client?.marmot)
            _ = try? marmot.setLocalNotificationsEnabled(accountRef: account.label, enabled: false)
            _ = try? await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)
            _ = try? await marmot.clearPushRegistration(accountRef: account.label)
            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func createIdentityKeepsNotificationDefaultsOffWhenPermissionIsDenied() async throws {
        try await notificationDefaultsTestGate.withLock {
            var remoteRegistrationRequestCount = 0
            let notifications = deniedNotifications {
                remoteRegistrationRequestCount += 1
            }
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            // New accounts start with local notifications on; after a denied
            // request the follow-up writes them off and stops, with native push
            // still off, so nothing can register.
            try await eventually { await appState.notificationSettings(for: account.label)?.localNotificationsEnabled == false }

            let maybeSettings = await appState.notificationSettings(for: account.label)
            let settings = try #require(maybeSettings)
            #expect(!settings.localNotificationsEnabled)
            #expect(!settings.nativePushEnabled)
            #expect(remoteRegistrationRequestCount == 0)
            #expect(appState.phase == .ready)

            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func createIdentityKeepsNativePushEnabledWhenInitialRegistrationFails() async throws {
        try await notificationDefaultsTestGate.withLock {
            let notifications = grantedNotifications()
            // Oversized APNS token forces real MDK upsertPushRegistration validation to fail.
            notifications.recordDeviceToken(Data(repeating: 0xab, count: 5_000))
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            try await eventually {
                let settings = await appState.notificationSettings(for: account.label)
                return settings?.localNotificationsEnabled == true
                    && settings?.nativePushEnabled == true
                    && appState.activeToast?.title == L10n.string("Push registration failed")
            }
            #expect(await appState.pushRegistration(for: account.label) == nil)

            // Once a valid APNS token arrives, push registration recovers automatically.
            notifications.recordDeviceToken(Data([0xab, 0xcd]))
            try await eventually {
                await appState.pushRegistration(for: account.label) != nil
            }

            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func createIdentityResumesDefaultNotificationsAfterBackgroundSuspension() async throws {
        try await notificationDefaultsTestGate.withLock {
            let firstPromptEntered = TestLatch()
            let firstPromptHold = TestLatch()
            let firstPromptCancelled = TestLatch()
            let secondPromptEntered = TestLatch()
            let requestCount = Mutex(0)
            let notifications = AppNotifications.test(
                requestAuthorizationHandler: {
                    let attempt = requestCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if attempt == 1 {
                        firstPromptEntered.signal()
                        try await withTaskCancellationHandler {
                            try await firstPromptHold.wait()
                        } onCancel: {
                            firstPromptCancelled.signal()
                            firstPromptHold.signal()
                        }
                        try Task.checkCancellation()
                    }
                    secondPromptEntered.signal()
                    return true
                },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {}
            )
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            try await firstPromptEntered.wait()

            await appState.startRuntimeSuspension().value
            #expect(firstPromptCancelled.isSignalled)

            await appState.startForegroundActivation().value
            try await secondPromptEntered.wait()
            try await eventually {
                let settings = await appState.notificationSettings(for: account.label)
                return settings?.localNotificationsEnabled == true
                    && settings?.nativePushEnabled == true
                    && appState.pendingNotificationDefaults.accountRefs.isEmpty
            }

            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func createIdentityResumesDefaultNotificationsAfterColdRelaunch() async throws {
        try await notificationDefaultsTestGate.withLock {
            let firstPromptEntered = TestLatch()
            let firstPromptHold = TestLatch()
            let firstPromptCancelled = TestLatch()
            var client: MarmotClient? = try ownedTestClient()
            let rootPath = client!.rootPath
            let relayUrls = client!.relayUrls
            let initialNotifications = AppNotifications.test(
                requestAuthorizationHandler: {
                    firstPromptEntered.signal()
                    try await withTaskCancellationHandler {
                        try await firstPromptHold.wait()
                    } onCancel: {
                        firstPromptCancelled.signal()
                        firstPromptHold.signal()
                    }
                    try Task.checkCancellation()
                    return true
                },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {}
            )
            let appState = try ownedAppState(
                client: client!,
                notifications: initialNotifications,
                accountDefaults: accountDefaults
            )
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            try await firstPromptEntered.wait()

            await appState.startRuntimeSuspension().value
            #expect(firstPromptCancelled.isSignalled)
            #expect(appState.pendingNotificationDefaults.accountRefs == [account.label])
            client = nil

            let relaunchedPromptEntered = TestLatch()
            let relaunchedNotifications = grantedNotifications(
                onAuthorizationRequest: { relaunchedPromptEntered.signal() }
            )
            let reborn = try ownedAppState(
                client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
                notifications: relaunchedNotifications,
                accountDefaults: accountDefaults
            )
            await reborn.bootstrap()

            try await relaunchedPromptEntered.wait()
            try await eventually {
                let settings = await reborn.notificationSettings(for: account.label)
                return settings?.localNotificationsEnabled == true
                    && settings?.nativePushEnabled == true
                    && reborn.pendingNotificationDefaults.accountRefs.isEmpty
            }

            // A wipe clears any pending default-setup intent for the removed profile.
            reborn.pendingNotificationDefaults.mark(account.label)
            #expect(await reborn.signOutAndWipeActiveAccount())
            #expect(reborn.pendingNotificationDefaults.accountRefs.isEmpty)

            await stopReadyRuntime(reborn)
        }
    }

    @Test func explicitPushDisableCancelsDefaultsAndBlocksForegroundResumeDuringDrain() async throws {
        try await notificationDefaultsTestGate.withLock {
            let promptEntered = TestLatch()
            let promptCancelled = TestLatch()
            let drainRelease = TestLatch()
            let requestCount = Mutex(0)
            let notifications = AppNotifications.test(
                requestAuthorizationHandler: {
                    requestCount.withLock { $0 += 1 }
                    promptEntered.signal()
                    await withTaskCancellationHandler {
                        await drainRelease.hold()
                    } onCancel: {
                        promptCancelled.signal()
                    }
                    try Task.checkCancellation()
                    return true
                },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {}
            )
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            try await promptEntered.wait()

            // Hold the defaults task across cancellation so a foreground resume
            // arrives while the explicit disable is draining it.
            let disable = Task { @MainActor in
                try await appState.setNativePushEnabled(false)
            }
            try await promptCancelled.wait()

            appState.resumePendingNotificationDefaultsIfNeeded()
            await Task.yield()
            #expect(requestCount.withLock { $0 } == 1)

            drainRelease.signal()
            let settings = try await disable.value

            #expect(!settings.nativePushEnabled)
            #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
            #expect(appState.pendingNotificationDefaults.accountRefs.isEmpty)
            #expect(requestCount.withLock { $0 } == 1)

            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func settingsMutationAbortsWhenActiveProfileSwitchesDuringDefaultsDrain() async throws {
        try await notificationDefaultsTestGate.withLock {
            let promptEntered = TestLatch()
            let promptCancelled = TestLatch()
            let drainRelease = TestLatch()
            let notifications = AppNotifications.test(
                requestAuthorizationHandler: {
                    promptEntered.signal()
                    await withTaskCancellationHandler {
                        await drainRelease.hold()
                    } onCancel: {
                        promptCancelled.signal()
                    }
                    try Task.checkCancellation()
                    return true
                },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {}
            )
            let appState = try testAppState(notifications: notifications)
            await appState.bootstrap()

            let account = try await appState.createIdentity()
            try await promptEntered.wait()

            let mutation = Task { @MainActor in
                try await appState.setLocalNotificationsEnabled(false)
            }
            try await promptCancelled.wait()

            // Switch away while the explicit setter is still draining defaults.
            appState.activeAccountRef = "other-account"
            drainRelease.signal()

            await #expect(throws: CancellationError.self) {
                _ = try await mutation.value
            }
            #expect(appState.pendingNotificationDefaults.accountRefs == [account.label])
            #expect(await appState.notificationSettings(for: account.label)?.localNotificationsEnabled == true)

            appState.activeAccountRef = account.label
            await appState.signOut()
            await stopReadyRuntime(appState)
        }
    }

    @Test func notificationSubscriptionErrorsAreDedupedAndRedacted() async throws {
        let appState = try testAppState()
        let sensitiveError = SensitiveNotificationSubscriptionError()

        appState.reportNotificationSubscriptionError(sensitiveError)
        let firstToast = try #require(appState.activeToast)
        #expect(firstToast.title == "Notifications unavailable")
        #expect(firstToast.message == "We'll keep trying in the background.")
        #expect(!(firstToast.message?.contains(sensitiveError.errorDescription ?? "") ?? false))

        appState.reportNotificationSubscriptionError(sensitiveError)
        #expect(appState.activeToast?.id == firstToast.id)

        appState.stopNotificationSubscription()
        appState.reportNotificationSubscriptionError(sensitiveError)
        #expect(appState.activeToast?.id == firstToast.id)

        appState.startNotificationSubscription()
        appState.reportNotificationSubscriptionError(sensitiveError)
        #expect(appState.activeToast?.id == firstToast.id)
        appState.stopNotificationSubscription()

        appState.noteNotificationSubscriptionDelivery()
        appState.reportNotificationSubscriptionError(sensitiveError)

        #expect(appState.activeToast?.id != firstToast.id)
        #expect(appState.activeToast?.message == "We'll keep trying in the background.")
    }

    @Test func preBootstrapBackgroundSuspensionIsReleasedByForegroundReturn() async throws {
        let appState = try testAppState()

        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }
        await Task.yield()

        #expect(!suspensionCompleted)

        let activation = appState.startForegroundActivation()
        await suspension.value
        await activation.value
        await observer.value

        #expect(suspensionCompleted)
        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == 0)
    }

    @Test func readyRuntimeSuspendsForBackgroundAndResumesForForeground() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState

        let generation = appState.runtimeGeneration
        await appState.startRuntimeSuspension().value

        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)
        // The runtime handle is released on suspension so its SQLite storage in
        // the shared App Group container is closed and its file lock freed
        // (otherwise iOS kills the app at suspension with 0xdead10cc). Don't
        // touch `marmot` here: the raw accessor deliberately traps while the
        // lifecycle-owned client is unavailable.
        #expect(appState.client == nil)

        await appState.startForegroundActivation().value

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation + 1)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(appState.client?.marmot.isStopping() == false)

        await stopReadyRuntime(appState)
    }

    @Test func suspendedRuntimeSettingsReadsDoNotRebuildRuntime() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value

        let notificationSettings = await appState.notificationSettings(for: account.label)
        let pushRegistration = await appState.pushRegistration(for: account.label)
        let telemetrySettings = try await appState.deviceDiagnosticsSnapshot()
        let auditSettings = try await appState.auditLogSettings()
        let auditFiles = try await appState.auditLogFiles()
        let auditRows = try await appState.auditLogFileRows()
        let privacyProjection = try await appState.privacySecuritySettingsProjection()
        let optimisticMarkdown = await appState.parseMarkdown(text: "**hello**")

        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        #expect(notificationSettings == nil)
        #expect(pushRegistration == nil)
        #expect(telemetrySettings == nil)
        #expect(auditSettings == nil)
        #expect(auditFiles == nil)
        #expect(auditRows == nil)
        #expect(privacyProjection == nil)
        #expect(optimisticMarkdown.blocks.isEmpty)
        #expect(!optimisticMarkdown.truncated)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)

        await appState.startForegroundActivation().value
        await stopReadyRuntime(appState)
    }

    /// #338: `performBootstrap` starts the runtime (opening its SQLite store in
    /// the shared App Group container) before checking for accounts, so the app
    /// sits in `.onboarding` with a *live* runtime. The suspend/resume machinery
    /// was gated on `phase == .ready`, so backgrounding during onboarding left
    /// that runtime — and its App Group file lock — alive across suspension, the
    /// exact `0xdead10cc` condition the machinery exists to prevent. Suspension
    /// must now tear the onboarding runtime down (`client == nil`) and foreground
    /// resume must rebuild it, all while staying in `.onboarding` and without
    /// starting the account-scoped notification subscription.
    @Test func onboardingRuntimeSuspendsForBackgroundAndResumesForForeground() async throws {
        let catchUp = NotificationCatchUpStub()
        let appState = try testAppState(catchUp: catchUp)
        await appState.bootstrap()
        var catchUpAttempts = 0
        catchUp.onCatchUp = {
            catchUpAttempts += 1
        }

        #expect(appState.phase == .onboarding)
        #expect(appState.accounts.isEmpty)
        #expect(appState.client != nil)
        #expect(!appState.notificationSubscriptionActive)
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value

        // The runtime handle is released even in onboarding so its SQLite
        // storage in the shared App Group container is closed and its file lock
        // freed. Don't touch `marmot` here: the raw accessor deliberately traps
        // until foreground lifecycle restoration completes.
        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        #expect(appState.runtimeGeneration == generation)
        #expect(appState.phase == .onboarding)

        await appState.startForegroundActivation().value

        // Foreground rebuilds the onboarding runtime but does not promote past
        // onboarding or start the notification subscription (no active account).
        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation + 1)
        #expect(appState.phase == .onboarding)
        #expect(appState.client != nil)
        #expect(appState.client?.marmot.isStopping() == false)
        #expect(!appState.notificationSubscriptionActive)
        #expect(!appState.isRuntimeWarmingUp)
        // In onboarding the scheduled catch-up stops at its gate before it
        // first suspends, so one main-actor turn lets it run to the end; a
        // gate that wrongly opened would have called the stub by then.
        await Task { @MainActor in }.value
        #expect(catchUpAttempts == 0)
        catchUp.onCatchUp = nil

        await appState.startRuntimeSuspension().value
        resetPersistedActiveAccountRef()
    }

    /// #222: a rapid `.background` → `.active` transition starts a runtime
    /// suspension and a foreground activation that race. Previously the
    /// suspension tore the runtime down even though the scene had returned to
    /// active (the resume task it cancelled returned early), stranding the app
    /// foregrounded with `client == nil` and nothing to re-trigger resume.
    /// Driving both synchronous entry points back-to-back and waiting for the
    /// rescheduled resume must leave a running runtime.
    @Test func backgroundThenForegroundRaceLeavesRuntimeRunning() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        let generation = appState.runtimeGeneration
        var catchUpAttempts = 0
        catchUp.onCatchUp = { catchUpAttempts += 1 }

        // Interleave the entry points the way SwiftUI delivers a fast
        // background→foreground bounce: both run synchronously before either
        // task body executes.
        let suspension = appState.startRuntimeSuspension()
        appState.startForegroundActivation()
        // The suspension sees the scene active again and reschedules the resume,
        // whose last step schedules the catch-up: one call means it finished.
        await suspension.value
        try await eventually { catchUpAttempts == 1 }
        catchUp.onCatchUp = nil

        // Terminal state: foreground, runtime live, not suspended.
        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(appState.client?.marmot.isStopping() == false)
        // The runtime must be re-armed exactly once if it was suspended.
        #expect(appState.runtimeGeneration <= generation + 1)

        await stopReadyRuntime(appState)
    }

    /// #222 mirror: the foreground activation is delivered first and then a
    /// suspension races in. The suspension must observe that the scene is still
    /// active after cancelling foreground maintenance and decline to tear the
    /// runtime down (rescheduling a resume), again leaving a live runtime.
    @Test func foregroundThenBackgroundThenForegroundRaceLeavesRuntimeRunning() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        var catchUpAttempts = 0
        catchUp.onCatchUp = { catchUpAttempts += 1 }

        appState.startForegroundActivation()
        let suspension = appState.startRuntimeSuspension()
        appState.startForegroundActivation()
        // As above: the rescheduled resume ends by scheduling the catch-up.
        await suspension.value
        try await eventually { catchUpAttempts == 1 }
        catchUp.onCatchUp = nil

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(appState.client?.marmot.isStopping() == false)

        await stopReadyRuntime(appState)
    }

    /// #545: an inactive→active bounce while foreground resume is rebuilding
    /// the runtime must share the in-flight activation. Starting a second
    /// activation before the first `startRuntime()` returns can double-open the
    /// App Group SQLite store, or let the cancelled task tear down the winner.
    @Test func inactiveActiveBounceDuringRuntimeRestartSharesInFlightForegroundActivation() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value

        let checkpoint = AsyncTestCheckpoint()
        var foregroundRuntimeCreateCount = 0
        appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = {
            foregroundRuntimeCreateCount += 1
            await checkpoint.pause()
        }

        let firstActivation = appState.startForegroundActivation()
        await checkpoint.waitUntilPaused()

        #expect(appState.client == nil)
        #expect(foregroundRuntimeCreateCount == 1)

        appState.setAppSceneActive(false)
        let secondActivation = appState.startForegroundActivation()
        await Task.yield()

        #expect(foregroundRuntimeCreateCount == 1)

        await checkpoint.release()
        await firstActivation.value
        await secondActivation.value
        appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = nil
        // Both activations have finished, so a second runtime would be counted by now.
        #expect(foregroundRuntimeCreateCount == 1)

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(appState.runtimeGeneration == generation + 1)

        await stopReadyRuntime(appState)
    }

    /// Marmot signals command-readiness after local hydration and runs its
    /// initial relay sync asynchronously. Foreground catch-up must still run,
    /// but it cannot hold the whole conversation UI in "Connecting…".
    @Test func runtimeWarmupClearsBeforeForegroundCatchUpCompletes() async throws {
        let catchUp = NotificationCatchUpStub()
        let timings = HostPerformanceRecorderStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp, timings: timings)
        let appState = seeded.appState

        await appState.startRuntimeSuspension().value

        let checkpoint = AsyncTestCheckpoint()
        var catchUpAttempts = 0
        catchUp.onCatchUp = {
            catchUpAttempts += 1
            await checkpoint.pause()
        }
        var localReadySuccesses = 0
        var warmingUpWhenLocalReadyWasRecorded: Bool?
        timings.onRecord = { operation, _, outcome in
            if case .foregroundLocalReady = operation, case .success = outcome {
                localReadySuccesses += 1
                warmingUpWhenLocalReadyWasRecorded = appState.isRuntimeWarmingUp
            }
        }

        let activation = appState.startForegroundActivation()
        await checkpoint.waitUntilPaused()
        await activation.value

        #expect(!appState.isRuntimeWarmingUp)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)
        #expect(catchUpAttempts == 1)
        #expect(appState.isConnectivityCatchUpInProgress)
        #expect(localReadySuccesses == 1)
        #expect(warmingUpWhenLocalReadyWasRecorded == false)

        await checkpoint.release()
        try await eventually { !appState.isConnectivityCatchUpInProgress }
        catchUp.onCatchUp = nil
        timings.onRecord = nil

        #expect(!appState.isRuntimeWarmingUp)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(!appState.isConnectivityCatchUpInProgress)
        #expect(localReadySuccesses == 1)

        await stopReadyRuntime(appState)
    }

    @Test func coldBootstrapReportsSharedHostStagesToMDK() async throws {
        let appState = try testAppState()
        appState.hostWindowInitStartedAt = .now
        appState.noteHostWindowInitialized()

        await appState.bootstrap()

        let operations = try #require(appState.client).appPerformanceSnapshot().runtimeOperations
        func successes(_ name: String) -> UInt64? { operations.first { $0.operation == name }?.successes }
        #expect(successes("host_window_init") == 1)
        #expect(successes("host_runtime_init") == 1)
        #expect(successes("host_account_load") == 1)
        #expect(successes("host_fonts_init") == 0)

        await stopReadyRuntime(appState)
    }

    @Test func foregroundRebuildReportsRuntimeAndAccountStagesAgain() async throws {
        let timings = HostPerformanceRecorderStub()
        let seeded = try await readyAppStateWithCreatedIdentities(timings: timings)
        let appState = seeded.appState
        await appState.startRuntimeSuspension().value

        var stages: [(HostPerformanceOperationFfi, HostPerformanceOutcomeFfi)] = []
        timings.onRecord = { operation, _, outcome in
            stages.append((operation, outcome))
        }
        await appState.startForegroundActivation().value
        timings.onRecord = nil

        #expect(stages.contains { $0.0 == .runtimeInit && $0.1 == .success })
        #expect(stages.contains { $0.0 == .accountLoad && $0.1 == .success })

        await stopReadyRuntime(appState)
    }

    @Test func accountSwitchReportsSharedHostStage() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let target = try #require(seeded.accounts.first).label
        #expect(await appState.signOut())

        await appState.activateAccount(target)

        #expect(appState.activeAccountRef == target)
        let operations = try #require(appState.client).appPerformanceSnapshot().runtimeOperations
        #expect(operations.first { $0.operation == "host_account_switch" }?.successes == 1)

        await stopReadyRuntime(appState)
    }

    /// Tapping to load a pending invite's pictures is consent for that
    /// profile's session: signing out ends it, so signing back in asks again.
    @Test func signOutForgetsThatProfilesPendingInviteAvatarReveals() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let active = try #require(appState.activeAccountRef)
        let reveals = appState.pendingInviteAvatarReveals
        reveals.reveal(account: active, groupIdHex: hex("11"))
        reveals.reveal(account: "another-profile", groupIdHex: hex("11"))

        #expect(await appState.signOut())

        #expect(!reveals.isRevealed(account: active, groupIdHex: hex("11")))
        #expect(reveals.isRevealed(account: "another-profile", groupIdHex: hex("11")))
        await stopReadyRuntime(appState)
    }

    @Test func foregroundCatchUpFailureDoesNotFailOrReblockReadyRuntime() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState

        await appState.startRuntimeSuspension().value

        var catchUpAttempts = 0
        catchUp.onCatchUp = {
            catchUpAttempts += 1
            throw ForegroundRuntimeMutationError.runtimeUnavailable
        }

        await appState.startForegroundActivation().value
        try await eventually { catchUpAttempts == 1 && !appState.isConnectivityCatchUpInProgress }
        catchUp.onCatchUp = nil

        #expect(catchUpAttempts == 1)
        #expect(appState.phase == .ready)
        #expect(!appState.isRuntimeWarmingUp)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)

        await stopReadyRuntime(appState)
    }

    @Test func connectivityRestoredWakesDurableRetriesBeforeCatchUp() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        var operations: [String] = []
        let caughtUp = TestLatch()
        catchUp.onConnectivityRestored = {
            operations.append("wake")
        }
        catchUp.onCatchUp = {
            operations.append("catch-up")
            caughtUp.signal()
        }

        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
        try await caughtUp.wait()

        #expect(operations == ["wake", "catch-up"])
        catchUp.onConnectivityRestored = nil
        catchUp.onCatchUp = nil
        await stopReadyRuntime(appState)
    }

    @Test func connectivityRestoredRetriesApnsRegistrationAndPushSyncIndependentlyOfCatchUp() async throws {
        let registrarCalls = Mutex(0)
        let notifications = grantedNotifications(remoteNotificationRegistrar: {
            registrarCalls.withLock { $0 += 1 }
        })
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: notifications,
            catchUp: catchUp
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]

        try await eventually {
            await appState.notificationSettings(for: account.label)?.nativePushEnabled == true
                && appState.pendingNotificationDefaults.accountRefs.isEmpty
                && registrarCalls.withLock { $0 } >= 1
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()

        // 1. Offline APNs failure left no token; reconnect must retry APNs
        // registration even while an older catch-up is still blocked/failing.
        notifications.recordRegistrationFailure(URLError(.notConnectedToInternet))
        registrarCalls.withLock { $0 = 0 }

        let catchUpPaused = TestLatch()
        let catchUpRelease = TestLatch()
        defer { catchUpRelease.signal() }
        let pauseCatchUp = PauseOnce()
        catchUp.onCatchUp = {
            if await pauseCatchUp.take() {
                catchUpPaused.signal()
                try await catchUpRelease.wait()
            }
            throw ForegroundRuntimeMutationError.runtimeUnavailable
        }

        appState.scheduleConnectivityCatchUp(connectivityRestored: false)
        try await catchUpPaused.wait()
        #expect(registrarCalls.withLock { $0 } == 0)

        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
        try await eventually { registrarCalls.withLock { $0 } == 1 }

        catchUpRelease.signal()
        try await eventually { !appState.isConnectivityCatchUpInProgress }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()

        // 2. With a cached APNs token and missing MDK registration (e.g. a
        // prior offline upsert failure), reconnect must re-sync registration
        // without re-requesting a fresh APNs token when there is no APNs error.
        notifications.recordDeviceToken(Data([0xab, 0xcd]))
        try await eventually {
            await appState.pushRegistration(for: account.label) != nil
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()

        let marmot = try #require(appState.client?.marmot)
        _ = try await marmot.clearPushRegistration(accountRef: account.label)
        #expect(await appState.pushRegistration(for: account.label) == nil)
        registrarCalls.withLock { $0 = 0 }

        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
        try await eventually {
            await appState.pushRegistration(for: account.label) != nil
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()
        #expect(registrarCalls.withLock { $0 } == 0)

        // 3. If APNs registration later failed while an earlier token was still
        // cached, reconnect must still retry APNs registration.
        notifications.recordRegistrationFailure(URLError(.notConnectedToInternet))
        registrarCalls.withLock { $0 = 0 }

        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
        try await eventually { registrarCalls.withLock { $0 } == 1 }

        catchUp.onCatchUp = nil
        await stopReadyRuntime(appState)
    }

    @Test func staleForegroundActivationDoesNotScheduleCatchUpAfterBackgroundWins() async throws {
        let catchUp = NotificationCatchUpStub()
        let timings = HostPerformanceRecorderStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp, timings: timings)
        let appState = seeded.appState

        await appState.startRuntimeSuspension().value

        let checkpoint = AsyncTestCheckpoint()
        appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = {
            await checkpoint.pause()
        }
        var catchUpAttempts = 0
        var localReadySamples = 0
        catchUp.onCatchUp = {
            catchUpAttempts += 1
        }
        timings.onRecord = { operation, _, _ in
            if case .foregroundLocalReady = operation {
                localReadySamples += 1
            }
        }

        let activation = appState.startForegroundActivation()
        await checkpoint.waitUntilPaused()
        let suspension = appState.startRuntimeSuspension()

        await checkpoint.release()
        await activation.value
        await suspension.value
        appState.runtimeLifecycle.afterForegroundRuntimeCreatedForTesting = nil
        timings.onRecord = nil
        catchUp.onCatchUp = nil

        #expect(catchUpAttempts == 0)
        #expect(localReadySamples == 0)
        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        #expect(!appState.isRuntimeWarmingUp)

        resetPersistedActiveAccountRef()
    }

    /// #445: if the app is backgrounded while `performBootstrap` is still in
    /// flight, the runtime is already started but `phase` is still
    /// `.bootstrapping`, so a suspension that lands during bootstrap fails the
    /// `phaseOwnsLiveRuntime` guard and clears itself. Bootstrap then promotes to
    /// `.onboarding`, leaving a started runtime holding the shared App Group
    /// SQLite lock across suspension (the `0xdead10cc` watchdog-kill class).
    /// Bootstrap must keep that suspension chained through phase promotion (or
    /// re-arm it if no bootstrap task existed yet).
    @Test func backgroundSuspensionTaskWaitsForInFlightBootstrapBeforeEnding() async throws {
        let appState = try testAppState()
        let checkpoint = AsyncTestCheckpoint()

        appState.runtimeLifecycle.afterBootstrapRuntimeStartForTesting = {
            await checkpoint.pause()
        }
        let bootstrapTask = Task { @MainActor in
            await appState.bootstrap()
        }
        await checkpoint.waitUntilPaused()

        #expect(appState.phase == .bootstrapping)
        #expect(appState.client != nil)

        var events: [String] = []
        let waitingForBootstrap = TestLatch()
        appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = { wait, isWaiting in
            guard wait == .bootstrap else { return }
            events.append(isWaiting ? "waiting" : "stopped waiting")
            if isWaiting {
                waitingForBootstrap.signal()
            } else {
                // The wait ends only once bootstrap has finished promoting the phase.
                #expect(appState.phase != .bootstrapping)
            }
        }
        defer { appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = nil }
        let suspensionTask = appState.startRuntimeSuspension()

        // `hold` records a missing signal and carries on, so the checkpoint is
        // still released below and the test fails instead of hanging.
        await waitingForBootstrap.hold()
        #expect(events == ["waiting"])
        #expect(appState.phase == .bootstrapping)
        #expect(appState.client != nil)

        events.append("bootstrap released")
        await checkpoint.release()
        await bootstrapTask.value
        await suspensionTask.value

        // Suspension waited until bootstrap was released, then tore down.
        #expect(events == ["waiting", "bootstrap released", "stopped waiting"])
        #expect(appState.phase == .onboarding)
        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        #expect(!appState.notificationSubscriptionActive)

        resetPersistedActiveAccountRef()
    }

    /// A cancelled foreground task may not reach its cancellation point before
    /// UIKit expires the background assertion. Terminal storage closure must
    /// therefore happen before lifecycle cleanup waits for those tasks.
    @Test func backgroundSuspensionClosesStorageBeforeMaintenanceDrainCompletes() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let marmot = try #require(appState.client?.marmot)
        let checkpoint = AsyncTestCheckpoint()

        appState.beforeUnreadSummaryRefreshForTesting = {
            await checkpoint.pause()
        }
        appState.scheduleAccountUnreadSummaryRefresh()
        await checkpoint.waitUntilPaused()

        let suspensionTask = appState.startRuntimeSuspension()
        try await eventually {
            marmot.storageIsClosed()
        }
        #expect(appState.client == nil)

        await checkpoint.release()
        await suspensionTask.value
        #expect(appState.runtimeSuspendedForBackground)
        appState.beforeUnreadSummaryRefreshForTesting = nil

        await stopReadyRuntime(appState)
    }

    @Test func bootstrapRegistrationCompletesOriginalSuspensionInOnboarding() async throws {
        let appState = try testAppState()

        // The real background entry point lands before SwiftUI has registered
        // bootstrap. The covered suspension owner must remain alive rather than
        // bail and re-arm teardown outside its UIKit assertion (#592).
        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }
        await Task.yield()
        #expect(!suspensionCompleted)

        await appState.bootstrap()
        await suspension.value
        await observer.value

        #expect(suspensionCompleted)
        #expect(appState.phase == .onboarding)
        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        #expect(!appState.notificationSubscriptionActive)

        resetPersistedActiveAccountRef()
    }

    @Test func bootstrapWhileOnlyInactiveDoesNotStartBackgroundSuspension() async throws {
        let appState = try testAppState()

        // `.inactive` only flips the scene-active gate; the actual teardown is
        // reserved for the `.background` entry point (`startRuntimeSuspension`).
        appState.setAppSceneActive(false)
        await appState.bootstrap()
        // A notification-action lease joins any in-flight activation or
        // suspension first; with no suspension started it leases the live
        // runtime instead of opening an ephemeral one.
        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())
        #expect(!lease.ownsEphemeralRuntime)
        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)

        #expect(appState.phase == .onboarding)
        #expect(!appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)

        await appState.startRuntimeSuspension().value
        resetPersistedActiveAccountRef()
    }

    /// #445 (ready variant): the same bootstrap↔background race for an app that
    /// resolves to `.ready` (accounts on disk). Bootstrap must re-arm suspension
    /// instead of starting `.ready`-only foreground maintenance and leaving the
    /// started runtime alive in the background.
    @Test func bootstrapRegistrationCompletesOriginalSuspensionWhenReady() async throws {
        // Seed an account on disk, then build a fresh AppState so the next
        // bootstrap starts from `.bootstrapping` and resolves to `.ready`.
        let seeded = try await readyAppStateWithCreatedIdentities()
        let seedRootPath = try #require(seeded.appState.client).rootPath
        let seedRelayUrls = try #require(seeded.appState.client).relayUrls
        await stopReadyRuntime(seeded.appState)
        let appState = try ownedAppState(
            client: try reopenedClient(rootPath: seedRootPath, relayUrls: seedRelayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )

        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }
        await Task.yield()
        #expect(!suspensionCompleted)

        await appState.bootstrap()
        await suspension.value
        await observer.value

        #expect(suspensionCompleted)
        #expect(appState.phase == .ready)
        #expect(!appState.isAppSceneActive)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        // Foreground-only maintenance must not have been left as the follow-up:
        // the subscription belongs to a live foreground `.ready` runtime.
        #expect(!appState.notificationSubscriptionActive)

        resetPersistedActiveAccountRef()
    }

    @Test func bootstrapRetryAfterSuspendedRuntimeClearsForegroundGates() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value
        appState.setAppSceneActive(true)

        #expect(appState.runtimeSuspendedForBackground)
        #expect(!appState.canRefreshProfiles)

        await appState.bootstrap()

        #expect(appState.phase == .ready)
        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.canRefreshProfiles)
        #expect(appState.runtimeGeneration == generation + 1)

        await stopReadyRuntime(appState)
    }

    /// A notification action arriving while the runtime is suspended must run
    /// on a lease-owned ephemeral frozen runtime, never the app's client slot:
    /// the durable slot stays suspended for the whole lease (no generation
    /// bump), and the frozen runtime is shut down when the action completes. A
    /// later foreground activation rebuilds a fresh durable client.
    @Test func notificationActionFromSuspensionUsesLeaseOwnedRuntimeAndLeavesSlotSuspended() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)

        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())

        #expect(lease.ownsEphemeralRuntime)
        #expect(lease.client.cursorPersistence == .frozen)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)
        let accounts = try await lease.client.listAccounts()
        #expect(!accounts.isEmpty)
        #expect(appState.client == nil)

        // Notification actions refresh badges through the lease too. Calling
        // the ordinary runtime accessor is deliberately unavailable while the
        // app is still suspended.
        await appState.refreshAccountUnreadSummaries(using: lease.client)
        #expect(appState.client == nil)
        #expect(appState.runtimeGeneration == generation)

        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)

        #expect(!appState.isAppSceneActive)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)

        await appState.startForegroundActivation().value

        #expect(appState.client != nil)
        #expect(appState.client?.cursorPersistence == .advance)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation + 1)

        await stopReadyRuntime(appState)
    }

    /// A scene that activates mid-action must not adopt the lease's frozen
    /// runtime. The activation parks on the action's suspension claim, then
    /// resumes with a fresh durable runtime once the lease ends.
    @Test func foregroundActivationDuringNotificationActionHandsOffToFreshDurableRuntime() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState

        await appState.startRuntimeSuspension().value

        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())
        #expect(lease.ownsEphemeralRuntime)

        let activation = appState.startForegroundActivation()
        // Hand the MainActor to the activation so it runs to its first await —
        // `waitForRuntimeSuspensionToFinish` — and parks on the action's claim.
        // One yield suffices (the activation touches the client slot only after
        // that await), so the assertions below hold without a wall-clock delay.
        await Task.yield()

        // Still parked on the action's suspension claim: the durable slot must
        // not be rebuilt while the frozen lease runtime is live.
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)
        await activation.value

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)
        #expect(appState.client?.cursorPersistence == .advance)

        await stopReadyRuntime(appState)
    }

    /// With a live foreground runtime, a notification action leases the
    /// durable client directly and builds nothing ephemeral. The scene must
    /// have reported a phase for the lease end to leave the runtime alone —
    /// otherwise this launch is indistinguishable from a cold UI-less one.
    @Test func notificationActionWithLiveRuntimeReusesDurableClient() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        appState.setAppSceneActive(true)

        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())

        #expect(!lease.ownsEphemeralRuntime)
        #expect(lease.client === appState.client)
        #expect(lease.client.cursorPersistence == .advance)

        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)

        #expect(appState.client.map(ObjectIdentifier.init) == lease.clientIdentity)
        #expect(appState.phase == .ready)

        await stopReadyRuntime(appState)
    }

    /// A live notification-action lease can overlap the scene's background
    /// transition while its FFI call is suspended. Background teardown must
    /// wait for the lease instead of shutting down the same durable client.
    @Test func backgroundSuspensionWaitsForLiveNotificationActionLease() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        appState.setAppSceneActive(true)

        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())
        #expect(!lease.ownsEphemeralRuntime)
        #expect(lease.client === appState.client)
        #expect(appState.runtimeLifecycle.isRuntimeSuspendingNow)

        var events: [String] = []
        let waitingForLease = TestLatch()
        appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = { wait, isWaiting in
            guard wait == .runtimeWork else { return }
            events.append(isWaiting ? "waiting" : "stopped waiting")
            if isWaiting {
                waitingForLease.signal()
            } else {
                // The wait ends only once the lease has released the suspension gate.
                #expect(!appState.runtimeLifecycle.isRuntimeSuspendingNow)
            }
        }
        defer { appState.runtimeLifecycle.backgroundSuspensionWaitForTesting = nil }
        let suspension = appState.startRuntimeSuspension()

        // `hold` records a missing signal and carries on, so the lease is still
        // released below; otherwise runtime cleanup would wait on it forever.
        await waitingForLease.hold()
        #expect(events == ["waiting"])
        #expect(appState.client === lease.client)
        #expect(!appState.runtimeSuspendedForBackground)

        events.append("lease released")
        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)
        await suspension.value

        // Suspension waited until the lease was released, then tore down.
        #expect(events == ["waiting", "lease released", "stopped waiting"])
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await stopReadyRuntime(appState)
    }

    /// A generated Rust future may ignore Swift task cancellation. The action
    /// deadline must terminal-close the leased runtime and release background
    /// suspension without waiting for that operation to return.
    @Test func notificationActionDeadlineClosesLiveRuntimeAndReleasesSuspension() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        appState.setAppSceneActive(true)
        let marmot = try #require(appState.client?.marmot)
        let checkpoint = AsyncTestCheckpoint()
        let operationReturned = TestLatch()
        let route = LocalNotificationRoute(
            accountRef: seeded.accounts[0].label,
            groupIdHex: "deadline-group",
            notificationKey: "deadline-notification",
            messageIdHex: "deadline-message"
        )

        let action = Task { @MainActor in
            await appState.runNotificationAction(
                route: route,
                failureTitle: "Action expired",
                deadline: .milliseconds(100)
            ) { _, _ in
                await checkpoint.pause(timeout: .seconds(600))
                operationReturned.signal()
                try Task.checkCancellation()
            }
        }
        await checkpoint.waitUntilPaused()

        let suspension = appState.startRuntimeSuspension()
        await action.value
        await suspension.value

        #expect(!operationReturned.isSignalled)
        #expect(marmot.storageIsClosed())
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(!appState.runtimeLifecycle.isRuntimeSuspendingNow)

        await checkpoint.release()
        await Task.yield()
        await stopReadyRuntime(appState)
    }

    /// A notification action on a cold UI-less launch (terminated app)
    /// bootstraps the durable runtime itself and no scene ever reports a
    /// phase, so nothing else suspends that runtime before iOS freezes the
    /// process with the App Group SQLite lock held (0xdead10cc). Ending the
    /// lease must suspend the runtime the action started.
    @Test func coldLaunchNotificationActionSuspendsBootstrappedRuntime() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        #expect(!appState.sceneHasReportedPhase)
        #expect(appState.client != nil)

        let lease = try await appState.runtimeLifecycle.startRuntimeForNotificationAction(actionID: UUID())
        #expect(!lease.ownsEphemeralRuntime)

        await appState.runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)

        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await stopReadyRuntime(appState)
    }

    /// The resume-tail badge refresh runs in its own task. Suspension takes it
    /// over and drains it after storage closes, so the task can't outlive
    /// suspension. This checks the takeover; the drain clears the task before
    /// awaiting it, so the await itself isn't observed.
    @Test func suspensionDrainsScheduledUnreadSummaryRefresh() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState

        appState.scheduleAccountUnreadSummaryRefresh()
        #expect(appState.hasPendingUnreadSummaryRefreshForTesting)

        await appState.startRuntimeSuspension().value

        #expect(!appState.hasPendingUnreadSummaryRefreshForTesting)
        #expect(appState.client == nil)

        await stopReadyRuntime(appState)
    }

    @Test func accountAttentionChangesSynchronizeApplicationBadge() async throws {
        var appliedBadgeCounts: [Int] = []
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: {},
            applicationBadgeCountSetter: { count in
                appliedBadgeCounts.append(count)
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        await notifications.drainApplicationBadgeUpdates()
        appliedBadgeCounts.removeAll()

        // Isolate delivery of the host projection from the live native producer.
        await appState.drainUnreadSummaryRefresh()
        for (index, counts) in [(4, 0), (4, 1), (0, 0)].enumerated() {
            appState.applyAccountAttention(AccountAttentionSnapshotFfi(
                subscriptionGeneration: "test", sequence: UInt64(index), accounts: [
                    AccountAttentionEntryFfi(accountIdHex: seeded.accounts[0].accountIdHex, state: .ready(
                        total: AccountAttentionTotalFfi(
                            unreadCount: UInt64(counts.0), unreadMentionCount: 0,
                            unreadConversations: counts.0 > 0 ? 1 : 0,
                            attentionOnlyConversations: UInt64(counts.1)
                        )
                    )),
                ]
            ))
            await notifications.drainApplicationBadgeUpdates()
            #expect(appliedBadgeCounts.last == counts.0 + counts.1)
        }
        await stopReadyRuntime(appState)
    }

    @Test func backgroundSuspensionFlushesPendingReadMarkerAndUpdatesBadgeBeforeClosingStorage() async throws {
        let appliedBadgeCounts = Mutex<[Int]>([])
        let holdZeroBadgeWrite = Mutex(false)
        let zeroBadgeWriteEntered = TestLatch()
        let releaseZeroBadgeWrite = TestLatch()
        let badgeDrainSleeper = ControlledSleeper()
        defer {
            releaseZeroBadgeWrite.signal()
            badgeDrainSleeper.releaseAll()
        }
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: {},
            applicationBadgeCountSetter: { count in
                let shouldHold = holdZeroBadgeWrite.withLock { armed -> Bool in
                    guard armed, count == 0 else { return false }
                    armed = false
                    return true
                }
                if shouldHold {
                    zeroBadgeWriteEntered.signal()
                    await releaseZeroBadgeWrite.hold()
                }
                appliedBadgeCounts.withLock { $0.append(count) }
            },
            badgeDrainSleep: { duration in
                try await badgeDrainSleeper.sleep(duration)
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot
        // Wait explicitly for the live attention stream's initial `0` snapshot to settle before
        // seeding `3` or arming `holdZeroBadgeWrite`, so the initial snapshot cannot race in
        // and overwrite `[3]` or consume the held `0` badge write early.
        try await eventually {
            appState.accountUnreadStore.summary(forAccountIdHex: seeded.accounts[0].accountIdHex) != nil
        }
        await notifications.drainApplicationBadgeUpdates()
        appliedBadgeCounts.withLock { $0.removeAll() }

        // Seed a real nonzero badge total before suspension so flushing the read
        // exercises a genuine nonzero -> 0 badge transition.
        appState.applyAccountAttention(AccountAttentionSnapshotFfi(
            subscriptionGeneration: "seed",
            sequence: 1,
            accounts: [
                AccountAttentionEntryFfi(
                    accountIdHex: seeded.accounts[0].accountIdHex,
                    state: .ready(total: AccountAttentionTotalFfi(
                        unreadCount: 3,
                        unreadMentionCount: 0,
                        unreadConversations: 1,
                        attentionOnlyConversations: 0
                    ))
                ),
            ]
        ))
        await notifications.drainApplicationBadgeUpdates()
        #expect(appliedBadgeCounts.withLock { $0 } == [3])
        try await eventually { badgeDrainSleeper.sleepingCount == 0 }
        let drainEntriesBeforeSuspension = badgeDrainSleeper.requestedDelays.count

        let sleeper = ControlledSleeper()
        let messageId = String(repeating: "a", count: 64)
        let groupId = String(repeating: "b", count: 64)
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: messageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 100,
            messageIdHex: messageId
        )
        var storageWasOpenDuringFlush: Bool?
        var flushedIds: [String] = []
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == messageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markRead: { _, _, _, ids in
                storageWasOpenDuringFlush = !marmot.storageIsClosed()
                flushedIds.append(contentsOf: ids)
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: true) }
            }
        )

        let record = AppMessageRecordFfi(
            messageIdHex: messageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seeded.accounts[0].accountIdHex,
            plaintext: "unread message",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 100,
            receivedAt: 100
        )
        marker.advanceWatermark(to: record, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }
        #expect(flushedIds.isEmpty)

        // Hold the `0` badge write during suspension to verify:
        // 1. SQLCipher closes while the `0` badge write is still held, and
        // 2. `startRuntimeSuspension()` enters `drainApplicationBadgeUpdates()`
        //    after storage closes and stays pending until the `0` write completes.
        holdZeroBadgeWrite.withLock { $0 = true }
        var suspensionCompleted = false
        let suspensionTask = Task { @MainActor in
            await appState.startRuntimeSuspension().value
            suspensionCompleted = true
        }

        try await zeroBadgeWriteEntered.wait()
        try await eventually { marmot.storageIsClosed() }
        try await eventually {
            (badgeDrainSleeper.sleepingCount == 1
                && badgeDrainSleeper.requestedDelays.count > drainEntriesBeforeSuspension)
                || suspensionCompleted
        }
        #expect(badgeDrainSleeper.sleepingCount == 1)
        #expect(badgeDrainSleeper.requestedDelays.count > drainEntriesBeforeSuspension)
        #expect(!suspensionCompleted)
        #expect(marmot.storageIsClosed())

        releaseZeroBadgeWrite.signal()
        await suspensionTask.value

        #expect(suspensionCompleted)
        #expect(badgeDrainSleeper.sleepingCount == 0)
        #expect(flushedIds == [messageId])
        #expect(storageWasOpenDuringFlush == true)
        #expect(marmot.storageIsClosed())
        #expect(appliedBadgeCounts.withLock { $0 } == [3, 0])
        resetPersistedActiveAccountRef()
    }

    @Test func backgroundSuspensionClosesStorageOnSlowReadFlushAndRetriesOnForegroundResume() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities(
            mutationDrainSleeper: AppStateTestResources.immediateRetry
        )
        let appState = seeded.appState
        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot
        let sleeper = ControlledSleeper()
        let markEntered = TestLatch()
        let releaseFirstMark = TestLatch()
        defer { releaseFirstMark.signal() }
        var attempts = 0
        var succeededAfterResume = false

        let messageId = String(repeating: "c", count: 64)
        let groupId = String(repeating: "d", count: 64)
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: messageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 200,
            messageIdHex: messageId
        )
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == messageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markRead: { _, _, _, ids in
                attempts += 1
                if attempts == 1 {
                    markEntered.signal()
                    await releaseFirstMark.hold()
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: false) }
                }
                succeededAfterResume = true
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: true) }
            }
        )

        let record = AppMessageRecordFfi(
            messageIdHex: messageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seeded.accounts[0].accountIdHex,
            plaintext: "slow read",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 200,
            receivedAt: 200
        )
        marker.advanceWatermark(to: record, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }

        let suspension = appState.startRuntimeSuspension()
        try await markEntered.wait()

        // Bounded drain must still close SQLCipher even while markRead is stalled.
        try await eventually {
            marmot.storageIsClosed() && appState.client == nil
        }

        releaseFirstMark.signal()
        await suspension.value
        #expect(attempts == 1)

        // Foreground resume retries the preserved pending watermark.
        await appState.startForegroundActivation().value
        marker.flushIfNeeded()
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { succeededAfterResume }
        #expect(attempts == 2)

        await stopReadyRuntime(appState)
    }

    @Test func backgroundSuspensionSkipsPendingReadForNonActiveAccount() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let sleeper = ControlledSleeper()
        let messageId = String(repeating: "e", count: 64)
        let groupId = String(repeating: "f", count: 64)
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: messageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 300,
            messageIdHex: messageId
        )
        var flushedIds: [String] = []
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == messageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markRead: { _, _, _, ids in
                flushedIds.append(contentsOf: ids)
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: true) }
            }
        )

        let record = AppMessageRecordFfi(
            messageIdHex: messageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seeded.accounts[0].accountIdHex,
            plaintext: "other account",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 300,
            receivedAt: 300
        )
        marker.advanceWatermark(to: record, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }

        // Switch away to a different active profile before suspension.
        appState.activeAccountRef = "other-profile"
        await appState.startRuntimeSuspension().value
        #expect(flushedIds.isEmpty)
        resetPersistedActiveAccountRef()
    }

    @Test func failedSuspensionReadFlushAfterEarlyForegroundReturnReArmsRetryAutomatically() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let liveClient = try #require(appState.client)
        let sleeper = ControlledSleeper()
        let markEntered = TestLatch()
        let releaseFirstMark = TestLatch()
        defer { releaseFirstMark.signal() }
        var attempts = 0
        var succeededAfterResume = false

        let messageId = String(repeating: "1", count: 64)
        let groupId = String(repeating: "2", count: 64)
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: messageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 400,
            messageIdHex: messageId
        )
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == messageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markRead: { _, _, _, ids in
                attempts += 1
                if attempts == 1 {
                    markEntered.signal()
                    await releaseFirstMark.hold()
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: false) }
                }
                succeededAfterResume = true
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: true) }
            }
        )

        let record = AppMessageRecordFfi(
            messageIdHex: messageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seeded.accounts[0].accountIdHex,
            plaintext: "early return",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 400,
            receivedAt: 400
        )
        marker.advanceWatermark(to: record, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }

        // Background and begin the suspension flush; pause it while in flight.
        appState.setAppSceneActive(false)
        #expect(!appState.canUseRuntimeForForegroundWork)
        let flushTask = Task { @MainActor in
            await marker.flushPendingReadMarksForSuspension(using: liveClient)
        }
        try await markEntered.wait()

        // Return to the foreground BEFORE the failed suspension flush finishes,
        // so any lifecycle `flushIfNeeded()` has already run while `pendingWatermark` is nil.
        appState.setAppSceneActive(true)
        #expect(appState.canUseRuntimeForForegroundWork)
        marker.flushIfNeeded()
        #expect(sleeper.sleepingCount == 0)

        // Now fail the suspension flush: it must automatically re-arm without
        // requiring another manual `flushIfNeeded()` call.
        releaseFirstMark.signal()
        let flushed = await flushTask.value
        #expect(!flushed)
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { succeededAfterResume }
        #expect(attempts == 2)
        _ = marker.readBoundary

        await stopReadyRuntime(appState)
    }

    @Test func suspensionReadFlushDeferredNotificationCleanupSkipsRemovalAfterRuntimeResumes() async throws {
        let listingEntered = TestLatch()
        let releaseListing = TestLatch()
        let listingReturned = TestLatch()
        defer { releaseListing.signal() }
        let removedDelivered = Mutex<[String]>([])
        let groupId = String(repeating: "3", count: 64)
        let messageId = String(repeating: "4", count: 64)
        var targetAccountRef = ""

        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: {},
            deliveredNotificationDescriptorsProvider: {
                listingEntered.signal()
                await releaseListing.hold()
                defer { listingReturned.signal() }
                return [
                    DeliveredNotificationDescriptor(
                        identifier: "newer-after-resume",
                        route: LocalNotificationRoute(
                            accountRef: targetAccountRef,
                            groupIdHex: groupId,
                            notificationKey: "newer-after-resume",
                            messageIdHex: String(repeating: "5", count: 64)
                        ),
                        isMessageNotification: true,
                        isActionFailure: false
                    ),
                ]
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        targetAccountRef = seeded.accounts[0].label

        let sleeper = ControlledSleeper()
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: messageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 500,
            messageIdHex: messageId
        )
        let fullyReadRow = chatListRow(
            groupIdHex: groupId,
            title: "Chat",
            unreadCount: 0,
            lastReadMessageIdHex: messageId,
            lastReadTimelineAt: 500,
            conversationCreatedAt: 1,
            activitySortAt: 500,
            updatedAt: 500
        )
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == messageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markRead: { _, _, _, ids in
                ids.map { TimelineReadMarkResult(messageIdHex: $0, row: fullyReadRow, succeeded: true) }
            }
        )

        let record = AppMessageRecordFfi(
            messageIdHex: messageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seeded.accounts[0].accountIdHex,
            plaintext: "read before suspend",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 500,
            receivedAt: 500
        )
        marker.advanceWatermark(to: record, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }

        await appState.startRuntimeSuspension().value
        try await listingEntered.wait()

        // Resume into a newer runtime generation before the stalled listing finishes.
        await appState.startForegroundActivation().value
        releaseListing.signal()
        try await listingReturned.wait()
        await Task.yield()
        await notifications.drainNotificationCenterMutations()

        #expect(removedDelivered.withLock { $0.isEmpty })
        await stopReadyRuntime(appState)
    }

    @Test func suspensionReadFlushPreservesNewerUnreadNotificationOnAbortedSuspensionAndPreRebuildReturn() async throws {
        let groupId = String(repeating: "7", count: 64)
        let readMessageId = String(repeating: "8", count: 64)
        let newerUnreadMessageId = String(repeating: "9", count: 64)

        // Path A: Aborted suspension (quick foreground return keeps the same runtimeGeneration).
        let removedAborted = Mutex<[String]>([])
        let abortedListingEntered = TestLatch()
        let releaseAbortedListing = TestLatch()
        defer { releaseAbortedListing.signal() }
        let abortedListingReturned = TestLatch()
        let accountRefBox = Mutex("")
        let notificationsA = AppNotifications.test(
            deliveredNotificationDescriptorsProvider: {
                abortedListingEntered.signal()
                await releaseAbortedListing.hold()
                defer { abortedListingReturned.signal() }
                let acctRef = accountRefBox.withLock { $0 }
                let now = Date()
                return [
                    DeliveredNotificationDescriptor(
                        identifier: "earlier-read-notif",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "earlier-read-notif",
                            messageIdHex: hex("a0")
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(-120)
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: "old-read-notif",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "old-read-notif",
                            messageIdHex: readMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(-60)
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: "newer-unread-notif",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "newer-unread-notif",
                            messageIdHex: newerUnreadMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(60)
                    ),
                ]
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedAborted.withLock { $0.append(contentsOf: ids) }
            }
        )
        let seededA = try await readyAppStateWithCreatedIdentities(notifications: notificationsA)
        let appStateA = seededA.appState
        accountRefBox.withLock { $0 = seededA.accounts[0].label }
        let genBeforeSuspend = appStateA.runtimeGeneration
        let fullyReadRow = chatListRow(groupIdHex: groupId, title: "Chat", unreadCount: 0)
        let sleeperA = ControlledSleeper()
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: readMessageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 600,
            messageIdHex: readMessageId
        )
        let markerA = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appStateA,
            orderKey: { $0 == readMessageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeperA.sleep($0) },
            markReadWithClient: { _, _, _, _, ids in
                ids.map { TimelineReadMarkResult(messageIdHex: $0, row: fullyReadRow, succeeded: true) }
            }
        )
        let readRecord = AppMessageRecordFfi(
            messageIdHex: readMessageId,
            direction: "incoming",
            groupIdHex: groupId,
            sender: seededA.accounts[0].accountIdHex,
            plaintext: "old read",
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 600,
            receivedAt: 600
        )
        markerA.advanceWatermark(to: readRecord, isDeleted: false)
        try await eventually { sleeperA.sleepingCount == 1 }

        // Start suspension, wait until the deferred cleanup listing enters, then immediately
        // return to foreground so suspension aborts (or before rebuild increments generation).
        let suspendTask = appStateA.startRuntimeSuspension()
        try await abortedListingEntered.wait()
        let resumeTask = appStateA.startForegroundActivation()
        releaseAbortedListing.signal()
        try await abortedListingReturned.wait()
        await suspendTask.value
        await resumeTask.value
        await notificationsA.drainNotificationCenterMutations()

        // Newer unread notification must NEVER be removed even if generation stayed the same.
        #expect(!removedAborted.withLock { $0.contains("newer-unread-notif") })
        if appStateA.runtimeGeneration == genBeforeSuspend {
            #expect(removedAborted.withLock { $0.contains("earlier-read-notif") })
            #expect(removedAborted.withLock { $0.contains("old-read-notif") })
        }
        await stopReadyRuntime(appStateA)

        // Path B: Listing returns AFTER suspension closed storage, BEFORE rebuilt runtime is ready.
        let removedPreRebuild = Mutex<[String]>([])
        let preRebuildListingEntered = TestLatch()
        let releasePreRebuildListing = TestLatch()
        defer { releasePreRebuildListing.signal() }
        let preRebuildListingReturned = TestLatch()
        let accountRefBoxB = Mutex("")
        let notificationsB = AppNotifications.test(
            deliveredNotificationDescriptorsProvider: {
                preRebuildListingEntered.signal()
                await releasePreRebuildListing.hold()
                defer { preRebuildListingReturned.signal() }
                let acctRef = accountRefBoxB.withLock { $0 }
                let now = Date()
                return [
                    DeliveredNotificationDescriptor(
                        identifier: "earlier-read-b",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "earlier-read-b",
                            messageIdHex: hex("b0")
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(-120)
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: "old-read-b",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "old-read-b",
                            messageIdHex: readMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(-60)
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: "newer-unread-b",
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "newer-unread-b",
                            messageIdHex: newerUnreadMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        deliveredDate: now.addingTimeInterval(60)
                    ),
                ]
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedPreRebuild.withLock { $0.append(contentsOf: ids) }
            }
        )
        let seededB = try await readyAppStateWithCreatedIdentities(notifications: notificationsB)
        let appStateB = seededB.appState
        accountRefBoxB.withLock { $0 = seededB.accounts[0].label }
        let sleeperB = ControlledSleeper()
        let markerB = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appStateB,
            orderKey: { $0 == readMessageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeperB.sleep($0) },
            markReadWithClient: { _, _, _, _, ids in
                ids.map { TimelineReadMarkResult(messageIdHex: $0, row: fullyReadRow, succeeded: true) }
            }
        )
        markerB.advanceWatermark(to: readRecord, isDeleted: false)
        try await eventually { sleeperB.sleepingCount == 1 }

        await appStateB.startRuntimeSuspension().value
        try await preRebuildListingEntered.wait()
        // Release listing BEFORE foreground rebuild runs (generation still matches startedRuntimeGeneration).
        releasePreRebuildListing.signal()
        try await preRebuildListingReturned.wait()
        await Task.yield()
        await notificationsB.drainNotificationCenterMutations()

        #expect(removedPreRebuild.withLock { $0.contains("earlier-read-b") })
        #expect(removedPreRebuild.withLock { $0.contains("old-read-b") })
        #expect(!removedPreRebuild.withLock { $0.contains("newer-unread-b") })
        await stopReadyRuntime(appStateB)
    }

    @Test func staleAttentionSnapshotDoesNotOverwriteNewerSuspensionReadOrSignOutSignIn() async throws {
        let appliedBadgeCounts = Mutex<[Int]>([])
        let notifications = AppNotifications.test(
            applicationBadgeCountSetter: { count in
                appliedBadgeCounts.withLock { $0.append(count) }
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: notifications
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]

        // Wait explicitly for the live attention stream's initial `.ready` snapshot to land and
        // settle before seeding `2`, so the initial snapshot cannot race in and overwrite it.
        try await eventually {
            guard let snapshot = appState.latestAccountAttention,
                  let entry = snapshot.accounts.first(where: { $0.accountIdHex == account.accountIdHex }),
                  case .ready = entry.state else {
                return false
            }
            return true
        }
        let initialGeneration = try #require(appState.latestAccountAttention?.subscriptionGeneration)
        await notifications.drainApplicationBadgeUpdates()

        // 1. Seed a higher attention snapshot (2), then drain attention as suspension does
        //    and commit a lower leased-client unread read (0).
        appState.applyAccountAttention(AccountAttentionSnapshotFfi(
            subscriptionGeneration: "pre-suspend",
            sequence: 1,
            accounts: [
                AccountAttentionEntryFfi(
                    accountIdHex: account.accountIdHex,
                    state: .ready(total: AccountAttentionTotalFfi(
                        unreadCount: 2, unreadMentionCount: 0,
                        unreadConversations: 1, attentionOnlyConversations: 0
                    ))
                ),
            ]
        ))
        await notifications.drainApplicationBadgeUpdates()
        #expect(appliedBadgeCounts.withLock { $0.last } == 2)

        await appState.drainUnreadSummaryRefresh()
        let liveClient = try #require(appState.client)
        await appState.refreshAccountUnreadSummaries(using: liveClient, awaitBadgeWrite: true)
        #expect(appliedBadgeCounts.withLock { $0.last } == 0)

        // Foreground refresh before the new attention subscription emits must NOT replay
        // the stale pre-suspension `2` snapshot or write `2` anywhere in the post-reset sequence.
        appliedBadgeCounts.withLock { $0.removeAll() }
        await appState.refreshAccountUnreadSummaries(awaitBadgeWrite: true)
        await notifications.drainApplicationBadgeUpdates()
        #expect(appState.accountUnreadSummary(forAccountIdHex: account.accountIdHex)?.unreadCount == 0)
        let postSuspensionWrites = appliedBadgeCounts.withLock { $0 }
        #expect(!postSuspensionWrites.contains(2))
        #expect(postSuspensionWrites.allSatisfy { $0 == 0 })

        // Wait explicitly for a fresh `.ready` snapshot from the restarted attention subscription
        // (ignoring stale replays and `.unavailable` entries) before seeding pre-sign-out `2`.
        try await eventually {
            guard let snapshot = appState.latestAccountAttention,
                  snapshot.subscriptionGeneration != "pre-suspend",
                  snapshot.subscriptionGeneration != initialGeneration,
                  let entry = snapshot.accounts.first(where: { $0.accountIdHex == account.accountIdHex }),
                  case .ready = entry.state else {
                return false
            }
            return true
        }
        await notifications.drainApplicationBadgeUpdates()
        #expect(!appliedBadgeCounts.withLock { $0 }.contains(2))

        // 2. Same guard across sign-out and subsequent sign-in: stale attention snapshot
        //    cannot restore a pre-sign-out count when refreshing before the subscription emits.
        appState.applyAccountAttention(AccountAttentionSnapshotFfi(
            subscriptionGeneration: "pre-signout",
            sequence: 2,
            accounts: [
                AccountAttentionEntryFfi(
                    accountIdHex: account.accountIdHex,
                    state: .ready(total: AccountAttentionTotalFfi(
                        unreadCount: 2, unreadMentionCount: 0,
                        unreadConversations: 1, attentionOnlyConversations: 0
                    ))
                ),
            ]
        ))
        await notifications.drainApplicationBadgeUpdates()
        #expect(appliedBadgeCounts.withLock { $0.last } == 2)

        appliedBadgeCounts.withLock { $0.removeAll() }
        let signedOut = await appState.signOut()
        #expect(signedOut)
        #expect(appState.activeAccountRef == nil)
        await appState.activateAccount(account.label)
        #expect(appState.activeAccountRef == account.label)
        #expect(appState.accounts.first(where: { $0.accountIdHex == account.accountIdHex })?.signedOut == false)
        await appState.refreshAccountUnreadSummaries(awaitBadgeWrite: true)
        await notifications.drainApplicationBadgeUpdates()
        #expect(appState.accountUnreadSummary(forAccountIdHex: account.accountIdHex)?.unreadCount != 2)
        try await eventually {
            appState.accountUnreadSummary(forAccountIdHex: account.accountIdHex)?.unreadCount == 0
        }
        await notifications.drainApplicationBadgeUpdates()
        let postSignOutWrites = appliedBadgeCounts.withLock { $0 }
        #expect(!postSignOutWrites.contains(2))
        #expect(postSignOutWrites.last == 0)

        await stopReadyRuntime(appState)
    }

    @Test func aggregateReadFailureBeforeFirstAttentionSkipsUnknownAndPreservesInMemoryBadge() async throws {
        let account = AccountSummaryFfi(
            label: "alice",
            accountIdHex: String(repeating: "a", count: 64),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )

        try await withTestClient { closedClient in
            try await closedClient.marmot.shutdownAndClose()

            // Case A: Known in-memory total exists -> thrown aggregate read publishes 4 (not 0).
            let badgesWithInMemory = Mutex<[Int]>([])
            let notificationsA = AppNotifications.test(
                applicationBadgeCountSetter: { count in badgesWithInMemory.withLock { $0.append(count) } }
            )
            let stateA = AppState.test(client: nil, notifications: notificationsA)
            notificationsA.configure(appState: stateA)
            stateA.setPhase(.ready)
            stateA.accountStore.accounts = [account]
            stateA.accountUnreadStore.applyAttention(
                AccountAttentionSnapshotFfi(
                    subscriptionGeneration: "seed",
                    sequence: 1,
                    accounts: [
                        AccountAttentionEntryFfi(
                            accountIdHex: account.accountIdHex,
                            state: .ready(total: AccountAttentionTotalFfi(
                                unreadCount: 4, unreadMentionCount: 0,
                                unreadConversations: 1, attentionOnlyConversations: 0
                            ))
                        ),
                    ]
                ),
                accounts: [account]
            )
            await stateA.refreshAccountUnreadSummaries(using: closedClient, awaitBadgeWrite: true)
            await notificationsA.drainApplicationBadgeUpdates()
            #expect(badgesWithInMemory.withLock { $0 } == [4])

            // Case B: No known total -> thrown aggregate read skips writing 0.
            let badgesWithoutTotal = Mutex<[Int]>([])
            let notificationsB = AppNotifications.test(
                applicationBadgeCountSetter: { count in badgesWithoutTotal.withLock { $0.append(count) } }
            )
            let stateB = AppState.test(client: nil, notifications: notificationsB)
            notificationsB.configure(appState: stateB)
            stateB.setPhase(.ready)
            stateB.accountStore.accounts = [account]
            await stateB.refreshAccountUnreadSummaries(using: closedClient, awaitBadgeWrite: true)
            await notificationsB.drainApplicationBadgeUpdates()
            #expect(badgesWithoutTotal.withLock { $0 }.isEmpty)
        }
    }

    @Test func suspensionReadFlushPreservesReusedNotificationIdentifierAdmittedDuringCleanup() async throws {
        let groupId = hex("cc")
        let earlierMessageId = hex("ca")
        let readMessageId = hex("cd")
        let reusedKey = "reused-notif-key"
        let earlierIdentifier = "wn.earlier-msg-1"
        let removedDelivered = Mutex<[String]>([])
        let scheduledIdentifier = Mutex<String?>(nil)
        let receivedLeasedClient = Mutex<Bool>(false)
        let listingEntered = TestLatch()
        let releaseListing = TestLatch()
        defer { releaseListing.signal() }
        let listingReturned = TestLatch()
        let accountRefBox = Mutex("")

        let notifications = AppNotifications.test(
            deliveredNotificationDescriptorsProvider: {
                listingEntered.signal()
                await releaseListing.hold()
                defer { listingReturned.signal() }
                let acctRef = accountRefBox.withLock { $0 }
                let identifier = scheduledIdentifier.withLock { $0 } ?? "wn.\(reusedKey)"
                // Snapshot captured before the newer notification reused `identifier`:
                // contains both an earlier message from the same chat AND the watermark
                // message whose identifier gets reused by the newer unread arrival.
                return [
                    DeliveredNotificationDescriptor(
                        identifier: earlierIdentifier,
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: "earlier-notif-key",
                            messageIdHex: earlierMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: identifier,
                        route: LocalNotificationRoute(
                            accountRef: acctRef,
                            groupIdHex: groupId,
                            notificationKey: reusedKey,
                            messageIdHex: readMessageId
                        ),
                        isMessageNotification: true,
                        isActionFailure: false
                    ),
                ]
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
            },
            notificationRequestScheduler: { request in
                scheduledIdentifier.withLock { $0 = request.identifier }
            }
        )

        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let expectedClient = try #require(appState.client)
        accountRefBox.withLock { $0 = account.label }
        let fullyReadRow = chatListRow(groupIdHex: groupId, title: "Chat", unreadCount: 0, lastReadMessageIdHex: readMessageId)
        let sleeper = ControlledSleeper()
        let orderKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: readMessageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 700,
            messageIdHex: readMessageId
        )
        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { $0 == readMessageId ? orderKey : nil },
            onChatListRowUpdated: nil,
            sleep: { try await sleeper.sleep($0) },
            markReadWithClient: { _, leasedClient, _, _, ids in
                if let leasedClient, leasedClient === expectedClient {
                    receivedLeasedClient.withLock { $0 = true }
                }
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: fullyReadRow, succeeded: true) }
            }
        )
        let readRecord = message(
            id: readMessageId,
            groupIdHex: groupId,
            sender: account.accountIdHex,
            plaintext: "old read",
            recordedAt: 700
        )
        marker.advanceWatermark(to: readRecord, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }

        // Start suspension; wait for the deferred delivered-notification listing to enter.
        let suspendTask = appState.startRuntimeSuspension()
        try await listingEntered.wait()

        // While the listing is in flight, admit a newer foreground notification reusing the
        // exact same identifier (even carrying the same message ID so removing the reused-ID
        // ownership guard would mistakenly withdraw this newly admitted notification).
        let newerUpdate = notificationUpdate(
            notificationKey: reusedKey,
            conversationKey: groupId,
            accountRef: account.label,
            accountIdHex: account.accountIdHex,
            groupIdHex: groupId,
            messageIdHex: readMessageId
        )
        await notifications.present(update: newerUpdate)
        let reusedIdentifier = try #require(scheduledIdentifier.withLock { $0 })

        releaseListing.signal()
        try await listingReturned.wait()
        await suspendTask.value
        await notifications.drainNotificationCenterMutations()

        // Suspension flush passed the leased client through the unified markRead dependency.
        #expect(receivedLeasedClient.withLock { $0 })
        // Newer foreground arrival downgraded conversation-wide wipe AND reused-ID guard protected
        // the newly admitted notification even though it reused `reusedIdentifier` with `readMessageId`.
        #expect(!removedDelivered.withLock { $0.contains(earlierIdentifier) })
        #expect(!removedDelivered.withLock { $0.contains(reusedIdentifier) })
        await stopReadyRuntime(appState)
    }

    @Test func backgroundSuspensionBoundsStalledBadgeWriteWhilePreservingQueueOrder() async throws {
        let appliedBadgeCounts = Mutex<[Int]>([])
        let stallNextBadgeWrite = Mutex(false)
        let armBadgeDrainSleep = Mutex(false)
        let badgeEntered = TestLatch()
        let releaseStalledBadge = TestLatch()
        defer { releaseStalledBadge.signal() }
        let badgeSleepEntered = TestLatch()
        let releaseBadgeSleep = TestLatch()
        defer { releaseBadgeSleep.signal() }

        let notifications = AppNotifications.test(
            applicationBadgeCountSetter: { count in
                let shouldStall = stallNextBadgeWrite.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldStall {
                    badgeEntered.signal()
                    await releaseStalledBadge.hold()
                }
                appliedBadgeCounts.withLock { $0.append(count) }
            },
            badgeDrainTimeout: .milliseconds(50),
            badgeDrainSleep: { _ in
                guard armBadgeDrainSleep.withLock({ $0 }) else {
                    try await parkUntilCancelled()
                    return
                }
                badgeSleepEntered.signal()
                await releaseBadgeSleep.hold()
            }
        )

        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        await appState.drainUnreadSummaryRefresh()
        await notifications.drainApplicationBadgeUpdates()
        appliedBadgeCounts.withLock { $0.removeAll() }
        let marmot = try #require(appState.client?.marmot)

        // Queue a stalled badge write before suspension begins.
        stallNextBadgeWrite.withLock { $0 = true }
        notifications.scheduleApplicationBadgeCount(4)
        try await badgeEntered.wait()

        // Start suspension: SQLCipher closes and suspension enters the bounded badge drain.
        armBadgeDrainSleep.withLock { $0 = true }
        let suspensionTask = appState.startRuntimeSuspension()
        try await badgeSleepEntered.wait()

        // Verify SQLCipher storage is already closed before the bounded badge drain even expires.
        #expect(marmot.storageIsClosed())
        #expect(appState.client == nil)

        // Expire the bounded drain timer while the badge write is still stalled -> suspension finishes promptly.
        releaseBadgeSleep.signal()
        await suspensionTask.value

        // Queue a newer badge write while the first is still stalled, then release the first:
        // serialized queue order is preserved (4 lands before 0).
        notifications.scheduleApplicationBadgeCount(0)
        releaseStalledBadge.signal()
        try await eventually {
            appliedBadgeCounts.withLock { $0 } == [4, 0]
        }
        await stopReadyRuntime(appState)
    }

    @Test func suspendPendingReadMarksPreservesInterruptedForegroundWatermarkWhenSuspensionFlushIdDiffers() async throws {
        let groupId = hex("ff")
        let firstMessageId = hex("11")
        let secondMessageId = hex("22")
        let suspensionEntered = TestLatch()
        let releaseSuspension = TestLatch()
        defer { releaseSuspension.signal() }
        let foregroundEntered = TestLatch()
        let releaseForeground = TestLatch()
        defer { releaseForeground.signal() }
        let publishedRowLastRead = Mutex<[String?]>([])
        let retryCommitted = Mutex(false)
        let sleeper = ControlledSleeper()
        let firstKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: firstMessageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 800,
            messageIdHex: firstMessageId
        )
        let secondKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: secondMessageId,
            sourceEpoch: 1,
            kind: MessageSemantics.kindChat,
            timelineAt: 810,
            messageIdHex: secondMessageId
        )

        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let leasedClient = try #require(appState.client)
        let callIndex = Mutex(0)

        let marker = ConversationReadMarker(
            groupIdHex: groupId,
            appState: appState,
            orderKey: { id in
                switch id {
                case firstMessageId: firstKey
                case secondMessageId: secondKey
                default: nil
                }
            },
            onChatListRowUpdated: { row in
                publishedRowLastRead.withLock { $0.append(row.lastReadMessageIdHex) }
            },
            sleep: { try await sleeper.sleep($0) },
            markReadWithClient: { _, client, _, _, ids in
                let idx = callIndex.withLock { n -> Int in
                    n += 1
                    return n
                }
                if idx == 1 {
                    // Suspension flush A (receives leased client) holds while foreground flush B starts.
                    #expect(client === leasedClient)
                    suspensionEntered.signal()
                    await releaseSuspension.hold()
                    let staleRow = chatListRow(groupIdHex: groupId, title: "Chat", unreadCount: 1, lastReadMessageIdHex: firstMessageId)
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: staleRow, succeeded: true) }
                }
                if idx == 2 {
                    // Foreground flush B runs in flight while suspension flush A is still awaiting.
                    #expect(client == nil)
                    foregroundEntered.signal()
                    await releaseForeground.hold()
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: false) }
                }
                // Retry of watermark 2 after suspension flush A finished and second suspension interrupted B.
                retryCommitted.withLock { $0 = true }
                let finalRow = chatListRow(groupIdHex: groupId, title: "Chat", unreadCount: 0, lastReadMessageIdHex: secondMessageId)
                return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: finalRow, succeeded: true) }
            }
        )

        // 1. Park watermark 1 and start suspension flush A so `suspensionFlushID` is non-nil.
        let firstRecord = message(id: firstMessageId, groupIdHex: groupId, sender: account.accountIdHex, plaintext: "m1", recordedAt: 800)
        marker.advanceWatermark(to: firstRecord, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }
        let suspensionTask = Task { @MainActor in
            await marker.flushPendingReadMarksForSuspension(using: leasedClient)
        }
        try await suspensionEntered.wait()

        // 2. Foreground returns early while suspension flush A is still awaiting, and watermark 2 starts foreground flush B.
        let secondRecord = message(id: secondMessageId, groupIdHex: groupId, sender: account.accountIdHex, plaintext: "m2", recordedAt: 810)
        marker.advanceWatermark(to: secondRecord, isDeleted: false)
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await foregroundEntered.wait()

        // 3. A second suspension interrupts foreground flush B while suspension flush A is still awaiting
        //    (`suspensionFlushID` is still non-nil for A, while `inFlightFlush` belongs to B).
        //    Watermark 2 (and its accountRef) must be preserved for retry immediately.
        marker.suspendPendingReadMarks()
        #expect(marker.highestReadWatermark?.messageIdHex == secondMessageId)

        // 4. Suspension flush A succeeds while foreground flush B finishes its interrupted call:
        //    A must NOT publish its stale row (superseded by B) and must NOT clear `pendingAccountRef`
        //    for watermark 2.
        releaseSuspension.signal()
        let firstSucceeded = await suspensionTask.value
        #expect(firstSucceeded)
        #expect(publishedRowLastRead.withLock { $0 }.isEmpty)

        releaseForeground.signal()
        await Task.yield()

        #expect(marker.highestReadWatermark?.messageIdHex == secondMessageId)
        marker.flushIfNeeded()
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { retryCommitted.withLock { $0 } }
        #expect(publishedRowLastRead.withLock { $0 } == [secondMessageId])
        await stopReadyRuntime(appState)
    }

    @Test func signOutRefreshWithHeldAttentionStreamPrunesDepartingProfileFromBadge() async throws {
        let badges = Mutex<[Int]>([])
        let notifications = AppNotifications.test(
            applicationBadgeCountSetter: { count in badges.withLock { $0.append(count) } }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let accountA = seeded.accounts[0]
        let accountB = AccountSummaryFfi(
            label: "departing-profile",
            accountIdHex: hex("bb"),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )

        // Wait explicitly for the live attention stream's real initial snapshot for accountA
        // (`summary(forAccountIdHex:)` stays `nil` until the first snapshot actually lands,
        // whereas `applicationBadgeCount()` already reports 0 on an empty store).
        try await eventually {
            appState.accountUnreadStore.summary(forAccountIdHex: accountA.accountIdHex) != nil
        }
        await notifications.drainApplicationBadgeUpdates()

        // Seed both profiles' known unread totals (2 + 5 = 7) while the same live attention stream
        // stays parked on `nextCancellable()`.
        appState.accountStore.accounts = [accountA, accountB]
        appState.applyAccountAttention(
            AccountAttentionSnapshotFfi(
                subscriptionGeneration: "held-stream",
                sequence: 1,
                accounts: [
                    AccountAttentionEntryFfi(
                        accountIdHex: accountA.accountIdHex,
                        state: .ready(total: AccountAttentionTotalFfi(
                            unreadCount: 2, unreadMentionCount: 0,
                            unreadConversations: 1, attentionOnlyConversations: 0
                        ))
                    ),
                    AccountAttentionEntryFfi(
                        accountIdHex: accountB.accountIdHex,
                        state: .ready(total: AccountAttentionTotalFfi(
                            unreadCount: 5, unreadMentionCount: 0,
                            unreadConversations: 1, attentionOnlyConversations: 0
                        ))
                    ),
                ]
            )
        )
        await notifications.drainApplicationBadgeUpdates()
        #expect(badges.withLock { $0.last } == 7)

        // Drive real account-exit refresh (`leaveUnlinkedAccount`) without stopping or replacing the
        // held `attentionTask`: `leaveUnlinkedAccount` clears `latestAccountAttention` and runs
        // `refreshAccounts()`, which refreshes `accounts` to `[accountA]` while the same attention
        // stream remains held. `refreshAccountUnreadSummaries()` must prune `accountB` and drop the
        // badge directly from 7 to 2.
        await appState.leaveUnlinkedAccount(accountIdHex: accountB.accountIdHex)
        await notifications.drainApplicationBadgeUpdates()

        #expect(appState.accountUnreadStore.badgeCount(forAccountIdHex: accountB.accountIdHex) == nil)
        #expect(appState.accountUnreadStore.badgeCount(forAccountIdHex: accountA.accountIdHex) == 2)
        #expect(appState.accountUnreadStore.applicationBadgeCount() == 2)
        #expect(badges.withLock { $0.last } == 2)
        await stopReadyRuntime(appState)
    }

    @Test func concurrentSuspensionAndForegroundFlushesPreserveNewerOffWindowMarkerInBothOrders() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let leasedClient = try #require(appState.client)

        let groupId = hex("b9")
        let firstMessageId = hex("c1")
        let secondMessageId = hex("c2")
        let offWindowFromA = hex("e1")
        let offWindowFromB = hex("e2")
        let firstKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: firstMessageId, sourceEpoch: 1,
            kind: MessageSemantics.kindChat, timelineAt: 900, messageIdHex: firstMessageId
        )
        let secondKey = TimelineHistoryOrderKey(
            sourceMessageIdHex: secondMessageId, sourceEpoch: 1,
            kind: MessageSemantics.kindChat, timelineAt: 910, messageIdHex: secondMessageId
        )

        func runOrder(finishNewerFirst: Bool) async throws -> String? {
            let sleeper = ControlledSleeper()
            let suspensionEntered = TestLatch()
            let releaseSuspension = TestLatch()
            let foregroundEntered = TestLatch()
            let releaseForeground = TestLatch()
            defer {
                releaseSuspension.signal()
                releaseForeground.signal()
            }
            let callIndex = Mutex(0)

            let marker = ConversationReadMarker(
                groupIdHex: groupId,
                appState: appState,
                orderKey: { id in
                    switch id {
                    case firstMessageId: firstKey
                    case secondMessageId: secondKey
                    default: nil
                    }
                },
                onChatListRowUpdated: nil,
                sleep: { try await sleeper.sleep($0) },
                markReadWithClient: { _, _, _, _, ids in
                    let idx = callIndex.withLock { n -> Int in
                        n += 1
                        return n
                    }
                    if idx == 1 {
                        suspensionEntered.signal()
                        await releaseSuspension.hold()
                        let rowA = chatListRow(
                            groupIdHex: groupId, title: "Chat", unreadCount: 2,
                            lastReadMessageIdHex: offWindowFromA
                        )
                        return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: rowA, succeeded: true) }
                    }
                    foregroundEntered.signal()
                    await releaseForeground.hold()
                    let rowB = chatListRow(
                        groupIdHex: groupId, title: "Chat", unreadCount: 1,
                        lastReadMessageIdHex: offWindowFromB
                    )
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: rowB, succeeded: true) }
                }
            )

            // Start older suspension flush A, then newer foreground flush B while A is in flight.
            marker.advanceWatermark(
                to: message(id: firstMessageId, groupIdHex: groupId, sender: account.accountIdHex, plaintext: "m1", recordedAt: 900),
                isDeleted: false
            )
            try await eventually { sleeper.sleepingCount == 1 }
            let suspensionTask = Task { @MainActor in
                await marker.flushPendingReadMarksForSuspension(using: leasedClient)
            }
            try await suspensionEntered.wait()

            marker.advanceWatermark(
                to: message(id: secondMessageId, groupIdHex: groupId, sender: account.accountIdHex, plaintext: "m2", recordedAt: 910),
                isDeleted: false
            )
            try await eventually { sleeper.sleepingCount == 1 }
            sleeper.releaseAll()
            try await foregroundEntered.wait()

            if finishNewerFirst {
                // Newer foreground flush B finishes first and sets off-window marker B;
                // older suspension flush A finishing afterward must NOT overwrite or clear it.
                releaseForeground.signal()
                try await eventually { marker.readBoundary.unplacedSavedMarker?.messageIdHex == offWindowFromB }
                releaseSuspension.signal()
                #expect(await suspensionTask.value)
            } else {
                // Older suspension flush A finishes first and sets off-window marker A;
                // newer foreground flush B finishing afterward advances it to B.
                releaseSuspension.signal()
                #expect(await suspensionTask.value)
                #expect(marker.readBoundary.unplacedSavedMarker?.messageIdHex == offWindowFromA)
                releaseForeground.signal()
                try await eventually { marker.readBoundary.unplacedSavedMarker?.messageIdHex == offWindowFromB }
            }
            return marker.readBoundary.unplacedSavedMarker?.messageIdHex
        }

        #expect(try await runOrder(finishNewerFirst: true) == offWindowFromB)
        #expect(try await runOrder(finishNewerFirst: false) == offWindowFromB)
        await stopReadyRuntime(appState)
    }

    @Test func stalledBadgeSetterInScheduledRefreshDoesNotBlockRuntimeSuspension() async throws {
        let holdNextBadgeWrite = Mutex(false)
        let badgeWriteEntered = TestLatch()
        let releaseBadgeWrite = TestLatch()
        defer { releaseBadgeWrite.signal() }
        let notifications = AppNotifications.test(
            applicationBadgeCountSetter: { _ in
                let shouldHold = holdNextBadgeWrite.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldHold {
                    badgeWriteEntered.signal()
                    await releaseBadgeWrite.hold()
                }
            },
            badgeDrainTimeout: .milliseconds(60),
            badgeDrainSleep: { _ in }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let account = seeded.accounts[0]

        try await eventually {
            appState.accountUnreadStore.summary(forAccountIdHex: account.accountIdHex) != nil
        }
        await notifications.drainApplicationBadgeUpdates()

        // Clear latestAccountAttention without cancelling attentionTask via a departing-profile exit,
        // then stall the badge setter and fire `scheduleAccountUnreadSummaryRefresh()`.
        await appState.leaveUnlinkedAccount(accountIdHex: hex("ff"))
        await notifications.drainApplicationBadgeUpdates()

        holdNextBadgeWrite.withLock { $0 = true }
        appState.scheduleAccountUnreadSummaryRefresh()
        try await badgeWriteEntered.wait()

        // Runtime suspension must still close storage and complete within the bounded badge-drain timeout
        // instead of hanging forever inside `drainUnreadSummaryRefresh()`.
        await appState.startRuntimeSuspension().value
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.client == nil)
        releaseBadgeWrite.signal()
        await notifications.drainApplicationBadgeUpdates()
        await stopReadyRuntime(appState)
    }

    @Test func failedSuspensionUnreadSummaryRefreshDoesNotMarkRemovedProfileUnavailable() async throws {
        let accountA = AccountSummaryFfi(
            label: "alice",
            accountIdHex: String(repeating: "a", count: 64),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let accountB = AccountSummaryFfi(
            label: "bob",
            accountIdHex: String(repeating: "b", count: 64),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )

        try await withTestClient { closedClient in
            try await closedClient.marmot.shutdownAndClose()

            let badges = Mutex<[Int]>([])
            let notifications = AppNotifications.test(
                applicationBadgeCountSetter: { count in badges.withLock { $0.append(count) } }
            )
            let state = AppState.test(client: nil, notifications: notifications)
            notifications.configure(appState: state)
            state.setPhase(.ready)
            state.accountStore.accounts = [accountA, accountB]
            state.accountUnreadStore.applyAttention(
                AccountAttentionSnapshotFfi(
                    subscriptionGeneration: "seed",
                    sequence: 1,
                    accounts: [
                        AccountAttentionEntryFfi(
                            accountIdHex: accountA.accountIdHex,
                            state: .ready(total: AccountAttentionTotalFfi(
                                unreadCount: 2, unreadMentionCount: 0,
                                unreadConversations: 1, attentionOnlyConversations: 0
                            ))
                        ),
                    ]
                ),
                accounts: [accountA]
            )

            // Simulate profile B being signed out / removed while the unread summary read is in flight.
            state.beforeUnreadSummaryRefreshForTesting = {
                state.accountStore.accounts = [accountA]
            }
            await state.refreshAccountUnreadSummaries(using: closedClient, awaitBadgeWrite: true)
            await notifications.drainApplicationBadgeUpdates()

            // Profile B was removed, so it must NOT be marked unavailable or suppress A's known badge of 2.
            #expect(!state.accountUnreadStore.unavailableAccountIds.contains(accountB.accountIdHex))
            #expect(state.accountUnreadStore.applicationBadgeCount() == 2)
            #expect(badges.withLock { $0.last } == 2)
        }
    }

    @Test func suspensionClosesStorageBeforeForegroundMutationLeaseDrains() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()

        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }

        try await eventually {
            marmot.storageIsClosed()
        }

        #expect(!suspensionCompleted)
        #expect(appState.client == nil)

        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await suspension.value
        await observer.value

        #expect(suspensionCompleted)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        resetPersistedActiveAccountRef()
    }

    @Test func backgroundSuspensionWaitsForDraftFlushBeforeClosingSQLCipher() async throws {
        // The drain timeout never fires: on a loaded machine the flush can
        // outlast the real 2 s bound, which the stuck-lease test below covers.
        let drainTimeout = ControlledSleeper()
        let seeded = try await readyAppStateWithCreatedIdentities(
            mutationDrainSleeper: { try await drainTimeout.sleep($0) }
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]
        let client = try #require(appState.client)
        let created = try await client.createGroupWithOptionsDetailed(
            accountRef: account.label,
            name: "Draft Flush",
            memberRefs: [],
            options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
        ).requireCreated()

        // Record an unflushed composer edit, then simulate the real iOS
        // `.active → .inactive → .background` transition.
        appState.conversationDraftStore.setDraft(
            ConversationDraftSnapshot(
                canonicalText: "Last keystrokes before backgrounding",
                replyToMessageIdHex: nil,
                mediaAttachments: []
            ),
            accountRef: account.label,
            groupIdHex: created.groupIdHex
        )
        appState.setAppSceneActive(false)
        await appState.startRuntimeSuspension().value

        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        // Rebuild the runtime and verify the draft was flushed to SQLCipher
        // before suspension closed storage.
        await appState.startForegroundActivation().value
        let restored = try #require(appState.client)
        let persisted = try await restored.messageDraft(
            accountRef: account.label,
            groupIdHex: created.groupIdHex
        )
        #expect(persisted?.content == "Last keystrokes before backgrounding")

        await stopReadyRuntime(appState)
    }

    @Test func backgroundSuspensionBoundedTimeoutFallsThroughToStorageCloseOnStuckLease() async throws {
        let sleeperEntered = TestLatch()
        let sleeperRelease = TestLatch()
        let appState = try testAppState(
            mutationDrainSleeper: { _ in
                sleeperEntered.signal()
                try await sleeperRelease.wait()
            }
        )
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()

        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }

        // Suspension waits inside the bounded pre-close timeout while the
        // mutation lease is active; storage stays open until timeout fires.
        try await sleeperEntered.wait()
        #expect(!marmot.storageIsClosed())
        #expect(appState.client != nil)

        // Once the bounded timeout expires, terminal storage closure runs even
        // though the stuck mutation lease has not been released yet.
        sleeperRelease.signal()
        try await eventually {
            marmot.storageIsClosed()
        }
        #expect(!suspensionCompleted)
        #expect(appState.client == nil)

        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await suspension.value
        await observer.value

        #expect(suspensionCompleted)
        #expect(appState.runtimeSuspendedForBackground)
        resetPersistedActiveAccountRef()
    }

    @Test func backgroundToActiveToBackgroundDuringDrainStillClosesStorage() async throws {
        let catchUp = NotificationCatchUpStub()
        let sleeperEntered = TestLatch()
        let sleeperExited = TestLatch()
        let checkpoint = AsyncTestCheckpoint()
        let appState = try testAppState(
            catchUp: catchUp,
            mutationDrainSleeper: { _ in
                defer { sleeperExited.signal() }
                sleeperEntered.signal()
                try await parkUntilCancelled()
            }
        )
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        appState.setAppSceneActive(true)

        // Park a connectivity catch-up task so aborting suspension pauses in
        // `drainForegroundMaintenance` before returning.
        catchUp.onCatchUp = {
            await checkpoint.pause()
        }
        appState.scheduleConnectivityCatchUp()
        await checkpoint.waitUntilPaused()
        catchUp.onCatchUp = nil

        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()

        // 1. Background: suspension parks in the pre-close mutation wait.
        let suspension1 = appState.startRuntimeSuspension()
        try await sleeperEntered.wait()

        // 2. Return to active: wakes the pre-close wait, cancels its timeout
        //    task (`sleeperExited`), and enters the abort drain (parked on
        //    `checkpoint`).
        _ = appState.startForegroundActivation()
        try await sleeperExited.wait()
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)

        // 3. Background again while the abort drain is still parked: the reused
        //    suspension task must interrupt the abort drain and close storage
        //    BEFORE the parked relay catch-up finishes (preventing 0xdead10cc).
        let suspension2 = appState.startRuntimeSuspension()
        try await eventually {
            marmot.storageIsClosed() && appState.runtimeSuspendedForBackground
        }
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await checkpoint.release()
        await suspension1.value
        await suspension2.value

        #expect(marmot.storageIsClosed())
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        resetPersistedActiveAccountRef()
    }

    @Test func backgroundToActiveToInactiveDuringDrainKeepsLiveRuntime() async throws {
        let catchUp = NotificationCatchUpStub()
        let sleeperEntered = TestLatch()
        let sleeperExited = TestLatch()
        let checkpoint = AsyncTestCheckpoint()
        let appState = try testAppState(
            catchUp: catchUp,
            mutationDrainSleeper: { _ in
                defer { sleeperExited.signal() }
                sleeperEntered.signal()
                try await parkUntilCancelled()
            }
        )
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        appState.setAppSceneActive(true)
        let initialClient = try #require(appState.client)
        let initialGeneration = appState.runtimeGeneration

        // Park connectivity catch-up so the abort drain suspends.
        catchUp.onCatchUp = {
            await checkpoint.pause()
        }
        appState.scheduleConnectivityCatchUp()
        await checkpoint.waitUntilPaused()
        catchUp.onCatchUp = nil

        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let suspension = appState.startRuntimeSuspension()
        try await sleeperEntered.wait()

        // Return to active (aborts suspension) and immediately lose active focus
        // to a transient `.inactive` overlay such as Face ID App Lock while the
        // abort drain is still parked.
        _ = appState.startForegroundActivation()
        try await sleeperExited.wait()
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        appState.setAppSceneActive(false)

        await checkpoint.release()
        await suspension.value

        // Transient `.inactive` must NOT revive the abandoned suspension.
        #expect(!initialClient.marmot.storageIsClosed())
        #expect(appState.client === initialClient)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == initialGeneration)
        await stopReadyRuntime(appState)
    }

    @Test func abortedSuspensionRestartsNotificationSubscriptionOnForegroundReturn() async throws {
        let sleeperEntered = TestLatch()
        let sleeperExited = TestLatch()
        let appState = try testAppState(
            mutationDrainSleeper: { _ in
                defer { sleeperExited.signal() }
                sleeperEntered.signal()
                try await parkUntilCancelled()
            }
        )
        await appState.bootstrap()
        _ = try await appState.createIdentity()
        appState.setAppSceneActive(true)
        let initialClient = try #require(appState.client)
        let initialGeneration = appState.runtimeGeneration
        try await eventually { appState.notificationSubscriptionActive }

        // Start a background suspension (which cancels the notification
        // subscription synchronously), then return to active before storage closes.
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let suspension = appState.startRuntimeSuspension()
        try await sleeperEntered.wait()
        #expect(!appState.notificationSubscriptionActive)

        let activation = appState.startForegroundActivation()
        try await sleeperExited.wait()
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await suspension.value
        await activation.value

        // Non-restart foreground resume keeps the same runtime and restores
        // the notification subscription that the aborted suspension stopped.
        #expect(appState.client === initialClient)
        #expect(appState.runtimeGeneration == initialGeneration)
        #expect(!appState.runtimeSuspendedForBackground)
        try await eventually { appState.notificationSubscriptionActive }
        await stopReadyRuntime(appState)
    }

    @Test func foregroundActivationRecoversAfterSecondBackgroundDuringPostCloseDrain() async throws {
        let catchUp = NotificationCatchUpStub()
        let checkpoint = AsyncTestCheckpoint()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        appState.setAppSceneActive(true)
        let generationBefore = appState.runtimeGeneration

        // Park connectivity catch-up so terminal suspension stays alive in its
        // post-close maintenance drain after SQLCipher is already closed.
        catchUp.onCatchUp = {
            await checkpoint.pause()
        }
        appState.scheduleConnectivityCatchUp()
        await checkpoint.waitUntilPaused()
        catchUp.onCatchUp = nil

        let initialClient = try #require(appState.client)
        let suspension1 = appState.startRuntimeSuspension()
        try await eventually {
            initialClient.marmot.storageIsClosed() && appState.runtimeSuspendedForBackground
        }
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        // Activate during the post-close drain, then immediately background
        // again before the drain finishes. The cancelled activation slot must
        // be cleared so the next foreground activation rebuilds the runtime.
        let cancelledActivation = appState.startForegroundActivation()
        let suspension2 = appState.startRuntimeSuspension()
        await checkpoint.release()
        await suspension1.value
        await suspension2.value
        await cancelledActivation.value

        let recoveredActivation = appState.startForegroundActivation()
        await recoveredActivation.value

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.client != nil)
        #expect(appState.runtimeGeneration == generationBefore + 1)
        await stopReadyRuntime(appState)
    }

    @Test func foregroundActivationCompletesWhileEarlierAbortedCatchUpDrainIsStillHeld() async throws {
        let catchUp = NotificationCatchUpStub()
        let checkpoint = AsyncTestCheckpoint()
        let sleeperEntered = TestLatch()
        let sleeperExited = TestLatch()
        let seeded = try await readyAppStateWithCreatedIdentities(
            catchUp: catchUp,
            mutationDrainSleeper: { _ in
                defer { sleeperExited.signal() }
                sleeperEntered.signal()
                try await parkUntilCancelled()
            }
        )
        let appState = seeded.appState
        appState.setAppSceneActive(true)
        let generationBefore = appState.runtimeGeneration

        // Park connectivity catch-up and hold a mutation lease so Suspension A
        // aborts before storage close and parks the catch-up drain.
        catchUp.onCatchUp = {
            await checkpoint.pause()
        }
        appState.scheduleConnectivityCatchUp()
        await checkpoint.waitUntilPaused()
        catchUp.onCatchUp = nil

        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let suspensionA = appState.startRuntimeSuspension()
        try await sleeperEntered.wait()

        let activationA = appState.startForegroundActivation()
        try await sleeperExited.wait()
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await suspensionA.value
        await activationA.value

        // Run Suspension B to terminal storage closure while Suspension A's
        // parked catch-up is STILL held.
        let initialClient = try #require(appState.client)
        let suspensionB = appState.startRuntimeSuspension()
        try await eventually {
            initialClient.marmot.storageIsClosed() && appState.runtimeSuspendedForBackground
        }

        // Foreground activation must NOT stall behind Suspension A's unrelated
        // parked catch-up drain: it must rebuild the runtime immediately while
        // `checkpoint` is still held.
        let resumedActivation = appState.startForegroundActivation()
        await resumedActivation.value

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        let replacementClient = try #require(appState.client)
        #expect(appState.runtimeGeneration == generationBefore + 1)

        // Backgrounding again while Suspension A's parked catch-up is STILL
        // held must start a fresh suspension task and close the replacement
        // runtime rather than joining Suspension B's already-closed drain.
        let suspensionC = appState.startRuntimeSuspension()
        try await eventually {
            replacementClient.marmot.storageIsClosed()
                && appState.client == nil
                && appState.runtimeSuspendedForBackground
        }

        await checkpoint.release()
        await suspensionB.value
        await suspensionC.value
        await stopReadyRuntime(appState)
    }

    @Test(.sharedAvatarCacheAccess) func backgroundErasureRecoveryBecomesActionableWhileEarlierCatchUpDrainIsStillHeld() async throws {
        let catchUp = NotificationCatchUpStub()
        let catchUpCheckpoint = AsyncTestCheckpoint()
        let sleeperEntered = TestLatch()
        let sleeperExited = TestLatch()
        let failErasureClose = Mutex(false)
        let closeEntered = TestLatch()
        let closeRelease = TestLatch()
        let appState = try ownedAppState(
            client: try ownedTestClient(),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults,
            runtimeCloser: { client in
                if failErasureClose.withLock({ $0 }) {
                    failErasureClose.withLock { $0 = false }
                    closeEntered.signal()
                    await closeRelease.hold()
                    try? await client.marmot.shutdownAndClose()
                    throw MarmotKitError.Io(details: "simulated erasure close failure")
                }
                try await client.marmot.shutdownAndClose()
            },
            mutationDrainSleeper: { _ in
                defer { sleeperExited.signal() }
                sleeperEntered.signal()
                try await parkUntilCancelled()
            },
            notificationCatchUpCalls: catchUp.calls
        )
        appState.setAppSceneActive(true)
        await appState.bootstrap()
        _ = try await appState.createIdentity()

        // Park connectivity catch-up and abort Suspension A so an unrelated
        // catch-up drain sits in `pendingMaintenanceDrains`.
        catchUp.onCatchUp = { await catchUpCheckpoint.pause() }
        appState.scheduleConnectivityCatchUp()
        await catchUpCheckpoint.waitUntilPaused()
        catchUp.onCatchUp = nil

        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        let suspensionA = appState.startRuntimeSuspension()
        try await sleeperEntered.wait()
        let activationA = appState.startForegroundActivation()
        try await sleeperExited.wait()
        appState.runtimeLifecycle.endForegroundRuntimeMutation(lease)
        await suspensionA.value
        await activationA.value

        // Start erasure, enter `closeForAppErasure()`, then background the app
        // so Suspension B queues behind erasure's storage-close gate while
        // Suspension A's parked catch-up is STILL held.
        failErasureClose.withLock { $0 = true }
        let erasureTask = Task { @MainActor () -> Bool in
            do {
                try await appState.eraseAppData()
                return true
            } catch {
                return false
            }
        }
        try await closeEntered.wait()
        let suspensionB = appState.startRuntimeSuspension()
        await Task.yield()

        // Let erasure's close fail. `suspendAfterBackgroundErasure()` must join
        // only Suspension B's storage-close slot (not `drainPendingMaintenanceDrains`)
        // so `eraseAppData()` finishes and latches recovery while `catchUpCheckpoint`
        // is still parked, and returning to foreground makes recovery actionable.
        closeRelease.signal()
        let succeeded = await erasureTask.value
        #expect(!succeeded)
        #expect(appState.erasureState.needsRecovery)
        #expect(!appState.erasureState.recoveryInProgress)
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await appState.startForegroundActivation().value
        #expect(appState.client != nil)
        #expect(appState.erasureState.shouldPresentRecovery(
            runtimeReady: appState.canUseRuntimeForLocalForegroundWork
        ))

        await catchUpCheckpoint.release()
        await suspensionB.value
        await stopReadyRuntime(appState)
    }

    @Test func transientInactiveToActiveKeepsLiveRuntimeAndRestoresPushRegistration() async throws {
        let catchUp = NotificationCatchUpStub()
        var remoteRegisterCalls = 0
        let registering = TestLatch()
        let release = TestLatch()
        defer { release.signal() }
        var holdsRegistration = false
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { true },
            authorizationStatusProvider: {
                if holdsRegistration {
                    registering.signal()
                    try? await release.wait()
                }
                return .authorized
            },
            remoteNotificationRegistrar: { remoteRegisterCalls += 1 }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: notifications,
            catchUp: catchUp
        )
        let appState = seeded.appState
        appState.setAppSceneActive(true)
        let generation = appState.runtimeGeneration
        let initialClient = try #require(appState.client)
        var catchUpAttempts = 0
        catchUp.onCatchUp = { catchUpAttempts += 1 }
        try await eventually { remoteRegisterCalls >= 1 }
        holdsRegistration = true
        appState.scheduleNativePushRegistrationIfEnabled()
        try await registering.wait()
        let registrationsBeforeInactive = remoteRegisterCalls

        // Transient `.inactive → .active` (Face ID, Control Center, Notification
        // Center, App Switcher) keeps the runtime live (no rebuild / generation
        // bump) while still restoring foreground maintenance such as push
        // registration that `.inactive` cancelled.
        appState.setAppSceneActive(false)
        holdsRegistration = false
        release.signal()
        await appState.startForegroundActivation().value
        // The cancelled registration still asks iOS once; the restored one asks again.
        try await eventually { catchUpAttempts >= 1 && remoteRegisterCalls >= registrationsBeforeInactive + 2 }

        // That one has finished, so another interruption has nothing to make up for.
        let registrationsAfterReturn = remoteRegisterCalls
        appState.setAppSceneActive(false)
        await appState.startForegroundActivation().value
        await appState.drainUnreadSummaryRefresh()
        #expect(remoteRegisterCalls == registrationsAfterReturn)
        catchUp.onCatchUp = nil

        #expect(appState.isAppSceneActive)
        #expect(!appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)
        #expect(appState.client === initialClient)

        // Real `.background → .active` rebuilds the runtime and bumps generation.
        await appState.startRuntimeSuspension().value
        await appState.startForegroundActivation().value
        #expect(appState.runtimeGeneration == generation + 1)
        await stopReadyRuntime(appState)
    }

    @Test func suspensionClosesStorageBeforeConnectivityCatchUpDrains() async throws {
        let catchUp = NotificationCatchUpStub()
        let seeded = try await readyAppStateWithCreatedIdentities(catchUp: catchUp)
        let appState = seeded.appState
        let checkpoint = AsyncTestCheckpoint()

        await appState.startRuntimeSuspension().value
        catchUp.onCatchUp = {
            await checkpoint.pause()
        }
        let activation = appState.startForegroundActivation()
        await checkpoint.waitUntilPaused()
        await activation.value
        let liveClient = try #require(appState.client)
        let marmot = liveClient.marmot

        let suspension = appState.startRuntimeSuspension()
        var suspensionCompleted = false
        let observer = Task { @MainActor in
            await suspension.value
            suspensionCompleted = true
        }
        try await eventually {
            marmot.storageIsClosed()
        }

        #expect(!suspensionCompleted)
        #expect(appState.client == nil)

        await checkpoint.release()
        await suspension.value
        await observer.value
        catchUp.onCatchUp = nil

        #expect(suspensionCompleted)
        #expect(appState.client == nil)

        resetPersistedActiveAccountRef()
    }

    @Test func suspendedRuntimeAccessAndForegroundMutationsFailWithoutRebuilding() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value

        #expect(!appState.canRefreshProfiles)
        #expect(throws: ForegroundRuntimeMutationError.self) {
            _ = try appState.currentMarmotClient()
        }
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            _ = try await appState.createIdentity()
        }
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            _ = try await appState.setAuditLogEnabled(true)
        }
        await #expect(throws: ForegroundRuntimeMutationError.self) {
            _ = try await appState.saveUsageDiagnosticsConsent(false)
        }

        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)

        resetPersistedActiveAccountRef()
    }

    /// A badge refresh with no leased client must never resurrect the durable
    /// runtime while it is suspended — that would strand a background `.advance`
    /// runtime holding the App Group SQLite lock (the notification-action lease
    /// exists precisely to avoid this). The refresh degrades to a no-op. This is
    /// the fleet-footed guard for the class of
    /// bug where background code reaches the plain runtime accessor: it can be
    /// driven without a relay, which the notification-action content operations
    /// (send / mark-read) would require.
    @Test func unreadSummaryRefreshWithoutLeaseNeverRebuildsSuspendedRuntime() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let generation = appState.runtimeGeneration

        await appState.startRuntimeSuspension().value
        #expect(appState.client == nil)

        await appState.refreshAccountUnreadSummaries()

        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)
        #expect(appState.runtimeGeneration == generation)

        await stopReadyRuntime(appState)
    }

    /// MDK keeps the encryption state of chats the user deleted, and can set
    /// those aside too. The notice tells the user to open the chat.
    @Test func theRepairNoticeNamesTheChatAndSkipsDeletedOnes() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = try #require(appState.activeAccount)
        let generation = try #require(appState.runtimeEventsGeneration)
        let client = try appState.currentMarmotClient()
        let chat = try await client.createGroupWithOptionsDetailed(
            accountRef: account.label, name: "Listed", memberRefs: [],
            options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
        ).requireCreated()
        appState.dismissToast()

        await appState.runtimeEvents.announceChatToRepair(
            accountID: account.accountIdHex, groupID: hex("99"), generation: generation, host: appState)
        #expect(appState.activeToast == nil)

        await appState.runtimeEvents.announceChatToRepair(
            accountID: account.accountIdHex, groupID: chat.groupIdHex, generation: generation, host: appState)
        #expect(appState.activeToast?.message?.contains("Listed") == true)
        await stopReadyRuntime(appState)
    }

    @Test func auditLogSettingChangeHotSwapsWithoutRestartingRuntime() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState

        let generation = appState.runtimeGeneration
        let telemetryBefore = try await appState.deviceDiagnosticsSnapshot()?.settings
        let settings = try await appState.setAuditLogEnabled(true)

        #expect(settings.enabled)
        let maybeReloadedSettings = try await appState.auditLogSettings()
        let reloadedSettings = try #require(maybeReloadedSettings)
        #expect(reloadedSettings.enabled)
        #expect(appState.runtimeGeneration == generation)
        #expect(appState.phase == .ready)
        #expect(appState.client != nil)
        #expect(appState.client?.marmot.isStopping() == false)

        let recordingFiles = try #require(try await appState.auditLogFiles())
        #expect(!recordingFiles.isEmpty)
        let disabled = try await appState.setAuditLogEnabled(false)
        #expect(!disabled.enabled)
        #expect(try await appState.auditLogSettings()?.enabled == false)
        let retainedFiles = try #require(try await appState.auditLogFiles())
        #expect(!retainedFiles.isEmpty)
        #expect(try await appState.deviceDiagnosticsSnapshot()?.settings == telemetryBefore)
        #expect(appState.runtimeGeneration == generation)

        await stopReadyRuntime(appState)
    }

    @Test func profileFetchQueueLeavesQueuedIDsWhenRefreshBecomesUnavailable() async throws {
        let appState = try testAppState()
        let queued = [hex("11"), hex("22")]
        appState.profileStore.queuedProfileFetchIDs = queued
        appState.profileStore.scheduledProfileFetchIDs = Set(queued)

        appState.resumeProfileFetchQueueIfNeeded()
        let runner = try #require(appState.profileStore.profileFetchQueueTask)
        // The runner is main-actor work queued behind this test, so it first
        // runs after the scene has gone inactive.
        appState.setAppSceneActive(false)
        await runner.value

        #expect(appState.profileStore.queuedProfileFetchIDs == queued)
        #expect(appState.profileStore.scheduledProfileFetchIDs == Set(queued))
        #expect(appState.profileStore.activeProfileFetchID == nil)
        #expect(appState.profileStore.profileFetchQueueTask == nil)
        #expect(appState.profileStore.profileFetchQueueTaskID == nil)
    }

    @Test func aCancelledFetchRunnerFinishingLeavesItsReplacementInPlace() async throws {
        let appState = try testAppState()
        let store = appState.profileStore
        store.queuedProfileFetchIDs = [hex("44")]
        store.scheduledProfileFetchIDs = [hex("44")]
        appState.resumeProfileFetchQueueIfNeeded()
        let replaced = try #require(store.profileFetchQueueTask)
        // A background pause cancels the runner and keeps its ids; the next
        // foreground resume starts a replacement before the old one has run.
        _ = appState.pauseProfileFetchQueue()
        // Main-actor work runs in order: the cancelled runner, then this check,
        // then the replacement started below.
        let slotAfterOldRunner = Task { @MainActor in
            (store.profileFetchQueueTask, store.profileFetchQueueTaskID)
        }
        appState.resumeProfileFetchQueueIfNeeded()
        let replacement = try #require(store.profileFetchQueueTask)
        let replacementID = store.profileFetchQueueTaskID
        // Inactive before either runner runs, so neither starts a relay refresh.
        appState.setAppSceneActive(false)

        let (task, taskID) = await slotAfterOldRunner.value

        #expect(task == replacement)
        #expect(taskID == replacementID)
        await replaced.value
        await replacement.value
    }

    @Test func aCancelledProjectionRunnerFinishingLeavesItsReplacementInPlace() async throws {
        let appState = try testAppState()
        let store = appState.profileStore
        #expect(appState.knownDisplayName(forAccountIdHex: hex("45")) == nil)
        let replaced = try #require(store.profileProjectionLoadTask)
        _ = appState.pauseProfileFetchQueue()
        let slotAfterOldRunner = Task { @MainActor in
            (store.profileProjectionLoadTask, store.profileProjectionLoadTaskID)
        }
        appState.resumeProfileFetchQueueIfNeeded()
        let replacement = try #require(store.profileProjectionLoadTask)
        let replacementID = store.profileProjectionLoadTaskID
        appState.setAppSceneActive(false)

        let (task, taskID) = await slotAfterOldRunner.value

        #expect(task == replacement)
        #expect(taskID == replacementID)
        await replaced.value
        await replacement.value
    }

    @Test func aSettledProfileReloadPrunesItsLoadVersion() async throws {
        let appState = try testAppState()
        let store = appState.profileStore
        let id = hex("46")

        await store.reloadProfileProjection(forAccountIdHex: id)

        // A filled cache shows the reload took a version and applied its load.
        #expect(store.profileProjectionCache[id] != nil)
        #expect(store.profileProjectionLoadVersions[id] == nil)
    }

    @Test func aSettledQueuedProfileLoadPrunesItsLoadVersion() async throws {
        let appState = try testAppState()
        let store = appState.profileStore
        let id = hex("47")

        // Without refresh-after-load, the queued load never schedules a relay refresh.
        appState.warmProfileProjection(forAccountIdHex: id)
        let runner = try #require(store.profileProjectionLoadTask)
        await runner.value

        #expect(store.profileProjectionCache[id] != nil)
        #expect(store.profileProjectionLoadVersions[id] == nil)
    }

    @Test func profileFetchQueueRearmsPreservedIDsWhenRefreshIsAllowed() async throws {
        let appState = try testAppState()
        let queued = [hex("33")]
        appState.profileStore.queuedProfileFetchIDs = queued
        appState.profileStore.scheduledProfileFetchIDs = Set(queued)

        appState.resumeProfileFetchQueueIfNeeded()
        let task = appState.cancelProfileFetchQueue()

        #expect(task != nil)
    }

    @Test func inactiveProfileMissQueuesHydrationUntilForegroundActivation() async throws {
        let appState = try testAppState()
        let accountIdHex = hex("34")
        appState.setAppSceneActive(false)

        #expect(appState.knownDisplayName(forAccountIdHex: accountIdHex) == nil)
        #expect(appState.profileStore.queuedProfileProjectionLoadIDs == [accountIdHex])
        #expect(appState.profileStore.scheduledProfileProjectionLoadIDs == [accountIdHex])
        #expect(appState.profileStore.profileProjectionRefreshAfterLoadIDs == [accountIdHex])
        #expect(appState.profileStore.profileProjectionLoadTask == nil)

        appState.setAppSceneActive(true)
        appState.resumeProfileFetchQueueIfNeeded()
        #expect(appState.cancelProfileFetchQueue() != nil)
    }

    @Test func cachedProjectionWithoutIdentityRequeuesRefreshWhileInactive() async throws {
        let appState = try testAppState()
        let accountIdHex = hex("35")
        appState.profileStore.profileProjectionCache[accountIdHex] = ProfileDisplayProjection(
            profile: nil,
            projectedName: nil,
            localAccountLabel: nil
        )
        appState.setAppSceneActive(false)

        #expect(appState.knownDisplayName(forAccountIdHex: accountIdHex) == nil)
        #expect(appState.profileStore.queuedProfileFetchIDs == [accountIdHex])
        #expect(appState.profileStore.scheduledProfileFetchIDs == [accountIdHex])
        #expect(appState.profileStore.profileFetchQueueTask == nil)
    }

    @Test(.sharedAvatarCacheAccess)
    func destructiveWipeClearsProfileProjectionState() async throws {
        // A destructive wipe into onboarding is the one place a whole-map reset is
        // safe: with no active account `canRefreshProfiles` is false, so no
        // in-flight load can re-bump a token for the gone account ids or
        // repopulate the cache and race the reset. Signing out the last account
        // must reclaim accumulated cached projections (#366), version entries
        // (#353), and shared avatar caches, while holding `AvatarCacheErasure`
        // across `refreshAccounts()` and routing so a still-displayed profile
        // cannot repopulate the cache mid-wipe.
        let pauseNextRefresh = Mutex(false)
        let refreshPaused = AsyncTestCheckpoint()
        let reads = AccountRefreshReadsStub()
        reads.beforeListAccounts = {
            guard pauseNextRefresh.withLock({ $0 }) else { return }
            pauseNextRefresh.withLock { $0 = false }
            await refreshPaused.pause()
        }
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        appState.profileStore.profileProjectionCache = [
            hex("aa"): ProfileDisplayProjection(profile: nil, projectedName: "Previous peer", localAccountLabel: nil),
            account.accountIdHex: ProfileDisplayProjection(profile: nil, projectedName: nil, localAccountLabel: account.label),
        ]
        appState.profileStore.profileProjectionLoadVersions = [hex("aa"): 9, account.accountIdHex: 2]

        let avatarURL = try #require(URL(string: "https://example.com/wipe-avatar-\(UUID().uuidString).png"))
        let png = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        _ = try await RemoteAvatarImageLoader.image(for: avatarURL, maxPixelSize: 16, scale: 1) { _ in png }
        let groupRequest = GroupAvatarImageRequest(
            accountRef: account.label,
            groupIdHex: hex("44"),
            imageHashHex: hex("55"),
            maxPixelSize: 16
        )
        GroupAvatarImageLoader.seed(
            data: png,
            accountRef: groupRequest.accountRef,
            groupIdHex: groupRequest.groupIdHex,
            replacingImageHashHex: nil
        )
        _ = try await GroupAvatarImageLoader.image(
            request: groupRequest,
            scale: 1,
            priority: .foreground,
            client: try appState.currentMarmotClient()
        )
        #expect(RemoteAvatarImageLoader.cachedImage(for: avatarURL, maxPixelSize: 16) != nil)
        #expect(GroupAvatarImageLoader.cachedImage(for: groupRequest) != nil)

        pauseNextRefresh.withLock { $0 = true }
        let wipeTask = Task { @MainActor in
            await appState.signOutAndWipeActiveAccount()
        }
        await refreshPaused.waitUntilPaused()

        // Disk cleanup already ran, while `refreshAccounts()` is still suspended
        // and the departing profile has not routed away yet. Avatar loads must
        // stay rejected so nothing writes back into the cleared cache.
        await #expect(throws: CancellationError.self) {
            _ = try await RemoteAvatarImageLoader.image(for: avatarURL, maxPixelSize: 16, scale: 1) { _ in png }
        }
        #expect(await RemoteAvatarDiskCache.shared.data(for: avatarURL) == nil)

        await refreshPaused.release()
        #expect(await wipeTask.value)

        #expect(appState.activeAccountRef == nil)
        #expect(appState.phase == .onboarding)
        #expect(appState.profileStore.profileProjectionCache.isEmpty)
        #expect(appState.profileStore.profileProjectionLoadVersions.isEmpty)
        #expect(RemoteAvatarImageLoader.cachedImage(for: avatarURL, maxPixelSize: 16) == nil)
        #expect(GroupAvatarImageLoader.cachedImage(for: groupRequest) == nil)
        #expect(await RemoteAvatarDiskCache.shared.data(for: avatarURL) == nil)
    }

    @Test func signOutDisablesNativePushForTheDepartingAccount() async throws {
        // Regression for issue #7: signing out must clear the signed-out
        // account's push registration so the push server stops delivering its
        // notifications to this device. The companion assertion that sign-out
        // switches to a surviving account needed a second activated identity,
        // which MDK 0.10.0 cannot produce without publishing to a real relay.
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label

        // The production path goes through `setNativePushEnabled(_:)`, which
        // needs an APNS token unavailable in unit tests; calling marmot
        // directly flips the same local preference.
        let marmot = try #require(appState.client?.marmot)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: true)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == true)

        await appState.signOut()

        #expect(appState.activeAccountRef == nil)
        #expect(appState.accounts.first(where: { $0.label == account.label })?.signedOut == true)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)

        await stopReadyRuntime(appState)
    }

    @Test func signOutAndSignBackInRestoresNativePushAndReregistersAcrossRelaunch() async throws {
        // Regression for issue #1605: reversible sign-out turns native push off
        // while signed out, and signing back in (even after a relaunch) must
        // restore the user's pre-sign-out preference and re-register push.
        var client: MarmotClient? = try ownedTestClient()
        let rootPath = client!.rootPath
        let relayUrls = client!.relayUrls
        let initialNotifications = deniedNotifications()
        let appState = try ownedAppState(
            client: client!,
            notifications: initialNotifications,
            accountDefaults: accountDefaults
        )
        await appState.bootstrap()
        let account = try await appState.createIdentity()
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        _ = try await client!.marmot.setNativePushEnabled(accountRef: account.label, enabled: true)

        #expect(await appState.signOut())
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(await appState.pushRegistration(for: account.label) == nil)
        #expect(appState.nativePushRestoreIntents.accountRefs == [account.label])

        // Reopen on the same root and defaults to prove the intent survives
        // relaunch and does not re-enable push while the profile is signed out.
        await appState.startRuntimeSuspension().value
        client = nil
        let relaunchedNotifications = deniedNotifications()
        relaunchedNotifications.recordDeviceToken(Data([0xab, 0xcd]))
        let reborn = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: relaunchedNotifications,
            accountDefaults: accountDefaults
        )
        await reborn.bootstrap()
        await reborn.restorePendingNativePush()
        #expect(await reborn.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(reborn.nativePushRestoreIntents.accountRefs == [account.label])

        await reborn.activateAccount(account.label)

        try await eventually {
            let settings = await reborn.notificationSettings(for: account.label)
            let registration = await reborn.pushRegistration(for: account.label)
            return settings?.nativePushEnabled == true
                && registration != nil
                && reborn.nativePushRestoreIntents.accountRefs.isEmpty
        }

        await stopReadyRuntime(reborn)
    }

    @Test func signOutAndSignBackInKeepsNativePushDisabledWhenOptedOut() async throws {
        let notifications = deniedNotifications()
        notifications.recordDeviceToken(Data([0xab, 0xcd]))
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)

        #expect(await appState.signOut())
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await appState.activateAccount(account.label)
        await appState.notificationCoordinator.syncNativePushRegistrationIfEnabled(host: appState)

        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(await appState.pushRegistration(for: account.label) == nil)

        await stopReadyRuntime(appState)
    }

    @Test func laterLeavesAnUnlinkedProfileSignedOutWhenTheRefreshFails() async throws {
        let reads = AccountRefreshReadsStub()
        let seeded = try await readyAppStateWithCreatedIdentities(refreshReads: reads)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        reads.beforeListAccounts = { throw URLError(.notConnectedToInternet) }

        await appState.leaveUnlinkedAccount(accountIdHex: account.accountIdHex)
        reads.beforeListAccounts = nil

        // The chooser offers only rows that aren't signed out.
        let row = try #require(appState.accounts.first { $0.accountIdHex == account.accountIdHex })
        #expect(row.signedOut && row.unlinked)
        #expect(appState.activeAccountRef == nil)
        #expect(appState.phase == .onboarding)

        await stopReadyRuntime(appState)
    }

    /// A Remove from an unlinked notice must not wipe a copy of that profile
    /// that was signed in again since, active or not.
    @Test(arguments: [true, false])
    func aStaleUnlinkedRemovalWipesNothing(active: Bool) async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        if !active { #expect(await appState.signOut()) }

        await #expect(throws: ProfileNotUnlinkedError.self) {
            try await appState.removeUnlinkedAccount(accountRef: account.accountIdHex)
        }

        #expect(!appState.isAccountExitInProgress)
        #expect(try await appState.client?.listAccounts().map(\.accountIdHex) == [account.accountIdHex])
        #expect(appState.activeAccountRef == (active ? account.label : nil))

        await stopReadyRuntime(appState)
    }

    @Test func explicitPushDisableSupersedesAnInterruptedExitsRestore() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: deniedNotifications())
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        let marmot = try #require(appState.client?.marmot)
        // An exit turned push off and left a pending restore intent before being interrupted.
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)

        // A pending restore turns push back on for a profile still signed in.
        await appState.restorePendingNativePush()
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == true)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        // A newer explicit disable wins over a restore still pending.
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await appState.setNativePushEnabled(false)
        await appState.restorePendingNativePush()
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func explicitPushDisableDuringInFlightRestoreCannotBeOverwritten() async throws {
        let checkpoint = AsyncTestCheckpoint()
        let gate = PauseOnce()
        let restoreOperations = NativePushRestoreOperations(
            listAccounts: { client in
                let accounts = try await client.listAccounts()
                if await gate.take() {
                    await checkpoint.pause()
                }
                return accounts
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: deniedNotifications(),
            nativePushRestoreOperations: restoreOperations
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        let marmot = try #require(appState.client?.marmot)
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)

        let restore = Task { @MainActor in
            await appState.restorePendingNativePush()
        }
        await checkpoint.waitUntilPaused()

        // Explicit disable supersedes the paused restore pass before writing.
        let disable = Task { @MainActor in
            try await appState.setNativePushEnabled(false)
        }
        try await eventually {
            !appState.nativePushRestoreIntents.accountRefs.contains(account.label)
        }
        await checkpoint.release()
        _ = try await disable.value
        await restore.value

        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        // A subsequent restore pass never turns `account` back on.
        await appState.restorePendingNativePush()
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func failedExplicitPushEnablePreservesPendingRestoreIntent() async throws {
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: deniedNotifications())
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        let marmot = try #require(appState.client?.marmot)
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)

        // An explicit enable that throws before enabling must not discard the restore intent.
        do {
            _ = try await appState.setNativePushEnabled(true)
            Issue.record("Expected explicit enable with denied notifications to fail")
        } catch {
            // Expected failure (permission denied or unconfigured push server).
        }
        #expect(appState.nativePushRestoreIntents.accountRefs.contains(account.label))
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)

        // The next restore pass still recovers push and clears the intent.
        await appState.restorePendingNativePush()
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == true)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func concurrentDrainAndRescheduleWaitForInFlightRegistrationTask() async throws {
        let checkpoint = AsyncTestCheckpoint()
        let cancelled = TestLatch()
        let listAccountsCalls = Mutex(0)
        let restoreOperations = NativePushRestoreOperations(
            listAccounts: { client in
                let callNumber = listAccountsCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callNumber == 1 {
                    await withTaskCancellationHandler {
                        await checkpoint.pause()
                    } onCancel: {
                        cancelled.signal()
                    }
                }
                return try await client.listAccounts()
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: deniedNotifications(),
            nativePushRestoreOperations: restoreOperations
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        let marmot = try #require(appState.client?.marmot)
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)

        // Start a scheduled registration sync whose restore pass pauses inside `listAccounts`.
        appState.scheduleNativePushRegistrationIfEnabled()
        await checkpoint.waitUntilPaused()

        // Start a first drain; wait until it cancels the in-flight task and suspends on its value.
        let drain = Task { @MainActor in
            await appState.cancelNativePushRegistrationTask()
        }
        try await cancelled.wait(timeout: .seconds(5))

        // While the first drain is awaiting the in-flight task, both a reschedule and an explicit
        // disable arrive; neither may run concurrently with the draining task.
        appState.scheduleNativePushRegistrationIfEnabled()
        let disable = Task { @MainActor in
            try await appState.setNativePushEnabled(false)
        }
        try await eventually {
            !appState.nativePushRestoreIntents.accountRefs.contains(account.label)
        }
        #expect(listAccountsCalls.withLock { $0 } == 1)

        await checkpoint.release()
        await drain.value
        _ = try await disable.value

        #expect(listAccountsCalls.withLock { $0 } == 1)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func explicitPushDisableWaitsForInFlightRestoreEnableWriteDuringConcurrentDrain() async throws {
        let checkpoint = AsyncTestCheckpoint()
        let writeEntered = TestLatch()
        let cancelled = TestLatch()
        let writeCompleted = Mutex(false)
        let disableCompleted = Mutex(false)
        let restoreOperations = NativePushRestoreOperations(
            enableNativePush: { client, accountRef in
                writeEntered.signal()
                await withTaskCancellationHandler {
                    await checkpoint.pause()
                } onCancel: {
                    cancelled.signal()
                }
                // Model a native FFI write that was already in flight when Swift
                // cancellation arrived and therefore commits before returning.
                let settings = try await Task {
                    try await client.marmot.setNativePushEnabled(
                        accountRef: accountRef,
                        enabled: true
                    )
                }.value
                writeCompleted.withLock { $0 = true }
                return settings
            }
        )
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: deniedNotifications(),
            nativePushRestoreOperations: restoreOperations
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label
        try await settleNewIdentityNotifications(appState)
        let marmot = try #require(appState.client?.marmot)
        appState.nativePushRestoreIntents.mark(account.label)
        _ = try await marmot.setNativePushEnabled(accountRef: account.label, enabled: false)

        // Start scheduled sync and pause inside the actual restore enable write.
        appState.scheduleNativePushRegistrationIfEnabled()
        try await writeEntered.wait(timeout: .seconds(5))
        await checkpoint.waitUntilPaused()

        // Start an earlier drain and confirm it is awaiting the in-flight enable write.
        let drain = Task { @MainActor in
            await appState.cancelNativePushRegistrationTask()
        }
        try await cancelled.wait(timeout: .seconds(5))

        // Explicit disable arrives while the earlier drain is waiting on the in-flight enable write.
        let disable = Task { @MainActor in
            let settings = try await appState.setNativePushEnabled(false)
            disableCompleted.withLock { $0 = true }
            return settings
        }
        try await eventually {
            !appState.nativePushRestoreIntents.accountRefs.contains(account.label)
        }
        // Disable must wait for the in-flight restore enable write rather than bypassing the drain.
        await Task.yield()
        #expect(!disableCompleted.withLock { $0 })
        #expect(!writeCompleted.withLock { $0 })

        await checkpoint.release()
        await drain.value
        _ = try await disable.value

        #expect(writeCompleted.withLock { $0 })
        #expect(disableCompleted.withLock { $0 })
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(appState.nativePushRestoreIntents.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func failedPushDisableRollbackRestoresRegistrationAndDrainsBeforeSignOut() async throws {
        enum ClearFailure: Error, Equatable { case failed }

        let shouldPauseRestore = Mutex(false)
        let restorePaused = TestLatch()
        let restoreRelease = TestLatch()
        let restoreCancelled = TestLatch()
        defer { restoreRelease.signal() }

        let restoreOperations = NativePushRestoreOperations(
            listAccounts: { client in
                if shouldPauseRestore.withLock({ $0 }) {
                    restorePaused.signal()
                    await withTaskCancellationHandler {
                        try? await restoreRelease.wait()
                    } onCancel: {
                        restoreCancelled.signal()
                    }
                }
                return try await client.listAccounts()
            }
        )
        let notifications = grantedNotifications()
        let seeded = try await readyAppStateWithCreatedIdentities(
            notifications: notifications,
            nativePushRestoreOperations: restoreOperations
        )
        let appState = seeded.appState
        let account = seeded.accounts[0]
        appState.activeAccountRef = account.label

        try await eventually {
            await appState.notificationSettings(for: account.label)?.nativePushEnabled == true
                && appState.pendingNotificationDefaults.accountRefs.isEmpty
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()

        notifications.recordDeviceToken(Data([0xab, 0xcd]))
        try await eventually {
            await appState.pushRegistration(for: account.label) != nil
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()

        let marmot = try #require(appState.client?.marmot)
        let coordinator = NativePushDisableCoordinator(
            setNativePushEnabled: { enabled in
                try await marmot.setNativePushEnabled(accountRef: account.label, enabled: enabled)
            },
            clearPushRegistration: {
                _ = try await marmot.clearPushRegistration(accountRef: account.label)
                throw ClearFailure.failed
            },
            restorePushRegistration: {
                await appState.notificationCoordinator.restoreNativePushRegistration(host: appState)
            }
        )

        // 1. When clear fails after deleting the registration row, rollback restores
        // both nativePushEnabled and the registration row before disable returns.
        do {
            _ = try await coordinator.disable()
            Issue.record("Expected clearPushRegistration failure")
        } catch let error as ClearFailure {
            #expect(error == .failed)
        }
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == true)
        #expect(await appState.pushRegistration(for: account.label) != nil)

        // 2. If sign-out starts while rollback restoration is in flight, sign-out
        // cancels and drains the tracked restoration task before clearing push.
        shouldPauseRestore.withLock { $0 = true }
        appState.nativePushRestoreIntents.mark(account.label)

        let disableTask = Task { @MainActor in
            do {
                _ = try await coordinator.disable()
                return false
            } catch is ClearFailure {
                return true
            } catch {
                Issue.record("Unexpected error: \(error)")
                return false
            }
        }
        try await restorePaused.wait(timeout: .seconds(5))

        let signOutCompleted = Mutex(false)
        let signOutTask = Task { @MainActor in
            let result = await appState.signOut()
            signOutCompleted.withLock { $0 = true }
            return result
        }
        try await restoreCancelled.wait(timeout: .seconds(5))
        await Task.yield()
        #expect(!signOutCompleted.withLock { $0 })

        restoreRelease.signal()
        let disableThrew = await disableTask.value
        let signedOut = await signOutTask.value

        #expect(disableThrew)
        #expect(signedOut)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(await appState.pushRegistration(for: account.label) == nil)

        await stopReadyRuntime(appState)
    }

    /// Suspension closes storage before draining account exit. Sign-out and
    /// wipe must therefore keep one captured client across awaits; re-reading
    /// the former non-optional AppState handle here was a fatal-error race.
    @Test(.sharedAvatarCacheAccess, arguments: [false, true])
    func accountExitUsesCapturedClientWhenSuspensionWins(_ destructive: Bool) async throws {
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        appState.activeAccountRef = seeded.accounts[0].label
        let checkpoint = AsyncTestCheckpoint()
        let marmot = try #require(appState.client?.marmot)

        appState.afterAccountExitClientCapturedForTesting = {
            await checkpoint.pause()
        }
        let accountExit = Task { @MainActor in
            if destructive {
                return await appState.signOutAndWipeActiveAccount()
            }
            return await appState.signOut()
        }
        await checkpoint.waitUntilPaused()

        let suspension = appState.startRuntimeSuspension()
        try await eventually {
            marmot.storageIsClosed() && appState.client == nil
        }
        await checkpoint.release()

        let succeeded = await accountExit.value
        await suspension.value
        appState.afterAccountExitClientCapturedForTesting = nil

        #expect(!succeeded)
        #expect(!appState.isAccountExitInProgress)
        #expect(marmot.storageIsClosed())
        #expect(appState.client == nil)
        #expect(appState.runtimeSuspendedForBackground)

        await stopReadyRuntime(appState)
    }

    @Test func signOutClearsSigningOutGuardBeforeReturning() async throws {
        // The sign-out guard (#320) must be raised only for the duration of the
        // teardown and cleared before `signOut()` returns. Otherwise every later
        // token-driven reschedule would stay suppressed.
        let seeded = try await readyAppStateWithCreatedIdentities()
        let appState = seeded.appState
        appState.activeAccountRef = seeded.accounts[0].label

        #expect(!appState.isAccountExitInProgress)

        var failure: Toast?
        let signedOut = await appState.signOut(onError: { failure = $0 })

        // The guard clears on every exit path, including a failed sign-out.
        #expect(!appState.isAccountExitInProgress)
        try #require(signedOut, "Sign-out failed: \(failure?.title ?? "-") \(failure?.message ?? "")")
        #expect(appState.activeAccountRef == nil)
        // A reschedule is permitted again; it must not trap or re-raise the flag.
        appState.scheduleNativePushRegistrationIfEnabled()
        #expect(!appState.isAccountExitInProgress)

        await stopReadyRuntime(appState)
    }

    @Test func signOutCancelsNewIdentityNotificationDefaultsBeforeClearingPush() async throws {
        // Identity creation enables notifications and native push in a
        // follow-up task. Sign-out must cancel and await it, or it can land
        // after the push cleanup and re-register the signed-out account.
        let permissionRequested = TestLatch()
        let permissionAnswered = TestLatch()
        let promptCancelled = TestLatch()
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: {
                permissionRequested.signal()
                try await withTaskCancellationHandler {
                    try await permissionAnswered.wait()
                } onCancel: {
                    promptCancelled.signal()
                    permissionAnswered.signal()
                }
                try Task.checkCancellation()
                return true
            },
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {}
        )
        notifications.recordDeviceToken(Data([0xab, 0xcd]))
        let seeded = try await readyAppStateWithCreatedIdentities(notifications: notifications)
        let appState = seeded.appState
        let account = seeded.accounts[0]
        try await permissionRequested.wait()
        // Answer the prompt once sign-out has begun, while MDK is still
        // deactivating the account and accepts settings writes.
        appState.afterAccountExitClientCapturedForTesting = {
            permissionAnswered.signal()
        }

        let signedOut = await appState.signOut()

        #expect(signedOut)
        // The prompt is still waiting when sign-out cancels the follow-up; a
        // sign-out that skipped the cancel would let it be answered instead.
        #expect(promptCancelled.isSignalled)
        #expect(await appState.notificationSettings(for: account.label)?.nativePushEnabled == false)
        #expect(await appState.pushRegistration(for: account.label) == nil)
        #expect(appState.pendingNotificationDefaults.accountRefs.isEmpty)

        await stopReadyRuntime(appState)
    }

    @Test func signOutOfOnlyAccountKeepsItAvailableForReactivation() async throws {
        let sweeps = ControlledSleeper()
        let seeded = try await readyAppStateWithCreatedIdentities(sweepSleeper: sweeps)
        let appState = seeded.appState
        let only = seeded.accounts[0]
        appState.activeAccountRef = only.label
        appState.profileStore.profileProjectionCache = [
            hex("aa"): ProfileDisplayProjection(profile: nil, projectedName: "Previous peer", localAccountLabel: nil)
        ]
        appState.profileStore.profileProjectionLoadVersions = [hex("aa"): 9]

        try await eventually { sweeps.sleepingCount == 1 }
        let cancelledSweeps = sweeps.cancelledCount
        await appState.signOut()

        let signedOutSettings = await appState.notificationSettings(for: only.label)
        #expect(appState.accounts.map(\.label) == [only.label])
        #expect(appState.accounts.first?.signedOut == true)
        #expect(appState.activeAccountRef == nil)
        #expect(signedOutSettings?.nativePushEnabled == false)
        // The prototype returns to Welcome when no signed-in profile remains.
        #expect(appState.phase == .onboarding)
        #expect(appState.profileStore.profileProjectionCache.isEmpty)
        #expect(appState.profileStore.profileProjectionLoadVersions.isEmpty)
        // Account-bound maintenance is stopped while every account is signed out.
        #expect(!appState.notificationSubscriptionActive)
        try await eventually { sweeps.cancelledCount == cancelledSweeps + 1 }
        #expect(sweeps.sleepingCount == 0)

        await appState.activateAccount(only.label)

        #expect(appState.activeAccountRef == only.label)
        #expect(appState.accounts.first?.signedOut == false)
        // Reactivation must restart the maintenance the sign-out stopped;
        // nothing else (foreground resume, relaunch) heals it this session.
        #expect(appState.notificationSubscriptionActive)
        try await eventually { sweeps.sleepingCount == 1 }
        await stopReadyRuntime(appState)
    }

    @Test func signOutOfOnlyAccountClearsPersistedActiveAccountRef() async throws {
        // Without this, the next launch reads the stale label from
        // UserDefaults and bootstrap points at an account that was removed
        // from local Marmot storage.
        resetPersistedActiveAccountRef()
        var client: MarmotClient? = try ownedTestClient()
        let rootPath = client!.rootPath
        let relayUrls = client!.relayUrls
        let appState = try ownedAppState(
            client: client!,
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )
        await appState.bootstrap()
        let only = try await appState.createIdentity()
        appState.activeAccountRef = only.label
        #expect(accountDefaults.string(forKey: AccountStore.activeAccountKey) == only.label)

        await appState.signOut()

        #expect(accountDefaults.string(forKey: AccountStore.activeAccountKey) == nil)
        await appState.startRuntimeSuspension().value
        client = nil
        let reborn = try ownedAppState(
            client: try reopenedClient(rootPath: rootPath, relayUrls: relayUrls),
            notifications: deniedNotifications(),
            accountDefaults: accountDefaults
        )
        #expect(reborn.activeAccountRef == nil)
    }

    private func testAppState(
        notifications: AppNotifications? = nil,
        suspendedRuntimeTelemetryBuildConfig: TelemetryBuildConfig? = nil,
        relayUrls: [String] = MarmotClient.unreachableTestRelays,
        catchUp: NotificationCatchUpStub? = nil,
        timings: HostPerformanceRecorderStub? = nil,
        sweepSleeper: ControlledSleeper? = nil,
        refreshReads: AccountRefreshReadsStub? = nil,
        mutationDrainSleeper: @escaping RuntimeLifecycle.RetrySleeper = RuntimeLifecycle.defaultRetrySleeper,
        nativePushRestoreOperations: NativePushRestoreOperations = .live
    ) throws -> AppState {
        resetPersistedActiveAccountRef()
        return try ownedAppState(
            client: try ownedTestClient(relayUrls: relayUrls),
            notifications: notifications ?? deniedNotifications(),
            accountDefaults: accountDefaults,
            suspendedRuntimeTelemetryBuildConfig: suspendedRuntimeTelemetryBuildConfig ?? TelemetryBuildConfig.current(),
            mutationDrainSleeper: mutationDrainSleeper,
            notificationCatchUpCalls: catchUp?.calls ?? .live,
            hostPerformanceRecorder: timings?.recorder ?? RuntimeLifecycle.recordHostPerformanceOnClient,
            retentionSweepSleep: sweepSleeper.map { sleeper in { try await sleeper.sleep(.nanoseconds($0)) } }
                ?? MessageRetentionSweeper.taskSleep,
            accountRefreshReads: refreshReads?.reads ?? .live,
            nativePushRestoreOperations: nativePushRestoreOperations
        )
    }

    /// Owned by the test's `TestRuntimeScope`, which also removes the root.
    private func ownedTestClient(
        relayUrls: [String] = MarmotClient.unreachableTestRelays
    ) throws -> MarmotClient {
        try TestRuntimeScope.own(MarmotClient.testClient(relayUrls: relayUrls), ownsRoot: true)
    }

    /// Reopens an owned root, as a relaunch would. The root is removed by the
    /// client that created it.
    private func reopenedClient(rootPath: String, relayUrls: [String]) throws -> MarmotClient {
        try TestRuntimeScope.own(MarmotClient(rootPath: rootPath, relayUrls: relayUrls))
    }

    private func ownedAppState(
        client: MarmotClient,
        notifications: AppNotifications,
        conversationDraftStore: ConversationDraftStore? = nil,
        accountDefaults: UserDefaults,
        signUpDraftStore: SignUpDraftStore? = nil,
        erasureDefaults: UserDefaults? = nil,
        suspendedRuntimeTelemetryBuildConfig: TelemetryBuildConfig = TelemetryBuildConfig.current(),
        runtimeClientFactory: @escaping RuntimeLifecycle.RuntimeClientFactory =
            RuntimeLifecycle.defaultRuntimeClientFactory,
        runtimeCloser: @escaping RuntimeLifecycle.RuntimeCloser = RuntimeLifecycle.defaultRuntimeCloser,
        runtimeRetrySleeper: @escaping RuntimeLifecycle.RetrySleeper = AppStateTestResources.immediateRetry,
        runtimeConstructionRetryPolicy: RuntimeConstructionRetryPolicy = .foreground,
        mutationDrainSleeper: @escaping RuntimeLifecycle.RetrySleeper = RuntimeLifecycle.defaultRetrySleeper,
        notificationCatchUpCalls: NotificationCatchUpCalls = .live,
        hostPerformanceRecorder: @escaping RuntimeLifecycle.HostPerformanceRecorder =
            RuntimeLifecycle.recordHostPerformanceOnClient,
        retentionSweepSleep: @escaping MessageRetentionSweeper.Sleep = MessageRetentionSweeper.taskSleep,
        mediaCachesDirectory: URL? = nil,
        readMediaRemovals: @escaping MessageRetentionSweeper.ReadMediaRemovals = MessageRetentionSweeper.liveMediaRemovals,
        accountRefreshReads: AccountRefreshReads = .live,
        nativePushRestoreOperations: NativePushRestoreOperations = .live
    ) throws -> AppState {
        try TestRuntimeScope.own(AppState.test(
            client: client,
            notifications: notifications,
            conversationDraftStore: conversationDraftStore,
            signUpDraftStore: signUpDraftStore,
            accountDefaults: accountDefaults,
            erasureDefaults: erasureDefaults,
            suspendedRuntimeTelemetryBuildConfig: suspendedRuntimeTelemetryBuildConfig,
            runtimeClientFactory: runtimeClientFactory,
            runtimeCloser: runtimeCloser,
            runtimeRetrySleeper: runtimeRetrySleeper,
            runtimeConstructionRetryPolicy: runtimeConstructionRetryPolicy,
            mutationDrainSleeper: mutationDrainSleeper,
            notificationCatchUpCalls: notificationCatchUpCalls,
            hostPerformanceRecorder: hostPerformanceRecorder,
            retentionSweepSleep: retentionSweepSleep,
            mediaCachesDirectory: mediaCachesDirectory,
            readMediaRemovals: readMediaRemovals,
            accountRefreshReads: accountRefreshReads,
            nativePushRestoreOperations: nativePushRestoreOperations
        ))
    }

    /// Seeds a single generated identity against unreachable relays. MDK
    /// coalesces generated-identity calls until the previous account has
    /// published, so a second activated account would need a real relay —
    /// which unit tests must never contact.
    private func readyAppStateWithCreatedIdentities(
        notifications: AppNotifications? = nil,
        catchUp: NotificationCatchUpStub? = nil,
        timings: HostPerformanceRecorderStub? = nil,
        sweepSleeper: ControlledSleeper? = nil,
        refreshReads: AccountRefreshReadsStub? = nil,
        mutationDrainSleeper: @escaping RuntimeLifecycle.RetrySleeper = RuntimeLifecycle.defaultRetrySleeper,
        nativePushRestoreOperations: NativePushRestoreOperations = .live
    ) async throws -> (appState: AppState, accounts: [AccountSummaryFfi]) {
        let appState = try testAppState(
            notifications: notifications, catchUp: catchUp, timings: timings, sweepSleeper: sweepSleeper,
            refreshReads: refreshReads, mutationDrainSleeper: mutationDrainSleeper,
            nativePushRestoreOperations: nativePushRestoreOperations
        )
        await appState.bootstrap()
        #expect(appState.phase == .onboarding)
        let account = try await appState.createIdentity()
        #expect(appState.phase == .ready)
        return (appState, [account])
    }

    /// Waits for `createIdentity()`'s notification defaults, then drains the push
    /// sync they schedule, so it can't consume a restore intent the test marks.
    /// The defaults clear their pending mark in the same main-actor turn that
    /// schedules the sync; the saved setting changes before either.
    private func settleNewIdentityNotifications(
        _ appState: AppState,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await eventually(sourceLocation: sourceLocation) {
            appState.pendingNotificationDefaults.accountRefs.isEmpty
        }
        await appState.notificationCoordinator.cancelNativePushRegistrationTask()
    }

    private func deniedNotifications(
        remoteNotificationRegistrar: @escaping () -> Void = {}
    ) -> AppNotifications {
        AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: remoteNotificationRegistrar
        )
    }

    private func grantedNotifications(
        onAuthorizationRequest: @escaping () -> Void = {},
        remoteNotificationRegistrar: @escaping () -> Void = {}
    ) -> AppNotifications {
        AppNotifications.test(
            requestAuthorizationHandler: {
                onAuthorizationRequest()
                return true
            },
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: remoteNotificationRegistrar
        )
    }

    private func stopReadyRuntime(_ appState: AppState) async {
        guard appState.phase == .ready || appState.notificationSubscriptionActive else { return }
        await appState.startRuntimeSuspension().value
        resetPersistedActiveAccountRef()
    }

    private func resetPersistedActiveAccountRef() {
        accountDefaults.removeObject(forKey: AccountStore.activeAccountKey)
    }
}

private struct SensitiveNotificationSubscriptionError: LocalizedError {
    var errorDescription: String? {
        "relay failed at wss://relay.internal.invalid/path?token=secret"
    }
}

private struct CompletedAccountSetupTestClient: AccountSetupClient {
    let snapshot: OnboardingSnapshotFfi

    func subscribe() async throws -> AccountSetupSubscription {
        AccountSetupSubscription(snapshot: snapshot, next: { nil })
    }

    func perform(_ command: AccountSetupCommand) async throws -> OnboardingSnapshotFfi? { snapshot }
}

private actor PauseOnce {
    private var armed = true

    func take() -> Bool {
        guard armed else { return false }
        armed = false
        return true
    }
}
