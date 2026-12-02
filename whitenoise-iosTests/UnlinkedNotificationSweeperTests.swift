import Foundation
import MarmotKit
import Synchronization
import Testing
import UserNotifications

@testable import whitenoise_ios

@MainActor
struct UnlinkedNotificationSweeperTests {
    // MARK: - Policy & Batch Matching

    @Test func policyMatchesAccountIdCaseInsensitivelyFallsBackToAccountRefAndPreservesOthers() {
        let primaryId = hex("aa")
        let secondaryId = hex("bb")
        let descriptors: [DeliveredNotificationDescriptor] = [
            Self.descriptor("msg-lower", accountRef: "alice", accountIdHex: primaryId),
            Self.descriptor(
                "msg-upper-trimmed", accountRef: "alice", accountIdHex: "  \(primaryId.uppercased())\n"),
            Self.descriptor("msg-duplicate", accountRef: "alice", accountIdHex: primaryId),
            Self.descriptor("msg-duplicate", accountRef: "alice", accountIdHex: primaryId),
            Self.descriptor(
                "invite-primary", accountRef: "alice", accountIdHex: primaryId, isMessage: false),
            Self.descriptor(
                "action-failure-ref-only", accountRef: "alice", accountIdHex: nil, isActionFailure: true),
            Self.descriptor("recycled-label-other-id", accountRef: "alice", accountIdHex: secondaryId),
            Self.descriptor("other-account", accountRef: "bob", accountIdHex: secondaryId),
            Self.descriptor("fallback-generic", accountRef: nil, accountIdHex: nil, hasRoute: false),
            Self.descriptor("blank-id-other-ref", accountRef: "bob", accountIdHex: "   "),
        ]

        let matched = AccountNotificationCleanupPolicy.identifiersToRemove(
            from: descriptors,
            matchingAccountIdHexes: [" \(primaryId.uppercased()) ", ""],
            accountRefs: ["alice", "  "],
            includingIdentifiers: ["msg-lower", "just-posted", "", "just-posted"]
        )

        #expect(
            matched == [
                "msg-lower",
                "msg-upper-trimmed",
                "msg-duplicate",
                "invite-primary",
                "action-failure-ref-only",
                "just-posted",
            ])
    }

    @Test func foregroundBatchCancelByAccountIdLeavesOtherAccountsIntact() throws {
        var batch = ForegroundNotificationBatch()
        let alice = notificationUpdate(
            notificationKey: "k1", accountRef: "alice", accountIdHex: hex("aa"), groupIdHex: "g1")
        let bob = notificationUpdate(
            notificationKey: "k2", accountRef: "bob", accountIdHex: hex("bb"), groupIdHex: "g2")

        let alicePres = try #require(LocalNotificationProjection.makePresentation(for: alice))
        let bobPres = try #require(LocalNotificationProjection.makePresentation(for: bob))
        _ = batch.schedule(alicePres, now: 10, previewMode: .senderAndMessage)
        _ = batch.schedule(bobPres, now: 10, previewMode: .senderAndMessage)

        let cancelled = batch.cancel(accountIdHexes: [hex("aa").uppercased()], accountRefs: [])

        #expect(cancelled == [ForegroundNotificationBatch.identifier(account: "alice", group: "g1")])
        #expect(
            batch.cancel(account: "bob") == [
                ForegroundNotificationBatch.identifier(account: "bob", group: "g2")
            ])
    }

    // MARK: - Live Unlink, Repeated Unlinks & Account Isolation

    @Test(.marmotRuntimeConcurrencyLimit)
    func liveUnlinkClearsDeliveredAndPendingNotificationsOnlyForTheUnlinkedAccount() async throws {
        try await withTestClient { client in
            let primary = accountSummary("alice", byte: "aa")
            let secondary = accountSummary("bob", byte: "bb")
            let store = FakeNotificationCenterStore(
                pending: [
                    Self.descriptor(
                        "pending-alice", accountRef: primary.label, accountIdHex: primary.accountIdHex),
                    Self.descriptor(
                        "pending-bob", accountRef: secondary.label, accountIdHex: secondary.accountIdHex),
                ],
                delivered: [
                    Self.descriptor(
                        "delivered-alice-msg", accountRef: primary.label, accountIdHex: primary.accountIdHex),
                    Self.descriptor(
                        "delivered-alice-failure",
                        accountRef: primary.label,
                        accountIdHex: nil,
                        isActionFailure: true
                    ),
                    Self.descriptor(
                        "delivered-bob-msg", accountRef: secondary.label, accountIdHex: secondary.accountIdHex),
                    Self.descriptor("generic-fallback", accountRef: nil, accountIdHex: nil, hasRoute: false),
                ]
            )
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label
            appState.configureNotifications()

            // Also schedule a live foreground batch for each account.
            await appState.notifications.present(
                update: notificationUpdate(
                    notificationKey: "batch-alice",
                    accountRef: primary.label,
                    accountIdHex: primary.accountIdHex,
                    groupIdHex: "g-alice"
                )
            )
            await appState.notifications.present(
                update: notificationUpdate(
                    notificationKey: "batch-bob",
                    accountRef: secondary.label,
                    accountIdHex: secondary.accountIdHex,
                    groupIdHex: "g-bob"
                )
            )

            let generation = try #require(appState.runtimeEventsGeneration)
            appState.handleRuntimeEvent(
                .deviceUnlinked(
                    accountIdHex: primary.accountIdHex.uppercased(), accountLabel: primary.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            #expect(store.remainingDeliveredIdentifiers == ["delivered-bob-msg", "generic-fallback"])
            #expect(
                store.remainingPendingIdentifiers == [
                    "pending-bob",
                    ForegroundNotificationBatch.identifier(account: secondary.label, group: "g-bob"),
                ])
            #expect(
                appState.shouldSuppressNotification(
                    accountIdHex: primary.accountIdHex, accountRef: primary.label))
            #expect(
                !appState.shouldSuppressNotification(
                    accountIdHex: secondary.accountIdHex, accountRef: secondary.label))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func repeatedAndMultiAccountUnlinksClearEachUnlinkedAccountAndKeepRemainingAccount() async throws
    {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let carol = accountSummary("carol", byte: "cc")
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex),
                    Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex),
                    Self.descriptor("carol-1", accountRef: carol.label, accountIdHex: carol.accountIdHex),
                ]
            )
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob, carol]
            appState.activeAccountRef = alice.label
            let generation = try #require(appState.runtimeEventsGeneration)

            // Repeated unlink for alice followed immediately by bob.
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: bob.accountIdHex, accountLabel: bob.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            #expect(store.remainingDeliveredIdentifiers == ["carol-1"])
            #expect(
                !appState.shouldSuppressNotification(
                    accountIdHex: carol.accountIdHex, accountRef: carol.label))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func liveUnlinkStillClearsNotificationsWhenRuntimeSuspendsImmediatelyAfterEvent() async throws {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let pendingRead = AsyncTestCheckpoint()
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex),
                    Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex),
                ],
                onReadPending: { await pendingRead.pause() }
            )
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                runtimeCloser: { _ in }
            )
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob]
            appState.activeAccountRef = alice.label
            let generation = try #require(appState.runtimeEventsGeneration)

            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            await pendingRead.waitUntilPaused()

            // Suspend and release the runtime while Notification Center sweep is in flight.
            await appState.startRuntimeSuspension().value
            #expect(appState.client == nil)

            await pendingRead.release()
            await appState.unlinkedNotifications.drain()

            #expect(store.remainingDeliveredIdentifiers == ["bob-1"])
        }
    }

    // MARK: - Launch / Refresh Missed Unlinks & Stale Refresh Race

    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func missedUnlinkIsSweptAtBootstrapWhetherSoleProfileOrWithAnotherSignedInProfile(
        soleProfile: Bool
    ) async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let alice = try await Self.seedImportedAccount(on: client)
            let bob =
                soleProfile
                ? accountSummary("bob", byte: "bb")
                : try await Self.seedImportedAccount(on: client)
            let unlinkedAlice = AccountSummaryFfi(
                label: alice.label,
                accountIdHex: alice.accountIdHex,
                localSigning: alice.localSigning,
                externalSigning: alice.externalSigning,
                signedOut: true,
                running: false,
                unlinked: true
            )
            let listedAccounts = soleProfile ? [unlinkedAlice] : [unlinkedAlice, bob]
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor(
                        "stale-alice", accountRef: unlinkedAlice.label,
                        accountIdHex: unlinkedAlice.accountIdHex.uppercased()),
                    Self.descriptor("keep-bob", accountRef: bob.label, accountIdHex: bob.accountIdHex),
                ]
            )
            let reads = AccountRefreshReads(
                listAccounts: { _ in listedAccounts },
                onboardingSnapshot: { _, _ in nil }
            )
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                runtimeStarter: { _ in },
                runtimeCloser: { _ in },
                accountRefreshReads: reads
            )
            appState.setAppSceneActive(true)

            await appState.bootstrap()

            #expect(appState.phase == (soleProfile ? .onboarding : .ready))
            #expect(store.remainingDeliveredIdentifiers == ["keep-bob"])
            await appState.startRuntimeSuspension().value
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func staleAccountRefreshStartedBeforeLiveUnlinkDoesNotClearTheUnlinkMark() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let alice = try await Self.seedImportedAccount(on: client)
            let refreshPaused = AsyncTestCheckpoint()
            let readCount = Mutex<Int>(0)
            let reads = AccountRefreshReads(
                listAccounts: { _ in
                    let callNumber = readCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if callNumber == 1 {
                        // Snapshot captured before the live unlink arrived.
                        await refreshPaused.pause()
                        return [alice]
                    }
                    // Cancel follow-up refreshes (such as DeviceLinkStore's) so only
                    // the stale pre-unlink refresh reaches `reconcile`.
                    throw CancellationError()
                },
                onboardingSnapshot: { _, _ in nil }
            )
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex)
                ]
            )
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                accountRefreshReads: reads
            )
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice]
            appState.activeAccountRef = alice.label
            let generation = try #require(appState.runtimeEventsGeneration)

            let staleRefresh = Task { try await appState.refreshAccounts(refreshUnreadSummaries: false) }
            await refreshPaused.waitUntilPaused()

            // Unlink lands while the older refresh is awaiting storage.
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            await refreshPaused.release()
            try await staleRefresh.value

            #expect(appState.accounts.contains { $0.accountIdHex == alice.accountIdHex && !$0.unlinked })
            #expect(
                appState.shouldSuppressNotification(
                    accountIdHex: alice.accountIdHex, accountRef: alice.label))
            #expect(store.remainingDeliveredIdentifiers.isEmpty)
        }
    }

    // MARK: - Leave Unlinked & Concurrent Account Removal

    @Test(.marmotRuntimeConcurrencyLimit)
    func leaveUnlinkedAccountClearsNotificationsEvenWhenRefreshFailsOrAccountIsAlreadyAbsent()
        async throws
    {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let orphanId = hex("dd")
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex),
                    Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex),
                    Self.descriptor("orphan-1", accountRef: "orphan", accountIdHex: orphanId),
                ]
            )
            let reads = AccountRefreshReadsStub()
            reads.beforeListAccounts = { throw URLError(.notConnectedToInternet) }
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                accountRefreshReads: reads.reads
            )
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob]
            appState.activeAccountRef = alice.label

            await appState.leaveUnlinkedAccount(accountIdHex: alice.accountIdHex.uppercased())
            #expect(store.remainingDeliveredIdentifiers == ["bob-1", "orphan-1"])
            #expect(appState.activeAccountRef == nil)
            #expect(appState.phase == .ready)

            // An unlink for an account already absent from `accounts` still clears its orphan alerts.
            await appState.leaveUnlinkedAccount(accountIdHex: orphanId.uppercased())
            #expect(store.remainingDeliveredIdentifiers == ["bob-1"])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func staleUnlinkedRemovalThrowsWithoutClearingNotificationsOfHealthyAccount() async throws {
        try await withTestClient { client in
            let store = FakeNotificationCenterStore()
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            await appState.bootstrap()
            let account = try await appState.createIdentity()
            store.seedDelivered(
                Self.descriptor("healthy-1", accountRef: account.label, accountIdHex: account.accountIdHex))

            await #expect(throws: ProfileNotUnlinkedError.self) {
                try await appState.removeUnlinkedAccount(accountRef: account.accountIdHex)
            }

            #expect(store.remainingDeliveredIdentifiers == ["healthy-1"])
            #expect(
                !appState.shouldSuppressNotification(
                    accountIdHex: account.accountIdHex, accountRef: account.label))
            await appState.startRuntimeSuspension().value
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, arguments: [true, false])
    func removingAnUnlinkedAccountClearsItsNotificationsWithoutAffectingAnotherAccount(
        removingActive: Bool
    ) async throws {
        try await withTestClient { client in
            let store = FakeNotificationCenterStore()
            let reportUnlinked = Mutex<String?>(nil)
            let readyAccountIDs = Mutex<Set<String>>([])
            let reads = AccountRefreshReads(
                listAccounts: { liveClient in
                    let targetId = reportUnlinked.withLock { $0 }
                    return try await liveClient.listAccounts().map { summary in
                        guard let targetId, summary.accountIdHex == targetId else { return summary }
                        return AccountSummaryFfi(
                            label: summary.label,
                            accountIdHex: summary.accountIdHex,
                            localSigning: summary.localSigning,
                            externalSigning: summary.externalSigning,
                            signedOut: true,
                            running: false,
                            unlinked: true
                        )
                    }
                },
                onboardingSnapshot: { liveClient, accountID in
                    if readyAccountIDs.withLock({ $0.contains(accountID) }) { return nil }
                    return try await liveClient.onboardingSnapshot(accountID: accountID)
                }
            )
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                accountRefreshReads: reads
            )
            appState.setAppSceneActive(true)
            await appState.bootstrap()
            let alice = try await appState.createIdentity()
            let bob = try await Self.seedImportedAccount(on: client)
            readyAccountIDs.withLock { _ = $0.insert(bob.accountIdHex) }
            try await appState.refreshAccounts(refreshUnreadSummaries: false)
            appState.activeAccountRef = removingActive ? alice.label : bob.label
            store.seedDelivered(
                Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex))
            store.seedDelivered(
                Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex))
            reportUnlinked.withLock { $0 = alice.accountIdHex }

            try await appState.removeUnlinkedAccount(accountRef: alice.accountIdHex.uppercased())

            #expect(store.remainingDeliveredIdentifiers == ["bob-1"])
            #expect(appState.accounts.map(\.accountIdHex) == [bob.accountIdHex])
            #expect(
                appState.shouldSuppressNotification(
                    accountIdHex: alice.accountIdHex, accountRef: alice.label))
            #expect(
                !appState.shouldSuppressNotification(accountIdHex: bob.accountIdHex, accountRef: bob.label))
            if !removingActive {
                #expect(appState.activeAccountRef == bob.label)
            }
            await appState.startRuntimeSuspension().value
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func concurrentLiveUnlinkOfSecondAccountStillClearsWhileFirstAccountIsExiting() async throws {
        try await withTestClient { client in
            let store = FakeNotificationCenterStore()
            let exitPaused = AsyncTestCheckpoint()
            let readyAccountIDs = Mutex<Set<String>>([])
            let reads = AccountRefreshReads(
                listAccounts: AccountRefreshReads.live.listAccounts,
                onboardingSnapshot: { liveClient, accountID in
                    if readyAccountIDs.withLock({ $0.contains(accountID) }) { return nil }
                    return try await liveClient.onboardingSnapshot(accountID: accountID)
                }
            )
            let appState = AppState.test(
                client: client,
                notifications: store.makeNotifications(),
                accountRefreshReads: reads
            )
            appState.setAppSceneActive(true)
            await appState.bootstrap()
            let alice = try await appState.createIdentity()
            let bob = try await Self.seedImportedAccount(on: client)
            readyAccountIDs.withLock { _ = $0.insert(bob.accountIdHex) }
            try await appState.refreshAccounts(refreshUnreadSummaries: false)
            appState.activeAccountRef = alice.label
            store.seedDelivered(
                Self.descriptor("alice-1", accountRef: alice.label, accountIdHex: alice.accountIdHex))
            store.seedDelivered(
                Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex))
            appState.afterAccountExitClientCapturedForTesting = {
                await exitPaused.pause()
            }
            defer { appState.afterAccountExitClientCapturedForTesting = nil }

            let signOutTask = Task { await appState.signOut() }
            await exitPaused.waitUntilPaused()
            #expect(appState.isAccountExitInProgress)

            // While alice is mid sign-out, bob is unlinked live.
            let generation = try #require(appState.runtimeEventsGeneration)
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: bob.accountIdHex, accountLabel: bob.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            #expect(store.remainingDeliveredIdentifiers == ["alice-1"])
            await exitPaused.release()
            #expect(await signOutTask.value)
            await appState.startRuntimeSuspension().value
        }
    }

    // MARK: - Notification Delivery Race Conditions

    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func notificationInPreparationIsDroppedWhenAccountUnlinksOrIsRemovedMidPreparation(
        thenRemoved: Bool
    ) async throws {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let prepPaused = AsyncTestCheckpoint()
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex)
                ]
            )
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob]
            appState.activeAccountRef = bob.label
            appState.configureNotifications()

            let incoming = notificationUpdate(
                notificationKey: "late-alice",
                accountRef: alice.label,
                accountIdHex: alice.accountIdHex,
                groupIdHex: "g-1"
            )
            let deliverTask = Task {
                await appState.notificationCoordinator.handleNotificationUpdate(
                    incoming,
                    host: appState,
                    readLocalNotificationsEnabled: { _, _ in
                        await prepPaused.pause()
                        return true
                    },
                    readChatIsArchived: { _, _ in false }
                )
            }
            await prepPaused.waitUntilPaused()

            let generation = try #require(appState.runtimeEventsGeneration)
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()
            if thenRemoved {
                appState.accountStore.accounts.removeAll { $0.accountIdHex == alice.accountIdHex }
            }

            await prepPaused.release()
            await deliverTask.value

            #expect(store.scheduledIdentifiers.isEmpty)
            #expect(store.remainingDeliveredIdentifiers == ["bob-1"])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func notificationPostedDuringUnlinkIsWithdrawnImmediatelyByIdentifier() async throws {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let postPaused = AsyncTestCheckpoint()
            let store = FakeNotificationCenterStore(
                delivered: [
                    Self.descriptor("bob-1", accountRef: bob.label, accountIdHex: bob.accountIdHex)
                ],
                onSchedule: { _ in await postPaused.pause() }
            )
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob]
            appState.activeAccountRef = bob.label
            appState.configureNotifications()

            let raced = notificationUpdate(
                notificationKey: "raced-invite",
                trigger: .groupInvite,
                accountRef: alice.label,
                accountIdHex: alice.accountIdHex,
                groupIdHex: "g-raced",
                messageIdHex: nil
            )
            let postTask = Task {
                await appState.notificationCoordinator.handleNotificationUpdate(
                    raced,
                    host: appState,
                    readLocalNotificationsEnabled: { _, _ in true },
                    readChatIsArchived: { _, _ in false }
                )
            }
            await postPaused.waitUntilPaused()

            // Unlink arrives while `addNotificationRequest` is mid-flight.
            let generation = try #require(appState.runtimeEventsGeneration)
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            await postPaused.release()
            await postTask.value

            #expect(store.remainingDeliveredIdentifiers == ["bob-1"])
            #expect(store.remainingPendingIdentifiers.isEmpty)
            #expect(store.removedDeliveredIdentifiers.contains("raced-invite"))
            #expect(store.removedPendingIdentifiers.contains("raced-invite"))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func healthyAccountNotificationsAndReSignedInAccountDeliverNormally() async throws {
        try await withTestClient { client in
            let alice = accountSummary("alice", byte: "aa")
            let bob = accountSummary("bob", byte: "bb")
            let store = FakeNotificationCenterStore()
            let appState = AppState.test(client: client, notifications: store.makeNotifications())
            appState.setAppSceneActive(true)
            appState.setPhase(.ready)
            appState.accountStore.accounts = [alice, bob]
            appState.activeAccountRef = bob.label
            appState.configureNotifications()

            // Unlink alice, then verify bob still delivers and alice's action failure is suppressed.
            let generation = try #require(appState.runtimeEventsGeneration)
            appState.handleRuntimeEvent(
                .deviceUnlinked(accountIdHex: alice.accountIdHex, accountLabel: alice.label),
                generation: generation
            )
            await appState.unlinkedNotifications.drain()

            await appState.notifications.presentNotificationActionFailure(
                title: "Reply not sent",
                body: "Open the chat to try again.",
                route: LocalNotificationRoute(
                    accountRef: alice.label,
                    groupIdHex: "g-1",
                    notificationKey: "fail-alice",
                    messageIdHex: "m-1"
                )
            )
            #expect(store.scheduledIdentifiers.isEmpty)

            let bobUpdate = notificationUpdate(
                notificationKey: "bob-invite",
                trigger: .groupInvite,
                accountRef: bob.label,
                accountIdHex: bob.accountIdHex,
                groupIdHex: "g-bob",
                messageIdHex: nil
            )
            await appState.notificationCoordinator.handleNotificationUpdate(
                bobUpdate,
                host: appState,
                readLocalNotificationsEnabled: { _, _ in true },
                readChatIsArchived: { _, _ in false }
            )
            #expect(store.scheduledIdentifiers == ["bob-invite"])

            // Re-signing alice in cleanly lifts the earlier unlink mark.
            appState.unlinkedNotifications.noteAccountSignedIn(accountIdHex: alice.accountIdHex)
            let aliceUpdate = notificationUpdate(
                notificationKey: "alice-back",
                trigger: .groupInvite,
                accountRef: alice.label,
                accountIdHex: alice.accountIdHex,
                groupIdHex: "g-alice",
                messageIdHex: nil
            )
            await appState.notificationCoordinator.handleNotificationUpdate(
                aliceUpdate,
                host: appState,
                readLocalNotificationsEnabled: { _, _ in true },
                readChatIsArchived: { _, _ in false }
            )
            #expect(store.scheduledIdentifiers == ["bob-invite", "alice-back"])
        }
    }

    @Test func transientAccountExclusionDuringInFlightPresentPreservesEarlierDeliveredAlerts() async throws {
        let linked = accountSummary("acct-linked", byte: "41")
        let priorDelivered = Self.descriptor(
            "prior-delivered-alert",
            accountRef: linked.label,
            accountIdHex: linked.accountIdHex
        )
        let scheduleEntered = TestLatch()
        let scheduleRelease = TestLatch()
        defer { scheduleRelease.signal() }

        let store = FakeNotificationCenterStore(
            delivered: [priorDelivered],
            onSchedule: { _ in
                scheduleEntered.signal()
                try? await scheduleRelease.wait()
            }
        )
        let notifications = store.makeNotifications()
        let appState = AppState.test(notifications: notifications)
        appState.accountStore.accounts = [linked]
        appState.configureNotifications()

        let update = notificationUpdate(
            notificationKey: "in-flight-transient-exclusion",
            accountRef: linked.label,
            accountIdHex: linked.accountIdHex,
            senderName: "Bob",
            previewText: "Transient exclusion race",
            timestampMs: 9_200
        )

        let presentTask = Task {
            await notifications.present(update: update)
        }
        try await scheduleEntered.wait()

        // Simulate `refreshAccounts` transiently excluding a still-linked account
        // (e.g. checkpoint read failure or unfinished setup) without marking it unlinked.
        appState.accountStore.accounts = []
        scheduleRelease.signal()
        await presentTask.value

        let scheduledId = try #require(store.scheduledIdentifiers.first)
        #expect(store.remainingDeliveredIdentifiers == ["prior-delivered-alert"])
        #expect(!store.removedDeliveredIdentifiers.contains("prior-delivered-alert"))
        #expect(store.removedDeliveredIdentifiers == [scheduledId])
        #expect(store.removedPendingIdentifiers == [scheduledId])
    }

    // MARK: - Helpers

    private static func seedImportedAccount(on client: MarmotClient) async throws -> AccountSummaryFfi
    {
        let snapshot = try await client.marmot.beginOnboarding(
            nsec: TestKeys.randomNsec(),
            options: AccountSetupOptions.importOptions(runtimeRelays: client.relayUrls)
        )
        let accounts = try await client.listAccounts()
        return try #require(accounts.first { $0.accountIdHex == snapshot.accountIdHex })
    }

    private static func descriptor(
        _ identifier: String,
        accountRef: String?,
        accountIdHex: String?,
        groupIdHex: String = "group-a",
        isMessage: Bool = true,
        isActionFailure: Bool = false,
        hasRoute: Bool = true
    ) -> DeliveredNotificationDescriptor {
        let route: LocalNotificationRoute? =
            if hasRoute, let accountRef {
                LocalNotificationRoute(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    notificationKey: identifier,
                    messageIdHex: isMessage ? "msg-\(identifier)" : nil
                )
            } else {
                nil
            }
        return DeliveredNotificationDescriptor(
            identifier: identifier,
            route: route,
            isMessageNotification: isMessage,
            isActionFailure: isActionFailure,
            accountIdHex: accountIdHex,
            accountRef: accountRef
        )
    }
}

