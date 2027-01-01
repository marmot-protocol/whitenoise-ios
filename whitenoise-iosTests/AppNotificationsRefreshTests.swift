import Foundation
import MarmotKit
import Observation
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios
import UserNotifications

@MainActor
struct AppNotificationsRefreshTests {
    @Test func partialConversationReadRemovesOnlyTheConfirmedMessages() {
        let notifications = Self.deliveredDescriptors()

        let identifiers = DeliveredNotificationReadCleanupPolicy.identifiersToRemove(
            from: notifications,
            accountRef: "account-a",
            groupIdHex: "group-a",
            readMessageIdHexes: ["message-2"],
            removeEntireConversation: false
        )

        #expect(identifiers == ["request-2"])
    }

    @Test func fullyReadConversationRemovesItsMessageStackWithoutCrossingRoutes() {
        let identifiers = DeliveredNotificationReadCleanupPolicy.identifiersToRemove(
            from: Self.deliveredDescriptors(),
            accountRef: "account-a",
            groupIdHex: "group-a",
            readMessageIdHexes: ["message-2"],
            removeEntireConversation: true
        )

        #expect(identifiers == ["request-1", "request-2"])
    }

    @Test func deliveredNotificationReconciliationUsesSystemRequestIdentifiers() async {
        let removedIdentifiers = Mutex<[String]>([])
        let notifications = AppNotifications(
            deliveredNotificationDescriptorsProvider: { Self.deliveredDescriptors() },
            deliveredNotificationIdentifiersRemover: { identifiers in
                removedIdentifiers.withLock { $0 = identifiers }
            }
        )

        await notifications.reconcileDeliveredNotificationsAfterRead(
            accountRef: "account-a",
            groupIdHex: "group-a",
            readMessageIdHexes: ["message-2"],
            conversationStillHasUnread: false
        )
        await notifications.drainNotificationCenterMutations()

        #expect(removedIdentifiers.withLock { $0 } == ["request-1", "request-2"])
    }

