import Foundation
import MarmotKit
import Testing
import UserNotifications
@testable import whitenoise_ios

@Suite(.serialized)
@MainActor
struct UnlinkedNotificationSweeperTests {
    @Test func policyMatchesOnlyTargetAccountAndDeduplicates() {
        let unlinkedId = hex("aa")
        let healthyId = hex("bb")
        let notifications = [
            DeliveredNotificationDescriptor(
                identifier: "unlinked-msg",
                route: Self.route(accountRef: "alice", groupIdHex: hex("10"), key: "k1"),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: unlinkedId
            ),
            DeliveredNotificationDescriptor(
                identifier: "unlinked-msg",
                route: Self.route(accountRef: "alice", groupIdHex: hex("10"), key: "k1"),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: unlinkedId
            ),
            DeliveredNotificationDescriptor(
                identifier: "unlinked-legacy-ref",
                route: Self.route(accountRef: "alice", groupIdHex: hex("11"), key: "k2"),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: nil
            ),
            DeliveredNotificationDescriptor(
                identifier: "reused-label-healthy",
                route: Self.route(accountRef: "alice", groupIdHex: hex("12"), key: "k3"),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: healthyId
            ),
            DeliveredNotificationDescriptor(
                identifier: "healthy-msg",
                route: Self.route(accountRef: "bob", groupIdHex: hex("20"), key: "k4"),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: healthyId
            ),
            DeliveredNotificationDescriptor(
                identifier: "generic-fallback",
                route: nil,
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: nil,
                accountRef: nil
            ),
        ]

        let removed = AccountNotificationCleanupPolicy.identifiersToRemove(
            from: notifications,
            matchingAccountIdHexes: [unlinkedId],
            accountRefs: ["alice"],
            includingIdentifiers: ["unlinked-msg", "explicit-extra"]
        )

        #expect(removed == ["unlinked-msg", "unlinked-legacy-ref", "explicit-extra"])
    }

    @Test func foregroundBatchCancelRemovesOnlyUnlinkedAccount() {
        let unlinkedId = hex("aa")
        let healthyId = hex("bb")
        let groupA = hex("10")
        let groupB = hex("20")
        var batch = ForegroundNotificationBatch()

        let unlinkedPresentation = LocalNotificationPresentation(
            identifier: "msg-a",
            threadIdentifier: "thread-a",
            title: "Alice",
            body: "Secret",
            route: Self.route(accountRef: "alice", groupIdHex: groupA, key: "ka"),
            timestamp: Date(timeIntervalSince1970: 100),
            userInfo: [
                LocalNotificationProjection.accountIdHexKey: unlinkedId,
                LocalNotificationProjection.accountRefKey: "alice",
            ],
            categoryIdentifier: NotificationActionCategory.message
        )
        let healthyPresentation = LocalNotificationPresentation(
            identifier: "msg-b",
            threadIdentifier: "thread-b",
            title: "Bob",
            body: "Hello",
            route: Self.route(accountRef: "bob", groupIdHex: groupB, key: "kb"),
            timestamp: Date(timeIntervalSince1970: 100),
            userInfo: [
                LocalNotificationProjection.accountIdHexKey: healthyId,
                LocalNotificationProjection.accountRefKey: "bob",
            ],
            categoryIdentifier: NotificationActionCategory.message
        )

        _ = batch.schedule(unlinkedPresentation, now: 100, previewMode: .senderAndMessage)
        _ = batch.schedule(healthyPresentation, now: 100, previewMode: .senderAndMessage)

        let cancelled = batch.cancel(accountIdHexes: [unlinkedId], accountRefs: ["alice"])
        #expect(cancelled == [ForegroundNotificationBatch.identifier(account: "alice", group: groupA)])
        let remaining = batch.cancel(account: "bob")
        #expect(remaining == [ForegroundNotificationBatch.identifier(account: "bob", group: groupB)])
    }