/// Thread-safe in-memory stand-in for `UNUserNotificationCenter` pending and
/// delivered queues, plugged into `AppNotifications`'s production injection
/// parameters.
private final class FakeNotificationCenterStore: Sendable {
    private struct State {
        var pending: [DeliveredNotificationDescriptor]
        var delivered: [DeliveredNotificationDescriptor]
        var scheduledIdentifiers: [String] = []
        var removedPendingIdentifiers: [String] = []
        var removedDeliveredIdentifiers: [String] = []
    }

    private let state: Mutex<State>
    private let onReadPending: (@Sendable () async -> Void)?
    private let onSchedule: (@Sendable (String) async -> Void)?

    init(
        pending: [DeliveredNotificationDescriptor] = [],
        delivered: [DeliveredNotificationDescriptor] = [],
        onReadPending: (@Sendable () async -> Void)? = nil,
        onSchedule: (@Sendable (String) async -> Void)? = nil
    ) {
        self.state = Mutex(State(pending: pending, delivered: delivered))
        self.onReadPending = onReadPending
        self.onSchedule = onSchedule
    }

    func seedDelivered(_ descriptor: DeliveredNotificationDescriptor) {
        state.withLock { $0.delivered.append(descriptor) }
    }

    var remainingPendingIdentifiers: [String] {
        state.withLock { $0.pending.map(\.identifier) }
    }