    /// The pending-request removal is a blocking XPC round trip; sign-out calls
    /// this on the main actor, so it must return while the removal is stuck.
    @Test func cancellingForegroundBatchesDoesNotBlockTheMainActorOnNotificationCenter() async {
        let release = DispatchSemaphore(value: 0)
        let removals = Mutex<[(identifiers: [String], onMainThread: Bool, timedOut: Bool)]>([])
        var scheduled: [String] = []
        let notifications = AppNotifications(
            pendingNotificationRequestsRemover: { identifiers in
                let onMainThread = Thread.isMainThread
                let timedOut = release.wait(timeout: .now() + 5) == .timedOut
                removals.withLock { $0.append((identifiers, onMainThread, timedOut)) }
            },
            notificationRequestScheduler: { scheduled.append($0.identifier) },
            notificationClock: { 10 }
        )
        await notifications.present(update: Self.messageUpdate("message-1"))
        let batchIdentifier = ForegroundNotificationBatch.identifier(account: "account-a", group: "group-a")

        notifications.cancelForegroundBatches(accountRef: "account-a")
        release.signal()
        await notifications.drainNotificationCenterMutations()

        let recorded = removals.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded.first?.identifiers == [batchIdentifier])
        #expect(recorded.first?.onMainThread == false)
        #expect(recorded.first?.timedOut == false)
        #expect(scheduled == [batchIdentifier])
    }

    @Test func requestsScheduledAfterCancellationLandAfterTheRemoval() async {
        let events = Mutex<[String]>([])
        let notifications = AppNotifications(
            pendingNotificationRequestsRemover: { identifiers in
                // Models a slow synchronous removal, not a wait.
                // swiftlint:disable:next no_test_sleep
                Thread.sleep(forTimeInterval: 0.05)
                events.withLock { $0.append(contentsOf: identifiers.map { "remove \($0)" }) }
            },
            notificationRequestScheduler: { request in
                events.withLock { $0.append("add \(request.identifier)") }
            },
            notificationClock: { 10 }
        )
        let batchIdentifier = ForegroundNotificationBatch.identifier(account: "account-a", group: "group-a")

        await notifications.present(update: Self.messageUpdate("message-1"))
        notifications.cancelForegroundBatches(accountRef: "account-a")
        await notifications.present(update: Self.messageUpdate("message-2"))

        #expect(events.withLock { $0 } == [
            "add \(batchIdentifier)",
            "remove \(batchIdentifier)",
            "add \(batchIdentifier)",
        ])
    }

    @Test func cancellingWithoutPendingBatchesSkipsNotificationCenter() async {
        let removals = Mutex(0)
        let notifications = AppNotifications(
            pendingNotificationRequestsRemover: { _ in removals.withLock { $0 += 1 } }
        )

        notifications.cancelForegroundBatches(accountRef: "account-a")
        await notifications.drainNotificationCenterMutations()

        #expect(removals.withLock { $0 } == 0)
    }

    @Test func applicationBadgeWritesRemainInUnreadProjectionOrder() async {
        var appliedCounts: [Int] = []
        let notifications = AppNotifications(
            applicationBadgeCountSetter: { count in
                appliedCounts.append(count)
            }
        )

        notifications.scheduleApplicationBadgeCount(3)
        notifications.scheduleApplicationBadgeCount(8)
        notifications.scheduleApplicationBadgeCount(0)
        await notifications.drainApplicationBadgeUpdates()

        #expect(appliedCounts == [3, 8, 0])
    }

    @Test func refreshClearsCachedTokenBeforeReregistering() async throws {
        var clearedBeforeRegister = false
        var notifications: AppNotifications?
        let created = AppNotifications(
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {
                if notifications?.apnsTokenHex == nil {
                    clearedBeforeRegister = true
                    notifications?.recordDeviceToken(Data([0x01, 0x02]))
                }
            }
        )
        notifications = created
        created.recordDeviceToken(Data([0xab, 0xcd]))

        _ = try await created.refreshApnsToken(
            timeoutNanoseconds: 500_000_000,
            pollIntervalNanoseconds: 10_000_000
        )

        #expect(clearedBeforeRegister)
    }

    @Test func refreshReturnsTokenDeliveredAfterReregistration() async throws {
        var notifications: AppNotifications?
        let created = AppNotifications(
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {
                notifications?.recordDeviceToken(Data([0x01, 0x02]))
            }
        )
        notifications = created
        created.recordDeviceToken(Data([0xab, 0xcd]))

        let token = try await created.refreshApnsToken(
            timeoutNanoseconds: 500_000_000,
            pollIntervalNanoseconds: 10_000_000
        )
        #expect(token == "0102")
    }

    @Test func refreshThrowsWhenPermissionIsDenied() async {
        let notifications = AppNotifications(
            authorizationStatusProvider: { .denied },
            remoteNotificationRegistrar: {
                Issue.record("should not request remote registration when permission is denied")
            }
        )
        notifications.recordDeviceToken(Data([0x01]))

        do {
            _ = try await notifications.refreshApnsToken(
                timeoutNanoseconds: 50_000_000,
                pollIntervalNanoseconds: 10_000_000
            )
            Issue.record("expected permissionDenied")
        } catch let error as NotificationSettingsActionError {
            guard case .permissionDenied = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(notifications.apnsTokenHex == "01")
    }

    @Test func refreshThrowsWhenRegistrationFails() async {
        // Inject the failure through the registrar so it is recorded after
        // refreshApnsToken clears prior state, rather than racing a fixed sleep
        // against task scheduling (which flakes under load).
        var notifications: AppNotifications?
        let created = AppNotifications(
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {
                notifications?.recordRegistrationFailure(
                    NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulator unavailable"])
                )
            }
        )
        notifications = created
        created.recordDeviceToken(Data([0x01]))

        do {
            _ = try await created.refreshApnsToken(
                timeoutNanoseconds: 500_000_000,
                pollIntervalNanoseconds: 10_000_000
            )
            Issue.record("expected refresh to fail when APNS registration fails")
        } catch let error as NotificationSettingsActionError {
            guard case let .apnsRegistrationFailed(message) = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
            #expect(message == "Simulator unavailable")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func refreshThrowsWhenTokenDoesNotArriveInTime() async {
        let notifications = AppNotifications(
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {}
        )
        notifications.recordDeviceToken(Data([0x01]))

        do {
            _ = try await notifications.refreshApnsToken(
                timeoutNanoseconds: 50_000_000,
                pollIntervalNanoseconds: 10_000_000
            )
            Issue.record("expected apnsTokenRefreshTimedOut")
        } catch let error as NotificationSettingsActionError {
            guard case .apnsTokenRefreshTimedOut = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(notifications.apnsTokenHex == nil)
    }

    @Test func apnsTokenAndRegistrationErrorChangesNotifyObservers() async {
        let notifications = AppNotifications(
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {}
        )

        var tokenChanged = false
        withObservationTracking {
            _ = notifications.apnsTokenHex
        } onChange: {
            tokenChanged = true
        }
        notifications.recordDeviceToken(Data([0xab, 0xcd]))
        #expect(tokenChanged)
        #expect(notifications.apnsTokenHex == "abcd")

        var errorSet = false
        withObservationTracking {
            _ = notifications.lastRegistrationError
        } onChange: {
            errorSet = true
        }
        notifications.recordRegistrationFailure(
            NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "offline"])
        )
        #expect(errorSet)
        #expect(notifications.lastRegistrationError == "Offline")

        var errorCleared = false
        withObservationTracking {
            _ = notifications.lastRegistrationError
        } onChange: {
            errorCleared = true
        }
        notifications.recordDeviceToken(Data([0xef]))
        #expect(errorCleared)
        #expect(notifications.lastRegistrationError == nil)

        var tokenCleared = false
        withObservationTracking {
            _ = notifications.apnsTokenHex
        } onChange: {
            tokenCleared = true
        }
        _ = try? await notifications.refreshApnsToken(
            timeoutNanoseconds: 0,
            pollIntervalNanoseconds: 0
        )
        #expect(tokenCleared)
        #expect(notifications.apnsTokenHex == nil)
    }

    @Test func unlinkPolicyMatchesOnlyTargetAccountAndDeduplicates() {
        let unlinkedId = hex("aa")
        let healthyId = hex("bb")
        let notifications = [
            Self.descriptor(
                identifier: "unlinked-msg",
                accountRef: "alice",
                groupIdHex: hex("10"),
                messageIdHex: "k1",
                accountIdHex: unlinkedId
            ),
            Self.descriptor(
                identifier: "unlinked-msg",
                accountRef: "alice",
                groupIdHex: hex("10"),
                messageIdHex: "k1",
                accountIdHex: unlinkedId
            ),
            Self.descriptor(
                identifier: "unlinked-legacy-ref",
                accountRef: "alice",
                groupIdHex: hex("11"),
                messageIdHex: "k2"
            ),
            Self.descriptor(
                identifier: "reused-label-healthy",
                accountRef: "alice",
                groupIdHex: hex("12"),
                messageIdHex: "k3",
                accountIdHex: healthyId
            ),
            Self.descriptor(
                identifier: "healthy-msg",
                accountRef: "bob",
                groupIdHex: hex("20"),
                messageIdHex: "k4",
                accountIdHex: healthyId
            ),
            DeliveredNotificationDescriptor(
                identifier: "generic-fallback",
                route: nil,
                isMessageNotification: false,
                isActionFailure: false
            ),
        ]

        let removed = AccountNotificationCleanupPolicy.identifiersToRemove(
            from: notifications,
            matchingAccountIdHexes: [unlinkedId],
            accountRefs: ["alice"]
        )
        #expect(removed == ["unlinked-msg", "unlinked-legacy-ref"])

        // When target IDs are empty, notifications carrying an explicit accountIdHex
        // must not fall back to accountRef matching.
        let refOnlyRemoved = AccountNotificationCleanupPolicy.identifiersToRemove(
            from: notifications,
            matchingAccountIdHexes: [],
            accountRefs: ["alice"]
        )
        #expect(refOnlyRemoved == ["unlinked-legacy-ref"])
    }

    @Test func markAccountUnlinkedSweepsOnceAndSkipsSubsequentRefreshes() async {
        let unlinkedId = hex("aa")
        let healthyId = hex("bb")
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        var pendingQueryCount = 0
        var deliveredQueryCount = 0

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                pendingQueryCount += 1
                return [
                    Self.descriptor(
                        identifier: "pending-unlinked",
                        accountRef: "alice",
                        groupIdHex: hex("10"),
                        messageIdHex: "kp",
                        accountIdHex: unlinkedId
                    ),
                ]
            },
            deliveredNotificationDescriptorsProvider: {
                deliveredQueryCount += 1
                return [
                    Self.descriptor(
                        identifier: "delivered-unlinked",
                        accountRef: "alice",
                        groupIdHex: hex("10"),
                        messageIdHex: "kd1",
                        accountIdHex: unlinkedId
                    ),
                    Self.descriptor(
                        identifier: "delivered-healthy",
                        accountRef: "bob",
                        groupIdHex: hex("20"),
                        messageIdHex: "kd2",
                        accountIdHex: healthyId
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
        )

        let appState = AppState.test(notifications: notifications)
        let firstSweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: unlinkedId,
            accountRef: "alice"
        )
        #expect(firstSweep != nil)
        if let firstSweep {
            await firstSweep.value
        }

        // A second mark for the same unlinked account does not re-query Notification Center.
        let secondSweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: unlinkedId,
            accountRef: "alice"
        )
        #expect(secondSweep == nil)
        #expect(pendingQueryCount == 1)
        #expect(deliveredQueryCount == 1)
        #expect(Set(removedPending.withLock { $0 }) == ["pending-unlinked", "delivered-unlinked"])
        #expect(Set(removedDelivered.withLock { $0 }) == ["pending-unlinked", "delivered-unlinked"])
        #expect(appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "alice"))
        #expect(!appState.isAccountUnlinked(accountIdHex: healthyId, accountRef: "bob"))

        // Erasure clears unlinked marks.
        appState.resetInMemoryStateForErasure()
        #expect(!appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "alice"))
    }

    @Test func presentSkipsAlreadyUnlinkedAndWithdrawsRequestWhenUnlinkedMidAdd() async {
        let unlinkedId = hex("aa")
        let addPaused = AsyncTestCheckpoint()
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        var addedIdentifiers: [String] = []

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } },
            notificationRequestScheduler: { request in
                addedIdentifiers.append(request.identifier)
                await addPaused.pause()
            }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        let update = Self.messageUpdate(hex("01"), accountRef: "alice", accountIdHex: unlinkedId)

        // Start presenting while linked; unlink arrives while addNotificationRequest is suspended.
        let presentTask = Task { @MainActor in
            await notifications.present(update: update)
        }
        await addPaused.waitUntilPaused()
        let sweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: unlinkedId,
            accountRef: "alice"
        )
        await addPaused.release()
        await presentTask.value
        if let sweep {
            await sweep.value
        }

        #expect(addedIdentifiers.count == 1)
        let postedId = addedIdentifiers[0]
        #expect(removedPending.withLock { $0 }.contains(postedId))
        #expect(removedDelivered.withLock { $0 }.contains(postedId))

        // Once marked unlinked, subsequent present calls do not schedule a request at all.
        await notifications.present(update: Self.messageUpdate(hex("02"), accountRef: "alice", accountIdHex: unlinkedId))
        #expect(addedIdentifiers.count == 1)
    }

    @Test func willPresentSuppressesBannerWhenUnlinkedDuringAsyncSettingsRead() async {
        let unlinkedId = hex("aa")
        let readPaused = AsyncTestCheckpoint()
        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            localNotificationsEnabledProvider: { _ in
                await readPaused.pause()
                return true
            },
            pendingNotificationRequestsRemover: { _ in },
            deliveredNotificationIdentifiersRemover: { _ in }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        let userInfo: [AnyHashable: Any] = [
            LocalNotificationProjection.accountIdHexKey: unlinkedId,
            LocalNotificationProjection.accountRefKey: "alice",
            LocalNotificationProjection.groupIdHexKey: hex("10"),
            LocalNotificationProjection.notificationKeyKey: "k-mid-read",
        ]

        // Start evaluating foreground presentation while linked; unlink arrives mid-read.
        let evalTask = Task { @MainActor in
            await notifications.presentationOptions(for: userInfo)
        }
        await readPaused.waitUntilPaused()
        let sweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: unlinkedId,
            accountRef: "alice"
        )
        await readPaused.release()
        let options = await evalTask.value
        if let sweep {
            await sweep.value
        }

        #expect(options.isEmpty)

        // Action-failure alerts for an unlinked account are suppressed too.
        let actionFailureInfo: [AnyHashable: Any] = [
            LocalNotificationProjection.accountRefKey: "alice",
            LocalNotificationProjection.groupIdHexKey: hex("10"),
            LocalNotificationProjection.notificationKeyKey: "k-action-fail",
            LocalNotificationProjection.deliveryDispositionKey:
                LocalNotificationProjection.actionFailureDisposition,
        ]
        #expect(await notifications.presentationOptions(for: actionFailureInfo).isEmpty)
    }

    @Test func staleUnlinkSweepDoesNotRemoveNotificationsAfterFreshActivation() async {
        let accountId = hex("aa")
        let sweepPaused = AsyncTestCheckpoint()
        let pauseOnNextRead = Mutex(true)
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: {
                if pauseOnNextRead.withLock({ value in
                    let shouldPause = value
                    value = false
                    return shouldPause
                }) {
                    await sweepPaused.pause()
                }
                return [
                    Self.descriptor(
                        identifier: "fresh-activation-note",
                        accountRef: "alice",
                        groupIdHex: hex("10"),
                        messageIdHex: "m-fresh",
                        accountIdHex: accountId
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)

        let staleSweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: accountId,
            accountRef: "alice"
        )
        await sweepPaused.waitUntilPaused()

        // Fresh activation clears suppression and cancels the in-flight sweep before it commits.
        appState.clearUnlinkedNotificationSuppression(forAccountIdHex: accountId)
        await sweepPaused.release()
        await staleSweep?.value

        #expect(!appState.isAccountUnlinked(accountIdHex: accountId, accountRef: "alice"))
        #expect(removedPending.withLock { $0 }.isEmpty)
        #expect(removedDelivered.withLock { $0 }.isEmpty)

        // A later unlink starts a new sweep that removes the notification normally.
        let freshSweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: accountId,
            accountRef: "alice"
        )
        await freshSweep?.value
        #expect(removedPending.withLock { $0 } == ["fresh-activation-note"])
        #expect(removedDelivered.withLock { $0 } == ["fresh-activation-note"])
    }

    @Test func presentNotificationActionFailureSkipsAlreadyUnlinkedAndWithdrawsMidAdd() async {
        let unlinkedId = hex("aa")
        let addPaused = AsyncTestCheckpoint()
        let shouldPauseNextAdd = Mutex(false)
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        var addedIdentifiers: [String] = []

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } },
            notificationRequestScheduler: { request in
                addedIdentifiers.append(request.identifier)
                if shouldPauseNextAdd.withLock({ $0 }) {
                    await addPaused.pause()
                }
            }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)

        let linkedRoute = LocalNotificationRoute(
            accountRef: "bob",
            groupIdHex: hex("20"),
            notificationKey: "k-linked",
            messageIdHex: "m-linked"
        )
        await notifications.presentNotificationActionFailure(
            title: "Reply failed",
            body: "Open the chat to try again.",
            route: linkedRoute
        )
        #expect(addedIdentifiers == ["action-failure:k-linked"])
        #expect(removedDelivered.withLock { $0 }.isEmpty)

        // Unlink arriving while addNotificationRequest is suspended withdraws the failure alert.
        shouldPauseNextAdd.withLock { $0 = true }
        let unlinkedRoute = LocalNotificationRoute(
            accountRef: "alice",
            groupIdHex: hex("10"),
            notificationKey: "k-mid-add",
            messageIdHex: "m-mid-add"
        )
        let failureTask = Task { @MainActor in
            await notifications.presentNotificationActionFailure(
                title: "Reply failed",
                body: "Open the chat to try again.",
                route: unlinkedRoute
            )
        }
        await addPaused.waitUntilPaused()
        let sweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: unlinkedId,
            accountRef: "alice"
        )
        await addPaused.release()
        await failureTask.value
        await sweep?.value

        #expect(addedIdentifiers == ["action-failure:k-linked", "action-failure:k-mid-add"])
        #expect(removedPending.withLock { $0 }.contains("action-failure:k-mid-add"))
        #expect(removedDelivered.withLock { $0 }.contains("action-failure:k-mid-add"))

        // Once unlinked, subsequent action-failure alerts do not schedule at all.
        shouldPauseNextAdd.withLock { $0 = false }
        let afterUnlinkRoute = LocalNotificationRoute(
            accountRef: "alice",
            groupIdHex: hex("10"),
            notificationKey: "k-after",
            messageIdHex: "m-after"
        )
        await notifications.presentNotificationActionFailure(
            title: "Reply failed",
            body: "Open the chat to try again.",
            route: afterUnlinkRoute
        )
        #expect(addedIdentifiers == ["action-failure:k-linked", "action-failure:k-mid-add"])
    }

    @Test func conversationCleanupMatchesAllTypesForDeletedChatWithoutCrossingChatsOrProfiles() {
        let profileA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let profileB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let group1 = "1111111111111111111111111111111111111111111111111111111111111111"
        let group2 = "2222222222222222222222222222222222222222222222222222222222222222"

        let notifications: [DeliveredNotificationDescriptor] = [
            Self.descriptor(
                identifier: "msg-a-g1",
                accountRef: "alice",
                groupIdHex: group1,
                messageIdHex: "m1",
                accountIdHex: profileA
            ),
            DeliveredNotificationDescriptor(
                identifier: "invite-a-g1",
                route: LocalNotificationRoute(
                    accountRef: "alice",
                    groupIdHex: group1,
                    notificationKey: "invite-a-g1",
                    messageIdHex: nil
                ),
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: profileA
            ),
            DeliveredNotificationDescriptor(
                identifier: "membership-a-g1",
                route: LocalNotificationRoute(
                    accountRef: "alice",
                    groupIdHex: group1.uppercased(),
                    notificationKey: "membership-a-g1",
                    messageIdHex: nil
                ),
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: profileA.uppercased()
            ),
            Self.descriptor(
                identifier: "failure-a-g1",
                accountRef: "alice",
                groupIdHex: group1,
                messageIdHex: "m2",
                isActionFailure: true,
                accountIdHex: nil
            ),
            // Duplicate identifier across pending + delivered must be deduplicated.
            Self.descriptor(
                identifier: "msg-a-g1",
                accountRef: "alice",
                groupIdHex: group1,
                messageIdHex: "m1",
                accountIdHex: profileA
            ),
            // Sibling chat in profile A must stay.
            Self.descriptor(
                identifier: "msg-a-g2",
                accountRef: "alice",
                groupIdHex: group2,
                messageIdHex: "m3",
                accountIdHex: profileA
            ),
            // Same groupIdHex in profile B must stay (even if label were reused).
            Self.descriptor(
                identifier: "msg-b-g1",
                accountRef: "bob",
                groupIdHex: group1,
                messageIdHex: "m4",
                accountIdHex: profileB
            ),
            Self.descriptor(
                identifier: "reused-label-b-g1",
                accountRef: "alice",
                groupIdHex: group1,
                messageIdHex: "m5",
                accountIdHex: profileB
            ),
            // Account-level / non-chat notification without route must stay.
            DeliveredNotificationDescriptor(
                identifier: "non-chat-alert",
                route: nil,
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: profileA,
                accountRef: "alice"
            ),
        ]

        let removed = ConversationNotificationCleanupPolicy.identifiersToRemove(
            from: notifications,
            accountIdHex: profileA,
            accountRef: "alice",
            groupIdHex: group1
        )
        #expect(removed == ["msg-a-g1", "invite-a-g1", "membership-a-g1", "failure-a-g1"])
    }

    @Test func removingDeletedChatNotificationsCancelsOnlyItsForegroundBatchAndWithdrawsInFlightSchedule() async throws {
        let scheduleEntered = TestLatch()
        let scheduleRelease = TestLatch()
        defer { scheduleRelease.signal() }
        let pauseNextSchedule = Mutex(false)
        let scheduled = Mutex<[String]>([])
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } },
            notificationRequestScheduler: { request in
                let shouldPause = pauseNextSchedule.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    scheduleEntered.signal()
                    await scheduleRelease.hold()
                }
                scheduled.withLock { $0.append(request.identifier) }
            },
            notificationClock: { 10 }
        )

        // Seed foreground batches for two chats in account-a and the same group in account-b.
        await notifications.present(update: Self.messageUpdate("m-a1", accountRef: "account-a", accountIdHex: "owner-a"))
        await notifications.present(update: Self.messageUpdate("m-a2", accountRef: "account-a", accountIdHex: "owner-a", groupIdHex: "group-b"))
        await notifications.present(update: Self.messageUpdate("m-b1", accountRef: "account-b", accountIdHex: "owner-b"))

        // Start another foreground notification for (account-a, group-a) and pause it mid-schedule.
        pauseNextSchedule.withLock { $0 = true }
        let inFlight = Task { @MainActor in
            await notifications.present(update: Self.messageUpdate("m-a3", accountRef: "account-a", accountIdHex: "owner-a"))
        }
        try await scheduleEntered.wait()

        // Delete (account-a, group-a) while the schedule is in flight.
        await notifications.removeNotifications(
            forGroupIdHex: "group-a",
            accountRef: "account-a",
            accountIdHex: "owner-a"
        )
        let deletedBatchID = ForegroundNotificationBatch.identifier(account: "account-a", group: "group-a")
        let siblingBatchID = ForegroundNotificationBatch.identifier(account: "account-a", group: "group-b")
        let otherProfileBatchID = ForegroundNotificationBatch.identifier(account: "account-b", group: "group-a")
        #expect(removedPending.withLock { $0 } == [deletedBatchID])
        #expect(!removedPending.withLock { $0 }.contains(siblingBatchID))
        #expect(!removedPending.withLock { $0 }.contains(otherProfileBatchID))

        // Finish the in-flight schedule: post-await generation check must immediately withdraw it.
        scheduleRelease.signal()
        await inFlight.value
        #expect(removedPending.withLock { $0 } == [deletedBatchID, deletedBatchID])
        #expect(removedDelivered.withLock { $0 } == [deletedBatchID])

        // A stale pre-delete generation captured before an async coordinator read is dropped without scheduling.
        let staleGeneration: UInt64 = 0
        let countBeforeStale = scheduled.withLock { $0.count }
        await notifications.present(
            update: Self.messageUpdate("m-stale", accountRef: "account-a", accountIdHex: "owner-a"),
            expectedConversationCleanupGeneration: staleGeneration
        )
        #expect(scheduled.withLock { $0.count } == countBeforeStale)

        // A fresh notification after a later group rejoin/recreation still posts normally.
        let countBeforeFresh = scheduled.withLock { $0.count }
        let pendingBeforeFresh = removedPending.withLock { $0.count }
        await notifications.present(update: Self.messageUpdate("m-fresh", accountRef: "account-a", accountIdHex: "owner-a"))
        #expect(scheduled.withLock { $0.count } == countBeforeFresh + 1)
        #expect(removedPending.withLock { $0.count } == pendingBeforeFresh)
    }

    @Test func conversationCleanupPreservesAggregateOverflowSummaryWhileRemovingSingleChatOverflowSummary() {
        let totalGroups = NotificationPresentationPolicy.maxOverflowSummaries + 2
        let overflowUpdates = (0..<totalGroups).map { index in
            Self.messageUpdate(
                "msg-\(index)",
                accountRef: "account-a",
                accountIdHex: "owner-a",
                groupIdHex: String(format: "%064x", index + 1)
            )
        }
        let presentations = NotificationPresentationPolicy.overflowSummaryPresentations(from: overflowUpdates)
        #expect(presentations.count == NotificationPresentationPolicy.maxOverflowSummaries)

        let descriptors = presentations.map { presentation in
            let request = UNNotificationRequest(
                identifier: presentation.identifier,
                content: NotificationContentDecorator.makeContent(for: presentation),
                trigger: nil
            )
            return DeliveredNotificationDescriptor(request: request)
        }

        // Deleting the first single-conversation overflow bucket removes its summary.
        let firstSingle = presentations[0]
        #expect(!descriptors[0].isAggregateOverflowSummary)
        let removedForSingle = ConversationNotificationCleanupPolicy.identifiersToRemove(
            from: descriptors,
            accountIdHex: "owner-a",
            accountRef: "account-a",
            groupIdHex: firstSingle.route.groupIdHex
        )
        #expect(removedForSingle == [firstSingle.identifier])

        // Deleting the first folded chat in the tail aggregate must NOT remove the aggregate summary.
        let aggregate = presentations[presentations.count - 1]
        #expect(descriptors[descriptors.count - 1].isAggregateOverflowSummary)
        let removedForFoldedChat = ConversationNotificationCleanupPolicy.identifiersToRemove(
            from: descriptors,
            accountIdHex: "owner-a",
            accountRef: "account-a",
            groupIdHex: aggregate.route.groupIdHex
        )
        #expect(removedForFoldedChat.isEmpty)
    }

    @Test func deletionSweepPreservesNewGenerationNotificationsFromRecreatedChat() async throws {
        let sweepReadingPending = TestLatch()
        let allowSweepToRead = TestLatch()
        defer { allowSweepToRead.signal() }
        let clock = Mutex<TimeInterval>(10)
        let pendingRequests = Mutex<[String: UNNotificationRequest]>([:])
        let deliveredRequests = Mutex<[String: UNNotificationRequest]>([:])
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                sweepReadingPending.signal()
                await allowSweepToRead.hold()
                return pendingRequests.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            deliveredNotificationDescriptorsProvider: {
                deliveredRequests.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            pendingNotificationRequestsRemover: { ids in
                removedPending.withLock { $0.append(contentsOf: ids) }
                pendingRequests.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
                deliveredRequests.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            notificationRequestScheduler: { request in
                pendingRequests.withLock { $0[request.identifier] = request }
            },
            notificationClock: { clock.withLock { $0 } }
        )

        // 1. Pre-deletion notification is delivered before cleanup starts.
        await notifications.present(
            update: Self.messageUpdate("m-before", accountRef: "account-a", accountIdHex: "owner-a")
        )
        let preDeleteRequest = try #require(pendingRequests.withLock { $0.values.first })
        let preDeleteID = preDeleteRequest.identifier
        deliveredRequests.withLock { $0[preDeleteID] = preDeleteRequest }

        // 2. Start deletion sweep; it advances cleanup generation, cancels the pre-delete batch,
        //    and pauses before reading pending/delivered snapshots.
        let cleanupTask = Task {
            await notifications.removeNotifications(
                forGroupIdHex: "group-a",
                accountRef: "account-a",
                accountIdHex: "owner-a"
            )
        }
        try await sweepReadingPending.wait()
        await notifications.drainNotificationCenterMutations()
        removedPending.withLock { $0.removeAll() }

        // 3. A fresh delivery recreates the local chat (getting a new cleanup-stamped
        //    foreground batch identifier distinct from preDeleteID) plus a distinct non-batched alert.
        await notifications.present(
            update: Self.messageUpdate("m-recreated-same-id", accountRef: "account-a", accountIdHex: "owner-a")
        )
        let recreatedBatchID = try #require(
            pendingRequests.withLock { store in store.keys.first(where: { $0 != preDeleteID }) }
        )
        #expect(recreatedBatchID.hasPrefix("foreground-chat:"))
        let recreatedInvite = NotificationUpdateFfi(
            notificationKey: "invite-recreated",
            conversationKey: "chat",
            trigger: .groupInvite,
            accountRef: "account-a",
            accountIdHex: "owner-a",
            groupIdHex: "group-a",
            groupName: "Group",
            isDm: false,
            isMention: false,
            messageIdHex: nil,
            sender: NotificationUserFfi(accountIdHex: "sender", displayName: "Alice", pictureUrl: nil),
            receiver: NotificationUserFfi(accountIdHex: "owner-a", displayName: "Me", pictureUrl: nil),
            previewText: nil,
            reactionEmoji: nil,
            reactedToPreview: nil,
            timestampMs: 2,
            isFromSelf: false
        )
        await notifications.present(update: recreatedInvite)
        let recreatedInviteID = "invite-recreated"

        // 4. Sweep resumes: the gen-0 delivered request is removed, while both gen-1 pending requests survive.
        allowSweepToRead.signal()
        await cleanupTask.value
        #expect(removedDelivered.withLock { $0 } == [preDeleteID])
        #expect(removedPending.withLock { $0 }.isEmpty)
        let survivingPending = Set(pendingRequests.withLock { Array($0.keys) })
        #expect(survivingPending == Set([recreatedBatchID, recreatedInviteID]))

        // 5. A second deletion (sweep gen 2) removes both gen-1 recreated notifications.
        removedPending.withLock { $0.removeAll() }
        removedDelivered.withLock { $0.removeAll() }
        let secondCleanup = Task {
            await notifications.removeNotifications(
                forGroupIdHex: "group-a",
                accountRef: "account-a",
                accountIdHex: "owner-a"
            )
        }
        await secondCleanup.value
        #expect(Set(removedPending.withLock { $0 }) == Set([recreatedBatchID, recreatedInviteID]))
        #expect(pendingRequests.withLock { $0.isEmpty })
    }

    @Test func priorLaunchAndMetadataFreeNotificationsAreRemovedAfterRelaunchWhilePreservingOtherAccounts() async throws {
        // Launch 1: delete once (gen 1) and recreate chat so notifications carry Launch 1's session + high generation.
        let persistedPending = Mutex<[String: UNNotificationRequest]>([:])
        let persistedDelivered = Mutex<[String: UNNotificationRequest]>([:])
        let launch1 = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            notificationRequestScheduler: { request in
                persistedDelivered.withLock { $0[request.identifier] = request }
            },
            cleanupSessionID: "launch-1"
        )
        await launch1.removeNotifications(forGroupIdHex: "group-a", accountRef: "account-a", accountIdHex: "owner-a")
        await launch1.removeNotifications(forGroupIdHex: "group-other", accountRef: "account-a", accountIdHex: "owner-a")
        // Post notification in Launch 1 at generation 2 (higher than Launch 2's first sweep gen 1).
        await launch1.present(
            update: Self.messageUpdate("m-launch1", accountRef: "account-a", accountIdHex: "owner-a")
        )
        let launch1Req = try #require(persistedDelivered.withLock { $0.values.first })
        persistedPending.withLock { $0["pending-launch1"] = UNNotificationRequest(
            identifier: "pending-launch1",
            content: launch1Req.content,
            trigger: nil
        ) }

        // Add an NSE/metadata-free notification for the same chat + an untouched other-profile notification.
        let nseContent = UNMutableNotificationContent()
        nseContent.userInfo = LocalNotificationProjection.userInfo(for: LocalNotificationRoute(
            accountRef: "account-a",
            groupIdHex: "group-a",
            notificationKey: "nse-no-stamp",
            messageIdHex: "m-nse"
        )).merging([LocalNotificationProjection.accountIdHexKey: "owner-a"], uniquingKeysWith: { _, new in new })
        persistedDelivered.withLock {
            $0["nse-no-stamp"] = UNNotificationRequest(identifier: "nse-no-stamp", content: nseContent, trigger: nil)
        }
        let otherAccountContent = UNMutableNotificationContent()
        otherAccountContent.userInfo = LocalNotificationProjection.userInfo(for: LocalNotificationRoute(
            accountRef: "account-b",
            groupIdHex: "group-a",
            notificationKey: "other-account",
            messageIdHex: "m-other"
        )).merging([LocalNotificationProjection.accountIdHexKey: "owner-b"], uniquingKeysWith: { _, new in new })
        persistedDelivered.withLock {
            $0["other-account"] = UNNotificationRequest(identifier: "other-account", content: otherAccountContent, trigger: nil)
        }

        // Launch 2: fresh AppNotifications session starts epoch back at 0 -> first delete sweep is generation 1.
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let launch2 = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                persistedPending.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            deliveredNotificationDescriptorsProvider: {
                persistedDelivered.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } },
            cleanupSessionID: "launch-2"
        )
        await launch2.removeNotifications(forGroupIdHex: "group-a", accountRef: "account-a", accountIdHex: "owner-a")

        #expect(Set(removedPending.withLock { $0 }) == Set(["pending-launch1"]))
        #expect(Set(removedDelivered.withLock { $0 }) == Set(["pending-launch1", launch1Req.identifier, "nse-no-stamp"]))
        #expect(!removedDelivered.withLock { $0 }.contains("other-account"))
    }

    @Test func midSweepRecreatedForegroundBatchReusingDeliveredIdentifierSurvivesStalePendingSnapshot() async throws {
        let readingDelivered = TestLatch()
        let allowDeliveredRead = TestLatch()
        defer { allowDeliveredRead.signal() }
        let pendingRequests = Mutex<[String: UNNotificationRequest]>([:])
        let deliveredRequests = Mutex<[String: UNNotificationRequest]>([:])
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                pendingRequests.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            deliveredNotificationDescriptorsProvider: {
                readingDelivered.signal()
                await allowDeliveredRead.hold()
                return deliveredRequests.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            pendingNotificationRequestsRemover: { ids in
                removedPending.withLock { $0.append(contentsOf: ids) }
                pendingRequests.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
                deliveredRequests.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            notificationRequestScheduler: { request in
                pendingRequests.withLock { $0[request.identifier] = request }
            },
            notificationClock: { 10 }
        )

        // Pre-delete notification is already delivered (not in pending).
        await notifications.present(
            update: Self.messageUpdate("m-delivered-before", accountRef: "account-a", accountIdHex: "owner-a")
        )
        let batchID = try #require(pendingRequests.withLock { $0.keys.first })
        let deliveredReq = try #require(pendingRequests.withLock { $0.removeValue(forKey: batchID) })
        deliveredRequests.withLock { $0[batchID] = deliveredReq }

        // Start sweep: reads empty pending snapshot, then pauses before reading delivered.
        let sweepTask = Task {
            await notifications.removeNotifications(
                forGroupIdHex: "group-a",
                accountRef: "account-a",
                accountIdHex: "owner-a"
            )
        }
        try await readingDelivered.wait()
        await notifications.drainNotificationCenterMutations()
        removedPending.withLock { $0.removeAll() }

        // While delivered read is paused, chat is recreated and schedules a new gen-1 pending batch
        // with a distinct cleanup-stamped identifier.
        await notifications.present(
            update: Self.messageUpdate("m-recreated-mid-sweep", accountRef: "account-a", accountIdHex: "owner-a")
        )
        let recreatedBatchID = try #require(pendingRequests.withLock { $0.keys.first })
        #expect(recreatedBatchID != batchID)
        #expect(recreatedBatchID.hasPrefix("foreground-chat:"))

        // Sweep finishes: removes stale gen-0 delivered notification, does NOT cancel gen-1 pending replacement.
        allowDeliveredRead.signal()
        await sweepTask.value
        #expect(removedDelivered.withLock { $0 } == [batchID])
        #expect(removedPending.withLock { $0 }.isEmpty)
        #expect(pendingRequests.withLock { $0[recreatedBatchID] } != nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func bufferedPreDeleteCoordinatorUpdatesAreDroppedWhileRecreatedChatsStillNotify() async throws {
        try await withTestClient { client in
            let scheduled = Mutex<[String]>([])
            let conversationExists = Mutex<Bool>(false)
            let notifications = AppNotifications(
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: { [] },
                notificationRequestScheduler: { request in
                    scheduled.withLock { $0.append(request.identifier) }
                }
            )
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                notificationConversationExistenceRead: NotificationConversationExistenceRead { _, _ in
                    conversationExists.withLock { $0 }
                }
            )
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)

            // Mark the chat as locally deleted.
            await notifications.removeNotifications(
                forGroupIdHex: "group-a",
                accountRef: "account-a",
                accountIdHex: "owner-a"
            )

            // A buffered pre-delete update arrives after cleanup while the chat is still absent in MDK: dropped.
            await appState.notificationCoordinator.presentRuntimeNotificationUpdate(
                Self.messageUpdate("m-buffered", accountRef: "account-a", accountIdHex: "owner-a"),
                host: appState
            )
            #expect(scheduled.withLock { $0 }.isEmpty)

            // Once the chat is genuinely recreated in MDK, fresh updates notify again.
            conversationExists.withLock { $0 = true }
            await appState.notificationCoordinator.presentRuntimeNotificationUpdate(
                Self.messageUpdate("m-recreated", accountRef: "account-a", accountIdHex: "owner-a"),
                host: appState
            )
            #expect(scheduled.withLock { $0 }.count == 1)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func bulkAndAsyncAppStateDeleteGroupLocalClearsOnlySucceededChatsEvenAcrossProfileSwitch() async throws {
        let profileA = AccountSummaryFfi(
            label: "account-a",
            accountIdHex: String(repeating: "aa", count: 32),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let profileB = AccountSummaryFfi(
            label: "account-b",
            accountIdHex: String(repeating: "bb", count: 32),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let pendingSeed: [DeliveredNotificationDescriptor] = [
            Self.descriptor(identifier: "a-g1-pending", accountRef: "account-a", groupIdHex: "group-1", messageIdHex: "m1", accountIdHex: profileA.accountIdHex),
            Self.descriptor(identifier: "a-g2-pending", accountRef: "account-a", groupIdHex: "group-2", messageIdHex: "m2", accountIdHex: profileA.accountIdHex),
            Self.descriptor(identifier: "b-g1-pending", accountRef: "account-b", groupIdHex: "group-1", messageIdHex: "m3", accountIdHex: profileB.accountIdHex),
        ]
        let deliveredSeed: [DeliveredNotificationDescriptor] = [
            Self.descriptor(identifier: "a-g1-delivered", accountRef: "account-a", groupIdHex: "group-1", messageIdHex: "m4", accountIdHex: profileA.accountIdHex),
            Self.descriptor(identifier: "a-g2-delivered", accountRef: "account-a", groupIdHex: "group-2", messageIdHex: "m5", accountIdHex: profileA.accountIdHex),
            Self.descriptor(identifier: "b-g1-delivered", accountRef: "account-b", groupIdHex: "group-1", messageIdHex: "m6", accountIdHex: profileB.accountIdHex),
        ]
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { pendingSeed },
            deliveredNotificationDescriptorsProvider: { deliveredSeed },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
        )

        struct DeleteFailure: Error {}

        // Without a live runtime, deleteGroupLocal fails its runtime guard without clearing notifications.
        let offlineState = AppState.test(
            client: nil,
            notifications: notifications,
            groupLocalDeleter: { _, _, _, onDeleted in
                onDeleted()
                return true
            }
        )
        notifications.configure(appState: offlineState)
        offlineState.accountStore.accounts = [profileA, profileB]
        offlineState.activeAccountRef = profileA.label
        await #expect(throws: Error.self) {
            _ = try await offlineState.deleteGroupLocal(accountRef: profileA.label, groupIdHex: "group-1")
        }
        #expect(removedPending.withLock { $0 }.isEmpty)
        #expect(removedDelivered.withLock { $0 }.isEmpty)

        try await withTestClient { client in
            var shouldFailGroup2 = true
            var switchOnDelete: (@MainActor () -> Void)?
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                groupLocalDeleter: { _, _, id, onDeleted in
                    if id == "group-2", shouldFailGroup2 { throw DeleteFailure() }
                    onDeleted()
                    switchOnDelete?()
                    return true
                }
            )
            notifications.configure(appState: appState)
            appState.accountStore.accounts = [profileA, profileB]
            appState.activeAccountRef = profileA.label

            // Bulk delete of group-1 (succeeds) and group-2 (fails): only group-1 is cleared.
            let unfinished = await ChatListSelection.runInTurn(
                ["group-1", "group-2"],
                isCurrent: { appState.activeAccountRef == profileA.label }
            ) { groupIdHex in
                do {
                    _ = try await appState.deleteGroupLocal(accountRef: profileA.label, groupIdHex: groupIdHex)
                    return true
                } catch {
                    return false
                }
            }
            #expect(unfinished == ["group-2"])
            #expect(Set(removedPending.withLock { $0 }) == Set(["a-g1-pending"]))
            #expect(Set(removedDelivered.withLock { $0 }) == Set(["a-g1-pending", "a-g1-delivered"]))

            // Switching to profile B while profile A's group-2 delete is in flight still clears profile A's group-2 only.
            removedPending.withLock { $0.removeAll() }
            removedDelivered.withLock { $0.removeAll() }
            shouldFailGroup2 = false
            switchOnDelete = { appState.activeAccountRef = profileB.label }
            _ = try await appState.deleteGroupLocal(accountRef: profileA.label, groupIdHex: "group-2")
            #expect(Set(removedPending.withLock { $0 }) == Set(["a-g2-pending"]))
            #expect(Set(removedDelivered.withLock { $0 }) == Set(["a-g2-pending", "a-g2-delivered"]))
        }
    }

    @Test func queuedRemovalFromEarlierDeletionCannotDeleteDeliveredReplacementBatch() async throws {
        var now: TimeInterval = 10
        let pendingStore = Mutex<[String: UNNotificationRequest]>([:])
        let deliveredStore = Mutex<[String: UNNotificationRequest]>([:])
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let sweepReadDelivered = TestLatch()
        let resumeSweep = TestLatch()
        let pauseDeliveredRead = Mutex(false)

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                pendingStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            deliveredNotificationDescriptorsProvider: {
                let snapshot = deliveredStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
                let shouldPause = pauseDeliveredRead.withLock { armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }
                if shouldPause {
                    sweepReadDelivered.signal()
                    try? await resumeSweep.wait()
                }
                return snapshot
            },
            pendingNotificationRequestsRemover: { ids in
                removedPending.withLock { $0.append(contentsOf: ids) }
                pendingStore.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
                deliveredStore.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            notificationRequestScheduler: { request in
                // Simulate immediate delivery into Notification Center before any
                // queued older removal executes.
                deliveredStore.withLock { $0[request.identifier] = request }
            },
            notificationClock: { now }
        )

        // 1. Pre-deletion foreground batch is delivered into Notification Center.
        await notifications.present(update: Self.messageUpdate("msg-old", accountRef: "account-a", accountIdHex: "owner-a", groupIdHex: "group-a"))
        let oldBatchID = try #require(deliveredStore.withLock { Array($0.keys).first })
        #expect(oldBatchID.hasPrefix("foreground-chat:"))

        // 2. Deletion sweep snapshots the old delivered batch, then pauses before
        //    enqueuing removeDeliveredNotifications.
        pauseDeliveredRead.withLock { $0 = true }
        let sweepTask = Task { @MainActor in
            await notifications.removeNotifications(
                forGroupIdHex: "group-a",
                accountRef: "account-a",
                accountIdHex: "owner-a"
            )
        }
        try await sweepReadDelivered.wait()

        // 3. Before the queued removal executes, the chat is recreated and a fresh
        //    foreground batch is scheduled and ALREADY delivered.
        now = 20
        await notifications.present(update: Self.messageUpdate("msg-new", accountRef: "account-a", accountIdHex: "owner-a", groupIdHex: "group-a"))
        let allIDsAfterRecreation = deliveredStore.withLock { Set($0.keys) }
        let replacementBatchID = try #require(allIDsAfterRecreation.first { $0 != oldBatchID })
        #expect(replacementBatchID.hasPrefix("foreground-chat:"))
        #expect(replacementBatchID != oldBatchID)

        // 4. Resume the earlier sweep: the old batch is removed, while the delivered
        //    replacement survives because its cleanup-stamped identifier is distinct.
        resumeSweep.signal()
        await sweepTask.value

        #expect(removedDelivered.withLock { $0 }.contains(oldBatchID))
        #expect(!removedDelivered.withLock { $0 }.contains(replacementBatchID))
        #expect(!removedPending.withLock { $0 }.contains(replacementBatchID))
        #expect(deliveredStore.withLock { Set($0.keys) } == [replacementBatchID])

        // 5. A second deletion DOES remove the first-recreation batch, and a
        //    subsequent recreation gets yet another distinct identifier.
        await notifications.removeNotifications(
            forGroupIdHex: "group-a",
            accountRef: "account-a",
            accountIdHex: "owner-a"
        )
        #expect(deliveredStore.withLock { $0.isEmpty })

        now = 30
        await notifications.present(update: Self.messageUpdate("msg-third", accountRef: "account-a", accountIdHex: "owner-a", groupIdHex: "group-a"))
        let thirdBatchID = try #require(deliveredStore.withLock { Array($0.keys).first })
        #expect(thirdBatchID != oldBatchID)
        #expect(thirdBatchID != replacementBatchID)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func deleteGroupLocalEstablishesCleanupOwnershipBeforeMediaPurgeSoRecreatedChatSurvives() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Delete media purge test did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let chat = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Transient Chat",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex

            var now: TimeInterval = 10
            let pendingStore = Mutex<[String: UNNotificationRequest]>([:])
            let deliveredStore = Mutex<[String: UNNotificationRequest]>([:])
            let enteredMediaPurge = TestLatch()
            let releaseMediaPurge = TestLatch()

            let notifications = AppNotifications(
                pendingNotificationDescriptorsProvider: {
                    pendingStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
                },
                deliveredNotificationDescriptorsProvider: {
                    deliveredStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
                },
                pendingNotificationRequestsRemover: { ids in
                    pendingStore.withLock { store in
                        for id in ids { store.removeValue(forKey: id) }
                    }
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    deliveredStore.withLock { store in
                        for id in ids { store.removeValue(forKey: id) }
                    }
                },
                notificationRequestScheduler: { request in
                    pendingStore.withLock { $0[request.identifier] = request }
                    deliveredStore.withLock { $0[request.identifier] = request }
                },
                notificationClock: { now }
            )

            let appState = AppState.test(
                client: client,
                notifications: notifications,
                groupLocalDeleter: { client, accountRef, groupIdHex, onDeleted in
                    try await client.deleteGroupLocal(
                        accountRef: accountRef,
                        groupIdHex: groupIdHex,
                        onDeleted: onDeleted,
                        purgeDecryptedMedia: {
                            enteredMediaPurge.signal()
                            try? await releaseMediaPurge.wait()
                        }
                    )
                }
            )
            notifications.configure(appState: appState)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label

            // Schedule a pre-deletion notification and capture the pre-delete generation.
            let preDeleteGeneration = notifications.conversationCleanupGeneration(
                accountIdHex: account.accountIdHex,
                accountRef: account.label,
                groupIdHex: chat
            )
            await notifications.present(update: Self.messageUpdate(
                "msg-before-delete",
                accountRef: account.label,
                accountIdHex: account.accountIdHex,
                groupIdHex: chat
            ))
            let oldIdentifier = try #require(deliveredStore.withLock { Array($0.keys).first })

            // Start deletion; pause inside decrypted-media purge right after MDK commits.
            let deleteTask = Task { @MainActor in
                try await appState.deleteGroupLocal(accountRef: account.label, groupIdHex: chat)
            }
            try await enteredMediaPurge.wait()
            await notifications.drainNotificationCenterMutations()

            // Cleanup boundary was established BEFORE media purge: generation advanced
            // and the old pending foreground batch was already cancelled.
            let postDeleteGeneration = notifications.conversationCleanupGeneration(
                accountIdHex: account.accountIdHex,
                accountRef: account.label,
                groupIdHex: chat
            )
            #expect(postDeleteGeneration > preDeleteGeneration)
            #expect(pendingStore.withLock { $0[oldIdentifier] == nil })

            // While media purge is still paused:
            // 1. A stale pre-delete delivery carrying preDeleteGeneration is dropped.
            await notifications.present(
                update: Self.messageUpdate(
                    "msg-stale-in-flight",
                    accountRef: account.label,
                    accountIdHex: account.accountIdHex,
                    groupIdHex: chat
                ),
                expectedConversationCleanupGeneration: preDeleteGeneration
            )
            #expect(pendingStore.withLock { $0.isEmpty })

            // 2. A fresh notification for the recreated chat arrives during media purge.
            now = 25
            await notifications.present(update: Self.messageUpdate(
                "msg-after-recreate",
                accountRef: account.label,
                accountIdHex: account.accountIdHex,
                groupIdHex: chat
            ))
            let freshIdentifier = try #require(pendingStore.withLock { Array($0.keys).first })
            #expect(freshIdentifier != oldIdentifier)

            // Finish media purge and notification sweep: old delivered alert is withdrawn,
            // while the fresh recreated-chat alert survives intact.
            releaseMediaPurge.signal()
            let deleted = try await deleteTask.value
            #expect(deleted)
            #expect(deliveredStore.withLock { Set($0.keys) } == [freshIdentifier])
            #expect(pendingStore.withLock { Set($0.keys) } == [freshIdentifier])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func completedChatDeletionWhileNotificationActionIsInFlightSuppressesStaleFailureAlert() async throws {
        try await withTestClient { client in
            let scheduled = Mutex<[UNNotificationRequest]>([])
            let notifications = AppNotifications(
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: { [] },
                notificationRequestScheduler: { request in
                    scheduled.withLock { $0.append(request) }
                }
            )
            let appState = AppState.test(
                client: nil,
                notifications: notifications,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            notifications.configure(appState: appState)
            let route = LocalNotificationRoute(
                accountRef: "account-a",
                groupIdHex: "group-a",
                notificationKey: "notif-action",
                messageIdHex: "msg-1"
            )

            struct ActionFailure: Error {}
            let enteredAction = TestLatch()
            let releaseAction = TestLatch()
            defer { releaseAction.signal() }

            // Start a background action (no active scene reported), then complete chat
            // deletion while it is still running before it fails.
            let actionTask = Task { @MainActor in
                await appState.runNotificationAction(
                    route: route,
                    failureTitle: "Reply not sent",
                    backgroundTimeRemaining: { 30 },
                    makeBackgroundTask: { _, _ in
                        BackgroundRuntimeSuspensionTask(
                            name: "test",
                            onExpiration: {},
                            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) },
                            endBackgroundTask: { _ in }
                        )
                    }
                ) { _, _ in
                    enteredAction.signal()
                    try await releaseAction.wait()
                    throw ActionFailure()
                }
            }
            try await enteredAction.wait()

            await notifications.removeNotifications(
                forGroupIdHex: route.groupIdHex,
                accountRef: route.accountRef
            )
            releaseAction.signal()
            await actionTask.value

            #expect(scheduled.withLock { $0.isEmpty })
            #expect(appState.toastState.activeToast == nil)

            // Control: when the chat is NOT deleted during a failing action, the
            // failure notification is still posted normally.
            await appState.runNotificationAction(
                route: route,
                failureTitle: "Reply not sent",
                backgroundTimeRemaining: { 30 },
                makeBackgroundTask: { _, _ in
                    BackgroundRuntimeSuspensionTask(
                        name: "test",
                        onExpiration: {},
                        beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 2) },
                        endBackgroundTask: { _ in }
                    )
                }
            ) { _, _ in
                throw ActionFailure()
            }
            #expect(scheduled.withLock { $0.count } == 1)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func queuedActionsSuppressBackgroundFailureNotificationsWhenChatIsDeletedWhileWaiting() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Queued action cleanup background test did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let firstGroup = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "First Queue Chat",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex

            var fakeNow = ContinuousClock.now
            let scheduled = Mutex<[UNNotificationRequest]>([])
            let notifications = AppNotifications.test(
                requestAuthorizationHandler: { false },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {},
                notificationRequestScheduler: { request in
                    scheduled.withLock { $0.append(request) }
                },
                actionClock: { fakeNow },
                notificationPreviewModeProvider: { .generic }
            )

            let firstActionEntered = TestLatch()
            let releaseFirstAction = TestLatch()
            defer { releaseFirstAction.signal() }
            let factoryCalls = Mutex(0)

            let appState = AppState.test(
                client: nil,
                notifications: notifications,
                runtimeClientFactory: { _, _, _, _ in
                    let call = factoryCalls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if call == 1 {
                        firstActionEntered.signal()
                        try? await releaseFirstAction.wait()
                        return client
                    }
                    throw NotificationActionError.runtimeUnavailable
                },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            notifications.configure(appState: appState)
            appState.accountStore.accounts = [account]
            #expect(!appState.hasReportedActiveScene)

            let firstRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: firstGroup,
                notificationKey: "first-chat-key",
                messageIdHex: nil
            )
            let deletedRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: "group-deleted-while-queued",
                notificationKey: "deleted-chat-key",
                messageIdHex: "msg-deleted"
            )
            let survivingRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: "group-surviving-while-queued",
                notificationKey: "surviving-chat-key",
                messageIdHex: "msg-surviving"
            )

            // 1. Start and hold the first queued action before runtime lease returns.
            let firstTask = Task { @MainActor in
                await notifications.dispatchActionResponse(.reply(firstRoute, text: "first reply"))
            }
            try await firstActionEntered.wait()

            // Advance past the shared cold-launch batch cutoff so queued mark-read
            // actions also exercise the insufficient-budget failure exit.
            fakeNow = fakeNow.advanced(by: .seconds(35))

            // 2. Enqueue actions for a chat that will be deleted before the first
            //    action completes, plus matching control actions for an unaffected chat.
            let queuedOperations: [NotificationActionOperation] = [
                .rejectedReply(deletedRoute, text: "oversized reply"),
                .react(deletedRoute, accountIdHex: account.accountIdHex, messageIdHex: "msg-deleted", emoji: "🔥"),
                .markRead(deletedRoute, messageIdHex: "msg-deleted"),
                .rejectedReply(survivingRoute, text: "oversized reply"),
                .react(survivingRoute, accountIdHex: account.accountIdHex, messageIdHex: "msg-surviving", emoji: "🔥"),
                .markRead(survivingRoute, messageIdHex: "msg-surviving"),
            ]
            var queuedTasks: [Task<Void, Never>] = []
            for operation in queuedOperations {
                let entered = TestLatch()
                let task = Task { @MainActor in
                    entered.signal()
                    await notifications.dispatchActionResponse(operation)
                }
                try await entered.wait()
                queuedTasks.append(task)
            }

            // 3. Delete the second chat while its queued actions are still waiting.
            await notifications.removeNotifications(
                forGroupIdHex: deletedRoute.groupIdHex,
                accountRef: deletedRoute.accountRef,
                accountIdHex: account.accountIdHex
            )

            // 4. Release the first action and drain the queue.
            releaseFirstAction.signal()
            await firstTask.value
            for task in queuedTasks {
                await task.value
            }

            let posted = scheduled.withLock { $0 }
            let deletedFailureIdentifier = "action-failure:\(deletedRoute.notificationKey)"
            let survivingFailureIdentifier = "action-failure:\(survivingRoute.notificationKey)"
            #expect(!posted.contains(where: { $0.identifier == deletedFailureIdentifier }))
            #expect(appState.toastState.activeToast == nil)

            let survivingTitles = posted
                .filter { $0.identifier == survivingFailureIdentifier }
                .map(\.content.title)
            #expect(survivingTitles == [
                ConversationSendRecovery.notice(for: .text, restored: true).title,
                L10n.string("Couldn't react"),
                L10n.string("Couldn't mark as read"),
            ])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func queuedActionsSuppressForegroundToastsWhenChatIsDeletedWhileWaiting() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Queued action cleanup foreground test did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let firstGroup = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Foreground Queue Chat",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex

            let scheduled = Mutex<[UNNotificationRequest]>([])
            let notifications = AppNotifications.test(
                requestAuthorizationHandler: { false },
                authorizationStatusProvider: { .authorized },
                remoteNotificationRegistrar: {},
                notificationRequestScheduler: { request in
                    scheduled.withLock { $0.append(request) }
                },
                notificationPreviewModeProvider: { .generic }
            )

            let firstActionEntered = TestLatch()
            let releaseFirstAction = TestLatch()
            defer { releaseFirstAction.signal() }
            let factoryCalls = Mutex(0)

            let appState = AppState.test(
                client: nil,
                notifications: notifications,
                runtimeClientFactory: { _, _, _, _ in
                    let call = factoryCalls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if call == 1 {
                        firstActionEntered.signal()
                        try? await releaseFirstAction.wait()
                        return client
                    }
                    throw NotificationActionError.runtimeUnavailable
                },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            notifications.configure(appState: appState)
            appState.accountStore.accounts = [account]
            appState.setAppSceneActive(true)
            #expect(appState.hasReportedActiveScene)

            let firstRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: firstGroup,
                notificationKey: "fg-first-key",
                messageIdHex: nil
            )
            let deletedRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: "fg-group-deleted",
                notificationKey: "fg-deleted-key",
                messageIdHex: "fg-msg-deleted"
            )
            let survivingRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: "fg-group-surviving",
                notificationKey: "fg-surviving-key",
                messageIdHex: "fg-msg-surviving"
            )

            let firstTask = Task { @MainActor in
                await notifications.dispatchActionResponse(.reply(firstRoute, text: "first reply"))
            }
            try await firstActionEntered.wait()

            let queuedForDeleted: [NotificationActionOperation] = [
                .rejectedReply(deletedRoute, text: "oversized reply"),
                .react(deletedRoute, accountIdHex: account.accountIdHex, messageIdHex: "fg-msg-deleted", emoji: "🔥"),
                .markRead(deletedRoute, messageIdHex: "fg-msg-deleted"),
            ]
            var queuedTasks: [Task<Void, Never>] = []
            for operation in queuedForDeleted {
                let entered = TestLatch()
                let task = Task { @MainActor in
                    entered.signal()
                    await notifications.dispatchActionResponse(operation)
                }
                try await entered.wait()
                queuedTasks.append(task)
            }

            await notifications.removeNotifications(
                forGroupIdHex: deletedRoute.groupIdHex,
                accountRef: deletedRoute.accountRef,
                accountIdHex: account.accountIdHex
            )

            releaseFirstAction.signal()
            await firstTask.value
            for task in queuedTasks {
                await task.value
            }

            #expect(appState.toastState.activeToast == nil)
            #expect(scheduled.withLock { $0.isEmpty })

            // Control: an unaffected chat still surfaces its foreground failure toast.
            await notifications.dispatchActionResponse(.rejectedReply(survivingRoute, text: "oversized reply"))
            #expect(appState.toastState.activeToast?.title == ConversationSendRecovery.notice(for: .text, restored: true).title)
        }
    }

    @Test func bufferedPreConfigureActionsSuppressFailureWhenChatIsDeletedBeforeFlush() async {
        let scheduled = Mutex<[UNNotificationRequest]>([])
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {},
            notificationRequestScheduler: { request in
                scheduled.withLock { $0.append(request) }
            },
            notificationPreviewModeProvider: { .generic }
        )

        let deletedRoute = LocalNotificationRoute(
            accountRef: "account-a",
            groupIdHex: "group-buffered-deleted",
            notificationKey: "buffered-deleted-key",
            messageIdHex: "msg-1"
        )
        let survivingRoute = LocalNotificationRoute(
            accountRef: "account-a",
            groupIdHex: "group-buffered-surviving",
            notificationKey: "buffered-surviving-key",
            messageIdHex: "msg-2"
        )

        // Buffer actions before `configure(appState:)`.
        await notifications.dispatchActionResponse(.rejectedReply(deletedRoute, text: "oversized"))
        await notifications.dispatchActionResponse(
            .react(deletedRoute, accountIdHex: "owner-a", messageIdHex: "msg-1", emoji: "🔥")
        )

        // Delete the conversation before `configure(appState:)` flushes them.
        await notifications.removeNotifications(
            forGroupIdHex: deletedRoute.groupIdHex,
            accountRef: deletedRoute.accountRef,
            accountIdHex: "owner-a"
        )

        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)

        // Enqueue and await one control action to guarantee the flushed queue has drained.
        await notifications.dispatchActionResponse(.rejectedReply(survivingRoute, text: "oversized"))

        let posted = scheduled.withLock { $0 }
        #expect(posted.map(\.identifier) == ["action-failure:\(survivingRoute.notificationKey)"])
    }

    @Test func testHelperIsolatesFromSystemNotificationCenter() async throws {
        let notifications = AppNotifications.test()
        notifications.installDelegate()
        #expect(UNUserNotificationCenter.current().delegate !== notifications)
        #expect(await notifications.authorizationStatus() == .notDetermined)
        #expect(try await notifications.requestAuthorization() == false)

        await notifications.present(update: Self.messageUpdate("msg-isolated"))
        await notifications.reconcileDeliveredNotificationsAfterRead(
            accountRef: "account-a",
            groupIdHex: "group-a",
            readMessageIdHexes: ["msg-isolated"],
            conversationStillHasUnread: false
        )
        notifications.removeAllNotifications()
        await notifications.drainNotificationCenterMutations()
        await notifications.setApplicationBadgeCount(1)
    }

    private static func messageUpdate(
        _ messageIdHex: String,
        accountRef: String = "account-a",
        accountIdHex: String = "owner",
        groupIdHex: String = "group-a"
    ) -> NotificationUpdateFfi {
        NotificationUpdateFfi(notificationKey: messageIdHex, conversationKey: "chat", trigger: .newMessage,
            accountRef: accountRef, accountIdHex: accountIdHex, groupIdHex: groupIdHex, groupName: "Group", isDm: false,
            isMention: false, messageIdHex: messageIdHex,
            sender: NotificationUserFfi(accountIdHex: "sender", displayName: "Alice", pictureUrl: nil),
            receiver: NotificationUserFfi(accountIdHex: accountIdHex, displayName: "Me", pictureUrl: nil),
            previewText: "Hi", reactionEmoji: nil, reactedToPreview: nil, timestampMs: 1, isFromSelf: false)
    }

    private static func deliveredDescriptors() -> [DeliveredNotificationDescriptor] {
        [
            descriptor(identifier: "request-1", messageIdHex: "message-1"),
            descriptor(identifier: "request-2", messageIdHex: "message-2"),
            descriptor(identifier: "other-group", groupIdHex: "group-b", messageIdHex: "message-3"),
            descriptor(identifier: "other-account", accountRef: "account-b", messageIdHex: "message-4"),
            descriptor(identifier: "action-failure", messageIdHex: "message-2", isActionFailure: true),
            DeliveredNotificationDescriptor(
                identifier: "group-invite",
                route: LocalNotificationRoute(
                    accountRef: "account-a",
                    groupIdHex: "group-a",
                    notificationKey: "invite",
                    messageIdHex: nil
                ),
                isMessageNotification: false,
                isActionFailure: false
            ),
        ]
    }

    private static func descriptor(
        identifier: String,
        accountRef: String = "account-a",
        groupIdHex: String = "group-a",
        messageIdHex: String,
        isActionFailure: Bool = false,
        accountIdHex: String? = nil
    ) -> DeliveredNotificationDescriptor {
        DeliveredNotificationDescriptor(
            identifier: identifier,
            route: LocalNotificationRoute(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                notificationKey: "notification-\(identifier)",
                messageIdHex: messageIdHex
            ),
            isMessageNotification: true,
            isActionFailure: isActionFailure,
            accountIdHex: accountIdHex
        )
    }
}