    @Test func markAccountUnlinkedSweepsOnceAndSkipsSubsequentRefreshes() async {
        let unlinkedId = hex("aa")
        let healthyId = hex("bb")
        let removedPending = RemovedIdentifiersRecorder()
        let removedDelivered = RemovedIdentifiersRecorder()
        var pendingQueryCount = 0
        var deliveredQueryCount = 0

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                pendingQueryCount += 1
                return [
                    DeliveredNotificationDescriptor(
                        identifier: "pending-unlinked",
                        route: Self.route(accountRef: "alice", groupIdHex: hex("10"), key: "kp"),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: unlinkedId
                    ),
                ]
            },
            deliveredNotificationDescriptorsProvider: {
                deliveredQueryCount += 1
                return [
                    DeliveredNotificationDescriptor(
                        identifier: "delivered-unlinked",
                        route: Self.route(accountRef: "alice", groupIdHex: hex("10"), key: "kd1"),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: unlinkedId
                    ),
                    DeliveredNotificationDescriptor(
                        identifier: "delivered-healthy",
                        route: Self.route(accountRef: "bob", groupIdHex: hex("20"), key: "kd2"),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: healthyId
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { ids in removedPending.record(ids) },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.record(ids) }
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
        #expect(Set(removedPending.all()) == ["pending-unlinked", "delivered-unlinked"])
        #expect(Set(removedDelivered.all()) == ["pending-unlinked", "delivered-unlinked"])
        #expect(appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "alice"))
        #expect(!appState.isAccountUnlinked(accountIdHex: healthyId, accountRef: "bob"))

        // Erasure clears unlinked marks.
        appState.resetInMemoryStateForErasure()
        #expect(!appState.isAccountUnlinked(accountIdHex: unlinkedId, accountRef: "alice"))
    }

    @Test func presentSkipsAlreadyUnlinkedAndWithdrawsRequestWhenUnlinkedMidAdd() async {
        let unlinkedId = hex("aa")
        let addPaused = AsyncTestCheckpoint()
        let removedPending = RemovedIdentifiersRecorder()
        let removedDelivered = RemovedIdentifiersRecorder()
        var addedIdentifiers: [String] = []

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { ids in removedPending.record(ids) },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.record(ids) },
            notificationRequestScheduler: { request in
                addedIdentifiers.append(request.identifier)
                await addPaused.pause()
            }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        let update = Self.makeUpdate(
            accountRef: "alice",
            accountIdHex: unlinkedId,
            groupIdHex: hex("10"),
            messageIdHex: hex("01")
        )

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
        #expect(removedPending.all().contains(postedId))
        #expect(removedDelivered.all().contains(postedId))

        // Once marked unlinked, subsequent present calls do not schedule a request at all.
        let secondUpdate = Self.makeUpdate(
            accountRef: "alice",
            accountIdHex: unlinkedId,
            groupIdHex: hex("10"),
            messageIdHex: hex("02")
        )
        await notifications.present(update: secondUpdate)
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

    private static func route(
        accountRef: String,
        groupIdHex: String,
        key: String
    ) -> LocalNotificationRoute {
        LocalNotificationRoute(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            notificationKey: key,
            messageIdHex: nil
        )
    }

    private static func makeUpdate(
        accountRef: String,
        accountIdHex: String,
        groupIdHex: String,
        messageIdHex: String
    ) -> NotificationUpdateFfi {
        NotificationUpdateFfi(
            notificationKey: messageIdHex,
            conversationKey: "conv-\(groupIdHex)",
            trigger: .newMessage,
            accountRef: accountRef,
            accountIdHex: accountIdHex,
            groupIdHex: groupIdHex,
            groupName: nil,
            isDm: true,
            isMention: false,
            messageIdHex: messageIdHex,
            sender: NotificationUserFfi(
                accountIdHex: hex("22"),
                displayName: "Sender",
                pictureUrl: nil
            ),
            receiver: NotificationUserFfi(
                accountIdHex: accountIdHex,
                displayName: "Me",
                pictureUrl: nil
            ),
            previewText: "Secret",
            reactionEmoji: nil,
            reactedToPreview: nil,
            timestampMs: 1_000,
            isFromSelf: false
        )
    }
}

private final class RemovedIdentifiersRecorder: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var items: [String] = []

    nonisolated func record(_ identifiers: [String]) {
        lock.lock()
        items.append(contentsOf: identifiers)
        lock.unlock()
    }

    nonisolated func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