    var remainingDeliveredIdentifiers: [String] {
        state.withLock { $0.delivered.map(\.identifier) }
    }

    var scheduledIdentifiers: [String] {
        state.withLock { $0.scheduledIdentifiers }
    }

    var removedPendingIdentifiers: [String] {
        state.withLock { $0.removedPendingIdentifiers }
    }

    var removedDeliveredIdentifiers: [String] {
        state.withLock { $0.removedDeliveredIdentifiers }
    }

    @MainActor
    func makeNotifications() -> AppNotifications {
        AppNotifications(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .authorized },
            pendingNotificationDescriptorsProvider: { [self] in
                if let onReadPending { await onReadPending() }
                return state.withLock { $0.pending }
            },
            deliveredNotificationDescriptorsProvider: { [self] in
                state.withLock { $0.delivered }
            },
            pendingNotificationRequestsRemover: { [self] identifiers in
                let removed = Set(identifiers)
                state.withLock { state in
                    state.removedPendingIdentifiers.append(contentsOf: identifiers)
                    state.pending.removeAll { removed.contains($0.identifier) }
                }
            },
            deliveredNotificationIdentifiersRemover: { [self] identifiers in
                let removed = Set(identifiers)
                state.withLock { state in
                    state.removedDeliveredIdentifiers.append(contentsOf: identifiers)
                    state.delivered.removeAll { removed.contains($0.identifier) }
                }
            },
            notificationRequestScheduler: { [self] request in
                if let onSchedule { await onSchedule(request.identifier) }
                let descriptor = DeliveredNotificationDescriptor(request: request)
                state.withLock { state in
                    state.scheduledIdentifiers.append(request.identifier)
                    if request.trigger != nil {
                        state.pending.removeAll { $0.identifier == request.identifier }
                        state.pending.append(descriptor)
                    } else {
                        state.delivered.removeAll { $0.identifier == request.identifier }
                        state.delivered.append(descriptor)
                    }
                }
            },
            notificationClock: { 10 }
        )
    }
}
