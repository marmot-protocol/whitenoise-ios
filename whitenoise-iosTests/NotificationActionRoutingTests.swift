import Foundation
import Testing
import UIKit
import UserNotifications
import MarmotKit
import Synchronization
@testable import whitenoise_ios

@MainActor
struct NotificationActionRoutingTests {
    private let route = LocalNotificationRoute(
        accountRef: "account-a",
        groupIdHex: "group-a",
        notificationKey: "notif-a",
        messageIdHex: "message-a"
    )

    private let routeWithoutMessageId = LocalNotificationRoute(
        accountRef: "account-a",
        groupIdHex: "group-a",
        notificationKey: "notif-a",
        messageIdHex: nil
    )

    @Test func defaultTapRoutesToOpenChat() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userText: nil,
            route: route
        )
        #expect(operation == .openChat(route))
    }

    @Test func replyActionCarriesTrimmedText() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: "  hello there \n",
            route: route
        )
        #expect(operation == .reply(route, text: "hello there"))
    }

    @Test func replyActionWithWhitespaceOnlyTextIsDropped() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: "  \n\t ",
            route: route
        )
        #expect(operation == nil)
    }

    @Test func replyActionWithNilTextIsDropped() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: nil,
            route: route
        )
        #expect(operation == nil)
    }

    @Test func replyOverProtocolMaxLengthIsRejectedInsteadOfShortened() {
        let oversized = String(repeating: "x", count: ContentSanitizer.maxMessageLength + 1)
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: oversized,
            route: route
        )
        #expect(operation == .rejectedReply(route, text: oversized))
    }

    @Test func replyAtProtocolMaxLengthIsSentWhole() {
        let exact = String(repeating: "x", count: ContentSanitizer.maxMessageLength)
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: exact,
            route: route
        )
        #expect(operation == .reply(route, text: exact))
    }

    /// #1276/#1288: an over-limit reply sends nothing and starts no runtime,
    /// and is reported with the composer's over-limit text notice.
    @Test func rejectedReplyIsReportedAsTooLongWithoutStartingARuntime() async throws {
        var scheduled: [UNNotificationRequest] = []
        let runtimeRequests = Mutex(0)
        let appState = AppState.test(
            notifications: AppNotifications.test(notificationRequestScheduler: { scheduled.append($0) }),
            runtimeClientFactory: { _, _, _, _ in
                runtimeRequests.withLock { $0 += 1 }
                throw NotificationActionError.runtimeUnavailable
            }
        )

        await appState.performNotificationAction(.rejectedReply(route, text: "too long"))

        let request = try #require(scheduled.first)
        #expect(scheduled.count == 1)
        let composerNotice = ConversationSendRecovery.notice(for: .text, restored: true)
        #expect(request.content.title == composerNotice.title)
        #expect(request.content.body == composerNotice.message)
        #expect(runtimeRequests.withLock { $0 } == 0)
    }

    @Test func markReadActionTargetsTheNotifiedMessage() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.markReadActionIdentifier,
            userText: nil,
            route: route
        )
        #expect(operation == .markRead(route, messageIdHex: "message-a"))
    }

    @Test func markReadWithoutMessageIdIsDropped() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.markReadActionIdentifier,
            userText: nil,
            route: routeWithoutMessageId
        )
        #expect(operation == nil)
    }

    @Test func dismissAndUnknownActionsAreDropped() {
        #expect(NotificationActionRouting.operation(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userText: nil,
            route: route
        ) == nil)
        #expect(NotificationActionRouting.operation(
            actionIdentifier: "some-unknown-action",
            userText: "hello",
            route: route
        ) == nil)
    }

    @Test func reactActionCarriesBoundAccountMessageAndEmoji() {
        let operation = NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.reactActionIdentifier,
            userText: nil,
            route: route,
            accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
            reactionEmoji: "🔥"
        )
        #expect(operation == .react(
            route,
            accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
            messageIdHex: "message-a",
            emoji: "🔥"
        ))
    }

    @Test func reactActionDropsMissingTargetOrUnsupportedCustomShortcode() {
        #expect(NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.reactActionIdentifier,
            userText: nil,
            route: routeWithoutMessageId,
            reactionEmoji: "🔥"
        ) == nil)
        #expect(NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.reactActionIdentifier,
            userText: nil,
            route: route,
            reactionEmoji: nil
        ) == nil)
        #expect(NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.reactActionIdentifier,
            userText: nil,
            route: route,
            reactionEmoji: ":partyparrot:"
        ) == nil)
    }

    @Test func quickReactionStoreSkipsCustomShortcodesAndMatchesVariationSelectors() throws {
        let suite = try #require(UserDefaults(suiteName: "NotificationQuickReactionTests.\(UUID())"))
        #expect(NotificationQuickReactionStore.storedEmoji(defaults: suite) == nil)
        #expect(NotificationQuickReactionStore.eligibleEmoji(from: [":custom:", "  ", "🤘", "🔥"]) == "🤘")
        #expect(NotificationQuickReactionStore.eligibleEmoji(from: [":only_custom:"]) == NotificationQuickReactionStore.defaultEmoji)
        #expect(NotificationQuickReactionStore.sameEmoji("❤️", "❤"))
        #expect(!NotificationQuickReactionStore.sameEmoji("❤️", "🔥"))

        #expect(NotificationQuickReactionStore.setEmoji(from: [":custom:", "🚀", "🔥"], defaults: suite))
        #expect(!NotificationQuickReactionStore.setEmoji(from: [":custom:", "🚀", "🔥"], defaults: suite))
        #expect(NotificationQuickReactionStore.storedEmoji(defaults: suite) == "🚀")
        #expect(NotificationQuickReactionStore.emoji(defaults: suite) == "🚀")
        #expect(NotificationQuickReactionStore.setEmoji(from: ["🔥"], defaults: suite))
        #expect(NotificationQuickReactionStore.emoji(defaults: suite) == "🔥")
        #expect(NotificationQuickReactionStore.registeredEmojis(defaults: suite) == [
            "🔥",
            "🚀",
            NotificationQuickReactionStore.defaultEmoji,
        ])
    }

    @Test func chatAndMessageEligibilityRejectsUnrecoverableExpiredInvalidatedBlockedAndNonChatRows() {
        var row = chatListRow(groupIdHex: hex("aa"), title: "Team")
        #expect(NotificationReactionEligibility.isChatEligible(row))

        row.lifecycleState = .unrecoverable
        #expect(!NotificationReactionEligibility.isChatEligible(row))
        row.lifecycleState = .disbanded
        #expect(!NotificationReactionEligibility.isChatEligible(row))
        row.lifecycleState = .reinitialized
        #expect(!NotificationReactionEligibility.isChatEligible(row))
        let pendingRow = chatListRow(groupIdHex: hex("aa"), pendingConfirmation: true, title: "Team")
        #expect(!NotificationReactionEligibility.isChatEligible(pendingRow))

        let eligible = timelineRecord(messageIdHex: hex("10"), sender: hex("22"), timelineAt: 100)
        #expect(NotificationReactionEligibility.isMessageEligible(eligible, nowSeconds: 200, blockedSenders: []))
        #expect(!NotificationReactionEligibility.isMessageEligible(
            eligible,
            nowSeconds: 200,
            blockedSenders: [hex("22").lowercased()]
        ))

        var expired = eligible
        expired.retentionExpiresAt = 200
        #expect(!NotificationReactionEligibility.isMessageEligible(expired, nowSeconds: 200, blockedSenders: []))

        let invalidated = timelineRecord(
            messageIdHex: hex("11"),
            timelineAt: 100,
            invalidationStatus: "invalidated"
        )
        #expect(!NotificationReactionEligibility.isMessageEligible(invalidated, nowSeconds: 200, blockedSenders: []))

        for nonReactableKind in [
            MessageSemantics.kindReaction,
            MessageSemantics.kindGroupSystem,
            MessageSemantics.kindDelete,
            MessageSemantics.kindEdit,
            MessageSemantics.kindAgentOperation,
        ] {
            let record = timelineRecord(messageIdHex: hex("12"), kind: nonReactableKind, timelineAt: 100)
            #expect(!NotificationReactionEligibility.isMessageEligible(record, nowSeconds: 200, blockedSenders: []))
        }
    }

    @Test func accountEligibilityRejectsUnlinkedAndSignedOutSummaries() {
        let active = AccountSummaryFfi(
            label: "a", accountIdHex: "11", localSigning: true, externalSigning: false,
            signedOut: false, running: true, unlinked: false
        )
        let unlinked = AccountSummaryFfi(
            label: "a", accountIdHex: "11", localSigning: true, externalSigning: false,
            signedOut: false, running: false, unlinked: true
        )
        let signedOut = AccountSummaryFfi(
            label: "a", accountIdHex: "11", localSigning: true, externalSigning: false,
            signedOut: true, running: false, unlinked: false
        )
        #expect(NotificationReactionEligibility.isAccountEligible(active))
        #expect(!NotificationReactionEligibility.isAccountEligible(unlinked))
        #expect(!NotificationReactionEligibility.isAccountEligible(signedOut))
    }

    @Test func reactRefusesPreviewRestrictedPolicyWithoutStartingRuntime() async throws {
        var scheduled: [UNNotificationRequest] = []
        let runtimeRequests = Mutex(0)
        let appState = AppState.test(
            notifications: AppNotifications(notificationRequestScheduler: { scheduled.append($0) }),
            runtimeClientFactory: { _, _, _, _ in
                runtimeRequests.withLock { $0 += 1 }
                throw NotificationActionError.runtimeUnavailable
            }
        )

        await appState.performNotificationAction(
            .react(route, accountIdHex: nil, messageIdHex: "message-a", emoji: "🔥"),
            notificationPreviewMode: { .generic }
        )

        let request = try #require(scheduled.first)
        #expect(scheduled.count == 1)
        #expect(request.content.title == L10n.string("Couldn't react"))
        #expect(request.content.body == L10n.string("Open the chat to react."))
        #expect(runtimeRequests.withLock { $0 } == 0)
    }

    @Test func reactSuppressesSilentlyForUnlinkedAccountWithoutStartingRuntime() async throws {
        var scheduled: [UNNotificationRequest] = []
        let runtimeRequests = Mutex(0)
        let accountIdHex = "1111111111111111111111111111111111111111111111111111111111111111"
        let appState = AppState.test(
            notifications: AppNotifications.test(notificationRequestScheduler: { scheduled.append($0) }),
            runtimeClientFactory: { _, _, _, _ in
                runtimeRequests.withLock { $0 += 1 }
                throw NotificationActionError.runtimeUnavailable
            }
        )
        if let sweep = appState.markAccountUnlinkedAndSweepNotifications(
            accountIdHex: accountIdHex,
            accountRef: route.accountRef
        ) {
            await sweep.value
        }

        await appState.performNotificationAction(
            .react(route, accountIdHex: accountIdHex, messageIdHex: "message-a", emoji: "🔥"),
            notificationPreviewMode: { .senderAndMessage }
        )

        #expect(scheduled.isEmpty)
        #expect(runtimeRequests.withLock { $0 } == 0)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func reactPublishesOnceIdempotentlyAndRejectsDeletedOrMismatchedAccountTargets() async throws {
        try await withTestClient { client in
            var scheduledFailures: [UNNotificationRequest] = []
            let removedDelivered = Mutex<[String]>([])
            let notifications = AppNotifications.test(
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                },
                notificationRequestScheduler: { scheduledFailures.append($0) }
            )
            let defaults = try #require(UserDefaults(suiteName: "NotificationReactBindingTests.\(UUID())"))
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountDefaults: defaults,
                erasureDefaults: defaults,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            let watchdog = MarmotFixtureWatchdog.start("Notification reaction did not complete", breaking: client)
            defer { watchdog.cancel() }

            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            appState.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "React Test",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let sent = try await client.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Hello notification"
            )
            let targetMessageId = try #require(sent.messageIds.first)
            let messageRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                notificationKey: "notif-react-1",
                messageIdHex: targetMessageId
            )

            // 1. First reaction succeeds and removes delivered notification.
            await appState.performNotificationAction(
                .react(messageRoute, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🔥"),
                notificationPreviewMode: { .senderAndMessage }
            )
            await notifications.drainNotificationCenterMutations()
            let reactionsAfterFirst = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(reactionsAfterFirst.count == 1)
            #expect(reactionsAfterFirst.first?.emoji == "🔥")
            #expect(removedDelivered.withLock { $0.contains("notif-react-1") })
            #expect(scheduledFailures.isEmpty)

            // 2. Repeating the same reaction (e.g. after cold launch) is idempotent.
            await appState.performNotificationAction(
                .react(messageRoute, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🔥"),
                notificationPreviewMode: { .senderAndMessage }
            )
            let reactionsAfterRepeat = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(reactionsAfterRepeat.count == 1)
            #expect(scheduledFailures.isEmpty)

            // 3. Account identity mismatch suppresses silently without reacting or posting a failure alert.
            await appState.performNotificationAction(
                .react(
                    messageRoute,
                    accountIdHex: String(repeating: "f", count: 64),
                    messageIdHex: targetMessageId,
                    emoji: "🚀"
                ),
                notificationPreviewMode: { .senderAndMessage }
            )
            let reactionsAfterMismatch = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(reactionsAfterMismatch.count == 1)
            #expect(scheduledFailures.isEmpty)

            // 4. Deleted target message is rejected and offers safe recovery notice.
            _ = try await client.deleteMessage(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                targetMessageId: targetMessageId
            )
            await appState.performNotificationAction(
                .react(messageRoute, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🚀"),
                notificationPreviewMode: { .senderAndMessage }
            )
            let reactionsAfterDelete = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(!reactionsAfterDelete.contains { $0.emoji == "🚀" })
            #expect(scheduledFailures.count == 1)
            #expect(scheduledFailures.first?.content.title == L10n.string("Couldn't react"))
        }
    }

    @Test func keepReplyIgnoresReactAndMarkReadAndHonorsBlockedAccountWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let draftFile = directory.appendingPathComponent("drafts.json")
        let runtimeRequests = Mutex(0)
        var scheduledFailures: [UNNotificationRequest] = []
        let defaultsSuite = "NotificationKeepReplyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let notifications = AppNotifications.test(notificationRequestScheduler: { scheduledFailures.append($0) })
        let appState = AppState.test(
            notifications: notifications,
            conversationDraftStore: ConversationDraftStore(legacyFileURL: draftFile),
            accountDefaults: defaults,
            erasureDefaults: defaults,
            runtimeClientFactory: { _, _, _, _ in
                runtimeRequests.withLock { $0 += 1 }
                throw NotificationActionError.runtimeUnavailable
            }
        )

        let reactOperation = NotificationActionOperation.react(
            route,
            accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
            messageIdHex: "message-a",
            emoji: "🔥"
        )
        #expect(appState.keepReply(of: reactOperation) == nil)
        #expect(appState.keepReply(of: .markRead(route, messageIdHex: "message-a")) == nil)
        #expect(appState.keepReply(of: .openChat(route)) == nil)

        let keptReply = try #require(appState.keepReply(of: .reply(route, text: "kept reply")))
        #expect(keptReply.text == "kept reply")
        await appState.conversationDraftStore.endReply(keptReply)

        let oversized = String(repeating: "a", count: ContentSanitizer.maxMessageLength + 1)
        let keptRejected = try #require(appState.keepReply(of: .rejectedReply(route, text: oversized)))
        #expect(keptRejected.text == oversized)
        await appState.conversationDraftStore.endReply(keptRejected)

        // While account work is blocked (e.g. during erasure), neither reply preservation nor
        // reaction execution runs or opens a runtime.
        appState.erasureState.begin()
        #expect(appState.keepReply(of: .reply(route, text: "blocked")) == nil)
        #expect(appState.keepReply(of: .rejectedReply(route, text: oversized)) == nil)
        await appState.performNotificationAction(
            reactOperation,
            notificationPreviewMode: { .senderAndMessage }
        )
        #expect(runtimeRequests.withLock { $0 } == 0)
        #expect(scheduledFailures.isEmpty)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .closesTestRuntimes)
    func reactReplyAndMarkReadCoexistWithReplyPreservation() async throws {
        let seedClient = try TestRuntimeScope.own(MarmotClient.testClient(), ownsRoot: true, retainingClient: false)
        let rootPath = seedClient.rootPath
        let relayUrls = seedClient.relayUrls
        let seedState = AppState.test(
            client: seedClient,
            notifications: AppNotifications.test(
                requestAuthorizationHandler: { false },
                authorizationStatusProvider: { .denied },
                remoteNotificationRegistrar: {}
            ),
            accountDefaults: IsolatedAccountDefaults.make()
        )
        seedState.setAppSceneActive(true)
        await seedState.bootstrap()
        let account = try await seedState.createIdentity()
        let groupIdHex = try await seedClient.createGroupWithOptionsDetailed(
            accountRef: account.label,
            name: "Combined Actions",
            memberRefs: [],
            options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
        ).requireCreated().groupIdHex
        let liveMessageId = try #require(
            try await seedClient.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Original message"
            ).messageIds.first
        )
        let deletedMessageId = try #require(
            try await seedClient.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Will be deleted"
            ).messageIds.first
        )
        _ = try await seedClient.deleteMessage(
            accountRef: account.label,
            groupIdHex: groupIdHex,
            targetMessageId: deletedMessageId
        )
        await seedState.startRuntimeSuspension().value

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let draftFile = directory.appendingPathComponent("drafts.json")
        var scheduledFailureTitles: [String] = []
        let notifications = AppNotifications.test(
            requestAuthorizationHandler: { false },
            authorizationStatusProvider: { .authorized },
            remoteNotificationRegistrar: {},
            notificationRequestScheduler: { request in
                scheduledFailureTitles.append(request.content.title)
            }
        )
        let coldAppState = AppState.test(
            client: nil,
            notifications: notifications,
            conversationDraftStore: ConversationDraftStore(legacyFileURL: draftFile),
            accountDefaults: IsolatedAccountDefaults.make(),
            runtimeClientFactory: { _, _, cursorPersistence, telemetryConfig in
                try TestRuntimeScope.own(
                    MarmotClient(
                        rootPath: rootPath,
                        relayUrls: relayUrls,
                        cursorPersistence: cursorPersistence,
                        telemetryConfig: telemetryConfig
                    ),
                    ownsRoot: false,
                    retainingClient: false
                )
            }
        )
        notifications.configure(appState: coldAppState)
        #expect(!coldAppState.sceneHasReportedPhase)

        let liveRoute = LocalNotificationRoute(
            accountRef: account.label,
            groupIdHex: groupIdHex,
            notificationKey: "notif-combined-live",
            messageIdHex: liveMessageId
        )
        let deletedRoute = LocalNotificationRoute(
            accountRef: account.label,
            groupIdHex: groupIdHex,
            notificationKey: "notif-combined-deleted",
            messageIdHex: deletedMessageId
        )

        // 1. A normal reply succeeds on a cold launch and forgets its temporary reply file.
        await notifications.dispatchActionResponse(.reply(liveRoute, text: "sent reply"))
        #expect(scheduledFailureTitles.isEmpty)

        // 2. An oversized reply and a timed-out reply are both preserved as unsent replies.
        let oversized = String(repeating: "x", count: ContentSanitizer.maxMessageLength + 1)
        let rejected = try #require(NotificationActionRouting.operation(
            actionIdentifier: NotificationActionCategory.replyActionIdentifier,
            userText: oversized,
            route: liveRoute
        ))
        #expect(rejected == .rejectedReply(liveRoute, text: oversized))
        await notifications.dispatchActionResponse(rejected)
        await coldAppState.performNotificationAction(
            .reply(liveRoute, text: "no time left"),
            backgroundBatchCutoff: .now - .seconds(1)
        )
        #expect(scheduledFailureTitles == [
            ConversationSendRecovery.notice(for: .text, restored: true).title,
            L10n.string("Reply not sent"),
        ])

        // 3. React and Mark as Read run independently without disturbing preserved reply text.
        await coldAppState.performNotificationAction(
            .react(liveRoute, accountIdHex: account.accountIdHex, messageIdHex: liveMessageId, emoji: "🔥"),
            notificationPreviewMode: { .senderAndMessage }
        )
        await notifications.dispatchActionResponse(
            .markRead(liveRoute, messageIdHex: liveMessageId)
        )
        #expect(scheduledFailureTitles.count == 2)

        // 4. A rejected reaction target reports its own failure without clearing preserved replies.
        await coldAppState.performNotificationAction(
            .react(deletedRoute, accountIdHex: account.accountIdHex, messageIdHex: deletedMessageId, emoji: "🚀"),
            notificationPreviewMode: { .senderAndMessage }
        )
        #expect(scheduledFailureTitles == [
            ConversationSendRecovery.notice(for: .text, restored: true).title,
            L10n.string("Reply not sent"),
            L10n.string("Couldn't react"),
        ])

        // 5. Foreground bootstrap verifies the reaction persisted and both unsent replies recover intact.
        coldAppState.setAppSceneActive(true)
        await coldAppState.bootstrap()
        let liveClient = try #require(coldAppState.client)
        let reactions = try await liveClient.messageReactions(
            accountRef: account.label,
            groupIdHex: groupIdHex,
            messageIdHex: liveMessageId
        )
        #expect(reactions.count == 1)
        #expect(reactions.first?.emoji == "🔥")
        let deletedReactions = try await liveClient.messageReactions(
            accountRef: account.label,
            groupIdHex: groupIdHex,
            messageIdHex: deletedMessageId
        )
        #expect(!deletedReactions.contains { $0.emoji == "🚀" })
        let recovered = await coldAppState.conversationDraftStore.snapshot(
            accountRef: account.label,
            groupIdHex: groupIdHex
        )
        #expect(recovered?.canonicalText == "\(oversized)\nno time left")

        await coldAppState.startRuntimeSuspension().value
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func reactRechecksPreviewPolicyBeforePublishingEndToEnd() async throws {
        try await withTestClient { client in
            var scheduledFailures: [UNNotificationRequest] = []
            let notifications = AppNotifications.test(
                notificationRequestScheduler: { scheduledFailures.append($0) }
            )
            let defaultsSuite = "NotificationReactRecheckTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            defer { defaults.removePersistentDomain(forName: defaultsSuite) }
            let appState = AppState.test(
                client: client,
                notifications: notifications,
                accountDefaults: defaults,
                erasureDefaults: defaults,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            let watchdog = MarmotFixtureWatchdog.start("Notification reaction recheck did not complete", breaking: client)
            defer { watchdog.cancel() }

            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            appState.activeAccountRef = account.label
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Recheck Test",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let sent = try await client.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Hello preview recheck"
            )
            let targetMessageId = try #require(sent.messageIds.first)
            let messageRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                notificationKey: "notif-recheck-1",
                messageIdHex: targetMessageId
            )

            // Preview privacy tightened to `.generic` during async reads stops publication
            // and posts the existing privacy recovery notice once.
            var previewChecks = 0
            await appState.performNotificationAction(
                .react(messageRoute, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🔥"),
                notificationPreviewMode: {
                    previewChecks += 1
                    return previewChecks == 1 ? .senderAndMessage : .generic
                }
            )
            #expect(previewChecks == 2)
            #expect(try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            ).isEmpty)
            #expect(scheduledFailures.count == 1)
            #expect(scheduledFailures.first?.content.title == L10n.string("Couldn't react"))
            #expect(scheduledFailures.first?.content.body == L10n.string("Open the chat to react."))
        }
    }

    @Test func reactRechecksExpirationAndCancellationImmediatelyBeforePublishing() async throws {
        var expiringTarget = timelineRecord(messageIdHex: "msg-expiring", sender: "peer-1", timelineAt: 100)
        expiringTarget.retentionExpiresAt = 500
        let accountIdHex = "1111111111111111111111111111111111111111111111111111111111111111"

        // 1. Target expiring during `loadReactions` is rejected with a fresh clock before publishing.
        var clockReads = 0
        var publishedCount = 0
        await #expect(throws: NotificationActionError.targetUnavailable) {
            _ = try await AppState.executeNotificationReaction(
                accountIdHex: accountIdHex,
                emoji: "🔥",
                blockedSenders: [],
                notificationPreviewMode: { .senderAndMessage },
                wallClockSeconds: {
                    clockReads += 1
                    return clockReads == 1 ? 499 : 500
                },
                loadTarget: { expiringTarget },
                loadReactions: { [] },
                publishReaction: { publishedCount += 1 }
            )
        }
        #expect(clockReads == 2)
        #expect(publishedCount == 0)

        // 2. Preview policy tightened during `loadReactions` returns `.previewBlocked` without publishing.
        var previewOutcomePublished = 0
        let blockedOutcome = try await AppState.executeNotificationReaction(
            accountIdHex: accountIdHex,
            emoji: "🔥",
            blockedSenders: [],
            notificationPreviewMode: { .senderOnly },
            wallClockSeconds: { 499 },
            loadTarget: { expiringTarget },
            loadReactions: { [] },
            publishReaction: { previewOutcomePublished += 1 }
        )
        #expect(blockedOutcome == .previewBlocked)
        #expect(previewOutcomePublished == 0)

        // 3. Cancellation arriving during `loadReactions` aborts before publishing.
        var cancelledPublishCount = 0
        let cancelledPublishTask = Task { @MainActor in
            try await AppState.executeNotificationReaction(
                accountIdHex: accountIdHex,
                emoji: "🔥",
                blockedSenders: [],
                notificationPreviewMode: { .senderAndMessage },
                wallClockSeconds: { 499 },
                loadTarget: { expiringTarget },
                loadReactions: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return []
                },
                publishReaction: { cancelledPublishCount += 1 }
            )
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledPublishTask.value
        }
        #expect(cancelledPublishCount == 0)

        // 4. Cancellation arriving during page retrieval in `findTimelineMessage` throws before returning a match.
        let page = TimelinePageFfi(messages: [expiringTarget], hasMoreBefore: false, hasMoreAfter: false)
        let cancelledLookupTask = Task {
            try MarmotClient.findTimelineMessage(messageIdHex: "msg-expiring") { _, _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return page
            }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledLookupTask.value
        }
    }
    @Test(.marmotRuntimeConcurrencyLimit)
    func stalledDeliveredListingDoesNotBlockRuntimeReleaseOrTriggerReconnectAcrossActions() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Stalled listing notification action test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Stalled Listing Chat",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let firstSent = try await client.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Target message"
            )
            let targetMessageId = try #require(firstSent.messageIds.first)

            let listingEntered = TestLatch()
            let releaseListing = TestLatch()
            defer { releaseListing.signal() }
            let pauseNextListing = Mutex(true)
            let removedDelivered = Mutex<[String]>([])
            let scheduledFailures = Mutex<[UNNotificationRequest]>([])
            let staleDeliveredDescriptor = DeliveredNotificationDescriptor(
                identifier: "delivered-msg-1",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    notificationKey: "delivered-msg-1",
                    messageIdHex: targetMessageId
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex
            )

            let notifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: {
                    let shouldPause = pauseNextListing.withLock { armed -> Bool in
                        guard armed else { return false }
                        armed = false
                        return true
                    }
                    if shouldPause {
                        listingEntered.signal()
                        await releaseListing.hold()
                    }
                    return [staleDeliveredDescriptor]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                },
                notificationRequestScheduler: { request in
                    scheduledFailures.withLock { $0.append(request) }
                }
            )
            let appState = AppState.test(
                client: client,
                notifications: notifications
            )
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            let initialGeneration = appState.runtimeGeneration

            let route = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                notificationKey: "notif-react-stalled",
                messageIdHex: targetMessageId
            )

            // 1. Reaction succeeds and releases runtime while delivered listing is stalled.
            await appState.performNotificationAction(
                .react(route, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🔥"),
                notificationPreviewMode: { .senderAndMessage }
            )
            #expect(appState.client === client)
            #expect(appState.runtimeGeneration == initialGeneration)
            #expect(!client.marmot.storageIsClosed())
            #expect(scheduledFailures.withLock { $0.isEmpty })
            #expect(appState.toastState.activeToast == nil)

            try await listingEntered.wait()
            releaseListing.signal()
            try await eventually {
                removedDelivered.withLock { $0.contains("delivered-msg-1") }
            }
            let reactionsAfterLateCallback = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(reactionsAfterLateCallback.count == 1)
            #expect(appState.runtimeGeneration == initialGeneration)

            // 2. Spot-check Reply under a stalled listing: completes without reconnect,
            //    and if the chat is deleted before the late listing resolves, stale cleanup is skipped.
            let replyListingEntered = TestLatch()
            let releaseReplyListing = TestLatch()
            let replyListingReturned = TestLatch()
            defer { releaseReplyListing.signal() }
            let replyNotifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: {
                    replyListingEntered.signal()
                    await releaseReplyListing.hold()
                    defer { replyListingReturned.signal() }
                    return [staleDeliveredDescriptor]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                },
                notificationRequestScheduler: { request in
                    scheduledFailures.withLock { $0.append(request) }
                }
            )
            let replyState = AppState.test(client: client, notifications: replyNotifications)
            replyNotifications.configure(appState: replyState)
            replyState.setPhase(.ready)
            replyState.setAppSceneActive(true)
            replyState.accountStore.accounts = [account]
            replyState.activeAccountRef = account.label
            let replyGeneration = replyState.runtimeGeneration

            let replyRoute = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                notificationKey: "notif-reply-stalled",
                messageIdHex: targetMessageId
            )
            removedDelivered.withLock { $0.removeAll() }
            await replyState.performNotificationAction(.reply(replyRoute, text: "Quick reply"))
            #expect(replyState.client === client)
            #expect(replyState.runtimeGeneration == replyGeneration)
            #expect(!client.marmot.storageIsClosed())
            #expect(scheduledFailures.withLock { $0.isEmpty })

            try await replyListingEntered.wait()
            // Simulate conversation deletion before the stalled listing finishes.
            _ = replyNotifications.beginConversationCleanup(
                forGroupIdHex: groupIdHex,
                accountRef: account.label,
                accountIdHex: account.accountIdHex
            )
            releaseReplyListing.signal()
            try await replyListingReturned.wait()
            // Yield so the deferred MainActor task finishes past the guard
            // before draining Notification Center mutations.
            await Task.yield()
            await replyNotifications.drainNotificationCenterMutations()
            #expect(!removedDelivered.withLock { $0.contains("delivered-msg-1") })

            // 3. Spot-check Mark Read under a stalled listing: completes without reconnect.
            let markReadListingEntered = TestLatch()
            let releaseMarkReadListing = TestLatch()
            defer { releaseMarkReadListing.signal() }
            let markReadNotifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: {
                    markReadListingEntered.signal()
                    await releaseMarkReadListing.hold()
                    return [staleDeliveredDescriptor]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                }
            )
            let markReadState = AppState.test(client: client, notifications: markReadNotifications)
            markReadNotifications.configure(appState: markReadState)
            markReadState.setPhase(.ready)
            markReadState.setAppSceneActive(true)
            markReadState.accountStore.accounts = [account]
            markReadState.activeAccountRef = account.label
            let markReadGeneration = markReadState.runtimeGeneration

            removedDelivered.withLock { $0.removeAll() }
            await markReadState.performNotificationAction(
                .markRead(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: groupIdHex,
                        notificationKey: "notif-mark-read-stalled",
                        messageIdHex: targetMessageId
                    ),
                    messageIdHex: targetMessageId
                )
            )
            #expect(markReadState.client === client)
            #expect(markReadState.runtimeGeneration == markReadGeneration)
            #expect(!client.marmot.storageIsClosed())
            try await markReadListingEntered.wait()
            releaseMarkReadListing.signal()
            try await eventually {
                removedDelivered.withLock { $0.contains("delivered-msg-1") }
            }
            #expect(markReadState.runtimeGeneration == markReadGeneration)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func stalledBadgeUpdateDoesNotBlockRuntimeReleaseOrTriggerReconnect() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Stalled badge notification action test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Stalled Badge Chat",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let sent = try await client.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Badge target"
            )
            let targetMessageId = try #require(sent.messageIds.first)

            let badgeEntered = TestLatch()
            let releaseBadge = TestLatch()
            defer { releaseBadge.signal() }
            let completedBadgeCounts = Mutex<[Int]>([])
            let notifications = AppNotifications.test(
                applicationBadgeCountSetter: { count in
                    badgeEntered.signal()
                    await releaseBadge.hold()
                    completedBadgeCounts.withLock { $0.append(count) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            let initialGeneration = appState.runtimeGeneration

            let route = LocalNotificationRoute(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                notificationKey: "notif-badge-stalled",
                messageIdHex: targetMessageId
            )

            await appState.performNotificationAction(
                .react(route, accountIdHex: account.accountIdHex, messageIdHex: targetMessageId, emoji: "🔥"),
                notificationPreviewMode: { .senderAndMessage }
            )
            // Action finished and released runtime even though badge write has not resolved yet.
            #expect(appState.client === client)
            #expect(appState.runtimeGeneration == initialGeneration)
            #expect(!client.marmot.storageIsClosed())
            #expect(appState.toastState.activeToast == nil)

            try await badgeEntered.wait()
            #expect(completedBadgeCounts.withLock { $0.isEmpty })
            releaseBadge.signal()
            await notifications.drainApplicationBadgeUpdates()

            #expect(!completedBadgeCounts.withLock { $0.isEmpty })
            let reactions = try await client.messageReactions(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                messageIdHex: targetMessageId
            )
            #expect(reactions.count == 1)
            #expect(appState.runtimeGeneration == initialGeneration)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func stalledCleanupForIneligibleAccountKeepsReactionRejectionSilentWithoutReconnect() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Stalled ineligible cleanup test hung", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account

            let listingEntered = TestLatch()
            let releaseListing = TestLatch()
            defer { releaseListing.signal() }
            let removedDelivered = Mutex<[String]>([])
            let scheduledFailures = Mutex<[UNNotificationRequest]>([])
            let missingAccountRef = "missing-account-ref"
            let missingAccountIdHex = String(repeating: "e", count: 64)
            let staleAccountDescriptor = DeliveredNotificationDescriptor(
                identifier: "stale-ineligible-notif",
                route: LocalNotificationRoute(
                    accountRef: missingAccountRef,
                    groupIdHex: "group-missing",
                    notificationKey: "stale-ineligible-notif",
                    messageIdHex: "msg-missing"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: missingAccountIdHex
            )

            let notifications = AppNotifications.test(
                pendingNotificationDescriptorsProvider: {
                    listingEntered.signal()
                    await releaseListing.hold()
                    return []
                },
                deliveredNotificationDescriptorsProvider: { [staleAccountDescriptor] },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                },
                notificationRequestScheduler: { request in
                    scheduledFailures.withLock { $0.append(request) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            let initialGeneration = appState.runtimeGeneration

            let route = LocalNotificationRoute(
                accountRef: missingAccountRef,
                groupIdHex: "group-missing",
                notificationKey: "acted-missing-notif",
                messageIdHex: "msg-missing"
            )

            await appState.performNotificationAction(
                .react(route, accountIdHex: missingAccountIdHex, messageIdHex: "msg-missing", emoji: "🔥"),
                notificationPreviewMode: { .senderAndMessage }
            )
            #expect(appState.client === client)
            #expect(appState.runtimeGeneration == initialGeneration)
            #expect(!client.marmot.storageIsClosed())
            #expect(scheduledFailures.withLock { $0.isEmpty })
            #expect(appState.toastState.activeToast == nil)

            try await listingEntered.wait()
            releaseListing.signal()
            try await eventually {
                removedDelivered.withLock { $0.contains("stale-ineligible-notif") }
            }
            #expect(scheduledFailures.withLock { $0.isEmpty })
            #expect(appState.toastState.activeToast == nil)
            #expect(appState.runtimeGeneration == initialGeneration)

            // Guard: if a rejected account becomes eligible again before its late
            // cleanup listing resolves, the stale removal must be dropped.
            let reactivatedListingEntered = TestLatch()
            let releaseReactivatedListing = TestLatch()
            let reactivatedListingReturned = TestLatch()
            defer { releaseReactivatedListing.signal() }
            let reactivatedRemoved = Mutex<[String]>([])
            let reactivatedDescriptor = DeliveredNotificationDescriptor(
                identifier: "freshly-reactivated-notif",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: "group-reactivated",
                    notificationKey: "freshly-reactivated-notif",
                    messageIdHex: "msg-reactivated"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex
            )
            let reactivatedNotifications = AppNotifications.test(
                pendingNotificationDescriptorsProvider: {
                    reactivatedListingEntered.signal()
                    await releaseReactivatedListing.hold()
                    return []
                },
                deliveredNotificationDescriptorsProvider: {
                    defer { reactivatedListingReturned.signal() }
                    return [reactivatedDescriptor]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    reactivatedRemoved.withLock { $0.append(contentsOf: ids) }
                }
            )
            let reactivatedState = AppState.test(client: client, notifications: reactivatedNotifications)
            reactivatedNotifications.configure(appState: reactivatedState)
            reactivatedState.setPhase(.ready)
            reactivatedState.setAppSceneActive(true)
            // Sign out the account in MDK so `.react` silently rejects it.
            _ = try await client.signOut(accountRef: account.label, deleteKeyPackages: false)
            reactivatedState.accountStore.accounts = try await client.listAccounts()

            await reactivatedState.performNotificationAction(
                .react(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: "group-reactivated",
                        notificationKey: "acted-signed-out-notif",
                        messageIdHex: "msg-reactivated"
                    ),
                    accountIdHex: account.accountIdHex,
                    messageIdHex: "msg-reactivated",
                    emoji: "🔥"
                ),
                notificationPreviewMode: { .senderAndMessage }
            )
            try await reactivatedListingEntered.wait()

            // Sign the account back in before the stalled listing finishes.
            _ = try await client.signInAccount(accountRef: account.label)
            reactivatedState.accountStore.accounts = try await client.listAccounts()
            releaseReactivatedListing.signal()
            try await reactivatedListingReturned.wait()
            await Task.yield()
            await reactivatedNotifications.drainNotificationCenterMutations()
            #expect(!reactivatedRemoved.withLock { $0.contains("freshly-reactivated-notif") })
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func deferredReadCleanupPreservesNewerNotificationDeliveredAfterCommittedRead() async throws {
        let olderRoute = LocalNotificationRoute(
            accountRef: "acct-1",
            groupIdHex: "group-1",
            notificationKey: "older-notif",
            messageIdHex: "msg-older"
        )
        let newerRoute = LocalNotificationRoute(
            accountRef: "acct-1",
            groupIdHex: "group-1",
            notificationKey: "newer-notif",
            messageIdHex: "msg-newer"
        )
        let cutoff = Date(timeIntervalSince1970: 1_000)
        let policyIds = DeliveredNotificationReadCleanupPolicy.identifiersToRemove(
            from: [
                DeliveredNotificationDescriptor(
                    identifier: "older-notif",
                    route: olderRoute,
                    isMessageNotification: true,
                    isActionFailure: false,
                    deliveredDate: Date(timeIntervalSince1970: 995)
                ),
                DeliveredNotificationDescriptor(
                    identifier: "newer-notif",
                    route: newerRoute,
                    isMessageNotification: true,
                    isActionFailure: false,
                    deliveredDate: Date(timeIntervalSince1970: 1_005)
                ),
            ],
            accountRef: "acct-1",
            groupIdHex: "group-1",
            readMessageIdHexes: ["msg-acted"],
            removeEntireConversation: true,
            deliveredAtOrBefore: cutoff
        )
        #expect(policyIds == ["older-notif"])

        try await withTestClient { client in
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account
            let groupIdHex = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "Bounded Read Sweep",
                memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let send = try await client.sendText(
                accountRef: account.label,
                groupIdHex: groupIdHex,
                text: "Read me"
            )
            let targetMessageId = try #require(send.messageIds.first)

            let listingEntered = TestLatch()
            let releaseListing = TestLatch()
            defer { releaseListing.signal() }
            let removedDelivered = Mutex<[String]>([])
            let olderDescriptor = DeliveredNotificationDescriptor(
                identifier: "delivered-older",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    notificationKey: "delivered-older",
                    messageIdHex: "msg-before-read"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex,
                deliveredDate: Date(timeIntervalSince1970: 995)
            )
            let newerDescriptor = DeliveredNotificationDescriptor(
                identifier: "delivered-newer",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    notificationKey: "delivered-newer",
                    messageIdHex: "msg-after-read"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex,
                deliveredDate: Date(timeIntervalSince1970: 1_005)
            )
            let notifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: {
                    listingEntered.signal()
                    await releaseListing.hold()
                    return [olderDescriptor, newerDescriptor]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label

            await appState.performNotificationAction(
                .markRead(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: groupIdHex,
                        notificationKey: "notif-mark-read-bounded",
                        messageIdHex: targetMessageId
                    ),
                    messageIdHex: targetMessageId
                ),
                wallClockSeconds: { 1_000 }
            )
            try await listingEntered.wait()
            releaseListing.signal()
            try await eventually {
                removedDelivered.withLock { $0.contains("delivered-older") }
            }
            await notifications.drainNotificationCenterMutations()
            #expect(!removedDelivered.withLock { $0.contains("delivered-newer") })
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func staleAccountSnapshotDoesNotVetoRejectedAccountCleanup() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account

            let removedDelivered = Mutex<[String]>([])
            let staleDelivered = DeliveredNotificationDescriptor(
                identifier: "other-delivered-for-signed-out",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: "group-stale-cache",
                    notificationKey: "other-delivered-for-signed-out",
                    messageIdHex: "msg-stale"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex
            )
            let notifications = AppNotifications.test(
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: { [staleDelivered] },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            // Keep pre-suspension eligible snapshot in `appState.accountStore.accounts`
            // while MDK signs out the account underneath (as with a background unlink).
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            _ = try await client.signOut(accountRef: account.label, deleteKeyPackages: false)

            await appState.performNotificationAction(
                .react(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: "group-stale-cache",
                        notificationKey: "acted-stale-notif",
                        messageIdHex: "msg-stale"
                    ),
                    accountIdHex: account.accountIdHex,
                    messageIdHex: "msg-stale",
                    emoji: "👍"
                ),
                notificationPreviewMode: { .senderAndMessage }
            )

            try await eventually {
                removedDelivered.withLock { $0.contains("other-delivered-for-signed-out") }
            }
        }
    }

    @Test func removeNotificationsChecksEligibilityBeforeCancellingForegroundBatches() async {
        let removedPending = Mutex<[String]>([])
        let notifications = AppNotifications.test(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { ids in
                removedPending.withLock { $0.append(contentsOf: ids) }
            },
            notificationRequestScheduler: { _ in }
        )
        let update = notificationUpdate(
            notificationKey: "batch-msg-1",
            conversationKey: "conv-1",
            trigger: .newMessage,
            accountRef: "acct-batch",
            accountIdHex: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            groupIdHex: "group-batch",
            isDm: false,
            groupName: "Group",
            senderAccountIdHex: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            senderName: "Sender",
            previewText: "hello",
            messageIdHex: "msg-1",
            timestampMs: 1_000
        )
        await notifications.present(update: update, knownNames: [:])
        await notifications.removeNotifications(
            forAccountIdHexes: ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
            accountRefs: ["acct-batch"],
            shouldRemoveNotifications: { false }
        )
        await notifications.drainNotificationCenterMutations()
        #expect(removedPending.withLock { $0.isEmpty })
    }

    @Test func readCleanupPreservesSharedForegroundIdentifierReusedByNewerUnreadMessage() async throws {
        let accountRef = "acct-reuse"
        let accountIdHex = hex("71")
        let groupIdHex = "group-reuse"
        let msgA = "msg-read-a"
        let msgB = "msg-unread-b"

        let scheduledIdentifiers = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let listingEntered = TestLatch()
        let releaseListing = TestLatch()
        defer { releaseListing.signal() }

        let capturedDelivered = Mutex<[DeliveredNotificationDescriptor]>([])
        let notifications = AppNotifications.test(
            deliveredNotificationDescriptorsProvider: {
                listingEntered.signal()
                await releaseListing.hold()
                return capturedDelivered.withLock { $0 }
            },
            deliveredNotificationIdentifiersRemover: { ids in
                removedDelivered.withLock { $0.append(contentsOf: ids) }
            },
            notificationRequestScheduler: { request in
                scheduledIdentifiers.withLock { $0.append(request.identifier) }
            }
        )

        let updateA = notificationUpdate(
            notificationKey: "notif-a",
            conversationKey: "conv-reuse",
            trigger: .newMessage,
            accountRef: accountRef,
            accountIdHex: accountIdHex,
            groupIdHex: groupIdHex,
            messageIdHex: msgA,
            timestampMs: 1_000
        )
        await notifications.present(update: updateA, knownNames: [:])
        let sharedIdentifier = try #require(scheduledIdentifiers.withLock { $0.last })
        #expect(sharedIdentifier.hasPrefix("foreground-chat:"))

        let arrivalBeforeRead = notifications.messageNotificationArrivalGeneration(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
        // Simulate the delivered listing capturing read message A on the shared foreground identifier.
        capturedDelivered.withLock {
            $0 = [
                DeliveredNotificationDescriptor(
                    identifier: sharedIdentifier,
                    route: LocalNotificationRoute(
                        accountRef: accountRef,
                        groupIdHex: groupIdHex,
                        notificationKey: "notif-a",
                        messageIdHex: msgA
                    ),
                    isMessageNotification: true,
                    isActionFailure: false,
                    accountIdHex: accountIdHex,
                    deliveredDate: Date(timeIntervalSince1970: 1_000)
                ),
            ]
        }

        let reconcileTask = Task { @MainActor in
            await notifications.reconcileDeliveredNotificationsAfterRead(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                readMessageIdHexes: [msgA],
                conversationStillHasUnread: false,
                deliveredAtOrBefore: Date(timeIntervalSince1970: 1_000.5),
                expectedMessageArrivalGeneration: arrivalBeforeRead
            )
        }
        try await listingEntered.wait()

        // While the listing callback is in flight, unread message B reuses the exact same identifier.
        let updateB = notificationUpdate(
            notificationKey: "notif-b",
            conversationKey: "conv-reuse",
            trigger: .newMessage,
            accountRef: accountRef,
            accountIdHex: accountIdHex,
            groupIdHex: groupIdHex,
            messageIdHex: msgB,
            timestampMs: 2_000
        )
        await notifications.present(update: updateB, knownNames: [:])
        #expect(scheduledIdentifiers.withLock { $0.last } == sharedIdentifier)

        releaseListing.signal()
        await reconcileTask.value
        await notifications.drainNotificationCenterMutations()
        #expect(!removedDelivered.withLock { $0.contains(sharedIdentifier) })
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func coldLaunchNotificationActionClosesStorageBeforeBoundedCleanupAndExpiresCleanly() async throws {
        try await withTestClient { seededClient in
            try await seededClient.startRuntime()
            let account = try await seededClient.marmot.createIdentityWithProfile(
                defaultRelays: seededClient.relayUrls,
                bootstrapRelays: seededClient.relayUrls
            ).account
            let created = try await seededClient.marmot.createGroup(
                accountRef: account.label,
                name: "Cold Launch Cleanup",
                memberRefs: [],
                description: nil
            )
            let groupIdHex = try #require(created.groupIdHex)
            let targetMessageId = try #require(
                try await seededClient.sendText(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    text: "Hello cold launch"
                ).messageIds.first
            )
            let rootPath = seededClient.rootPath
            let relayUrls = seededClient.relayUrls
            try await RuntimeLifecycle.defaultRuntimeCloser(seededClient)

            let runtimeOpens = Mutex(0)
            let openedClient = Mutex<MarmotClient?>(nil)
            let listingEntered = TestLatch()
            let releaseListing = TestLatch()
            defer { releaseListing.signal() }
            let releaseCleanupTimeout = TestLatch()
            defer { releaseCleanupTimeout.signal() }
            let postedFailures = Mutex<[String]>([])
            let cleanupTaskBegan = Mutex(false)
            let cleanupTaskEnded = Mutex(false)
            let storageClosedWhenListingStarted = Mutex(false)

            let notifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: {
                    storageClosedWhenListingStarted.withLock {
                        $0 = openedClient.withLock { $0?.marmot.storageIsClosed() ?? false }
                    }
                    listingEntered.signal()
                    await releaseListing.hold()
                    return [
                        DeliveredNotificationDescriptor(
                            identifier: "cold-delivered-msg",
                            route: LocalNotificationRoute(
                                accountRef: account.label,
                                groupIdHex: groupIdHex,
                                notificationKey: "cold-delivered-msg",
                                messageIdHex: targetMessageId
                            ),
                            isMessageNotification: true,
                            isActionFailure: false,
                            accountIdHex: account.accountIdHex
                        ),
                    ]
                },
                notificationRequestScheduler: { request in
                    postedFailures.withLock { $0.append(request.identifier) }
                }
            )
            let appState = AppState.test(
                client: nil,
                notifications: notifications,
                runtimeClientFactory: { _, _, cursorPersistence, telemetryConfig in
                    runtimeOpens.withLock { $0 += 1 }
                    let createdClient = try MarmotClient(
                        rootPath: rootPath,
                        relayUrls: relayUrls,
                        cursorPersistence: cursorPersistence,
                        telemetryConfig: telemetryConfig
                    )
                    openedClient.withLock { $0 = createdClient }
                    return createdClient
                }
            )
            notifications.configure(appState: appState)
            // Cold UI-less launch: no scene has reported `.active`.
            #expect(!appState.sceneHasReportedPhase)
            #expect(!appState.hasReportedActiveScene)

            let actionTask = Task { @MainActor in
                await appState.performNotificationAction(
                    .markRead(
                        LocalNotificationRoute(
                            accountRef: account.label,
                            groupIdHex: groupIdHex,
                            notificationKey: "cold-acted-msg",
                            messageIdHex: targetMessageId
                        ),
                        messageIdHex: targetMessageId
                    ),
                    postCleanupTimeout: .seconds(2),
                    postCleanupSleeper: { _ in
                        try await releaseCleanupTimeout.wait()
                    },
                    backgroundTimeRemaining: { 25 },
                    makeBackgroundTask: { name, onExpiration in
                        if name == "Notification action cleanup" {
                            cleanupTaskBegan.withLock { $0 = true }
                            return BackgroundRuntimeSuspensionTask(
                                name: name,
                                onExpiration: onExpiration,
                                beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 99) },
                                endBackgroundTask: { _ in cleanupTaskEnded.withLock { $0 = true } }
                            )
                        }
                        return BackgroundRuntimeSuspensionTask(
                            name: name,
                            onExpiration: onExpiration,
                            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 98) },
                            endBackgroundTask: { _ in }
                        )
                    }
                )
            }

            // Storage must close promptly BEFORE the stalled listing enters post-close cleanup.
            try await listingEntered.wait()
            #expect(storageClosedWhenListingStarted.withLock { $0 })
            #expect(cleanupTaskBegan.withLock { $0 })
            #expect(!cleanupTaskEnded.withLock { $0 })

            // Expire the bounded post-close cleanup window: finishes cleanly without reopening
            // storage or posting a second failure notification.
            releaseCleanupTimeout.signal()
            await actionTask.value
            #expect(cleanupTaskEnded.withLock { $0 })
            #expect(runtimeOpens.withLock { $0 } == 1)
            #expect(openedClient.withLock { $0?.marmot.storageIsClosed() ?? false })
            #expect(postedFailures.withLock { $0 }.isEmpty)
            #expect(appState.activeToast == nil)

            // Healthy cold-launch pass: storage closes first, then delivered-notification cleanup
            // and badge application both complete inside the bounded task before the action returns.
            let healthyOpenedClient = Mutex<MarmotClient?>(nil)
            let healthyStorageClosedAtListing = Mutex(false)
            let healthyRemoved = Mutex<[String]>([])
            let healthyBadges = Mutex<[Int]>([])
            let healthyCleanupEnded = Mutex(false)
            let healthyNotifications = AppNotifications.test(
                applicationBadgeCountSetter: { count in
                    healthyBadges.withLock { $0.append(count) }
                },
                deliveredNotificationDescriptorsProvider: {
                    healthyStorageClosedAtListing.withLock {
                        $0 = healthyOpenedClient.withLock { $0?.marmot.storageIsClosed() ?? false }
                    }
                    return [
                        DeliveredNotificationDescriptor(
                            identifier: "cold-healthy-msg",
                            route: LocalNotificationRoute(
                                accountRef: account.label,
                                groupIdHex: groupIdHex,
                                notificationKey: "cold-healthy-msg",
                                messageIdHex: targetMessageId
                            ),
                            isMessageNotification: true,
                            isActionFailure: false,
                            accountIdHex: account.accountIdHex
                        ),
                    ]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    healthyRemoved.withLock { $0.append(contentsOf: ids) }
                }
            )
            let healthyState = AppState.test(
                client: nil,
                notifications: healthyNotifications,
                runtimeClientFactory: { _, _, cursorPersistence, telemetryConfig in
                    let createdClient = try MarmotClient(
                        rootPath: rootPath,
                        relayUrls: relayUrls,
                        cursorPersistence: cursorPersistence,
                        telemetryConfig: telemetryConfig
                    )
                    healthyOpenedClient.withLock { $0 = createdClient }
                    return createdClient
                }
            )
            healthyNotifications.configure(appState: healthyState)
            await healthyState.performNotificationAction(
                .markRead(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: groupIdHex,
                        notificationKey: "cold-healthy-msg",
                        messageIdHex: targetMessageId
                    ),
                    messageIdHex: targetMessageId
                ),
                backgroundTimeRemaining: { 25 },
                makeBackgroundTask: { name, onExpiration in
                    BackgroundRuntimeSuspensionTask(
                        name: name,
                        onExpiration: onExpiration,
                        beginBackgroundTask: { _, _ in
                            UIBackgroundTaskIdentifier(rawValue: name == "Notification action cleanup" ? 101 : 100)
                        },
                        endBackgroundTask: { _ in
                            if name == "Notification action cleanup" {
                                healthyCleanupEnded.withLock { $0 = true }
                            }
                        }
                    )
                }
            )
            #expect(healthyStorageClosedAtListing.withLock { $0 })
            #expect(healthyRemoved.withLock { $0.contains("cold-healthy-msg") })
            #expect(healthyBadges.withLock { $0 }.last == 0)
            #expect(healthyCleanupEnded.withLock { $0 })
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func subSecondReadCutoffRemovesEarlierSiblingWithinSameSecondAndPreservesLaterArrival() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account
            let created = try await client.marmot.createGroup(
                accountRef: account.label,
                name: "Subsecond Cutoff",
                memberRefs: [],
                description: nil
            )
            let groupIdHex = try #require(created.groupIdHex)
            let targetMessageId = try #require(
                try await client.sendText(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    text: "Subsecond message"
                ).messageIds.first
            )

            let removedDelivered = Mutex<[String]>([])
            let earlierSameSecond = DeliveredNotificationDescriptor(
                identifier: "sibling-1000-25",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    notificationKey: "sibling-1000-25",
                    messageIdHex: "earlier-sibling"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex,
                deliveredDate: Date(timeIntervalSince1970: 1_000.25)
            )
            let laterSameSecond = DeliveredNotificationDescriptor(
                identifier: "newer-1000-90",
                route: LocalNotificationRoute(
                    accountRef: account.label,
                    groupIdHex: groupIdHex,
                    notificationKey: "newer-1000-90",
                    messageIdHex: "later-arrival"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: account.accountIdHex,
                deliveredDate: Date(timeIntervalSince1970: 1_000.90)
            )
            let notifications = AppNotifications.test(
                deliveredNotificationDescriptorsProvider: { [earlierSameSecond, laterSameSecond] },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedDelivered.withLock { $0.append(contentsOf: ids) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label

            await appState.performNotificationAction(
                .markRead(
                    LocalNotificationRoute(
                        accountRef: account.label,
                        groupIdHex: groupIdHex,
                        notificationKey: "acted-subsecond",
                        messageIdHex: targetMessageId
                    ),
                    messageIdHex: targetMessageId
                ),
                wallClockDate: { Date(timeIntervalSince1970: 1_000.80) }
            )
            try await eventually {
                removedDelivered.withLock { $0.contains("sibling-1000-25") }
            }
            await notifications.drainNotificationCenterMutations()
            #expect(!removedDelivered.withLock { $0.contains("newer-1000-90") })
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func unrelatedAccountChangeDoesNotVetoRejectedAccountCleanupWhileTargetReactivationDuringReleaseDoes() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let accountA = try await client.marmot.createIdentityWithProfile(
                defaultRelays: client.relayUrls,
                bootstrapRelays: client.relayUrls
            ).account
            let accountB = AccountSummaryFfi(
                label: "account-b",
                accountIdHex: hex("b2"),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )
            _ = try await client.signOut(accountRef: accountA.label, deleteKeyPackages: false)

            // Part 1: Stale snapshot for signed-out A while unrelated B changes during listing -> A still cleans up.
            let removedForA = Mutex<[String]>([])
            let listingEntered = TestLatch()
            let releaseListing = TestLatch()
            defer { releaseListing.signal() }
            let staleForA = DeliveredNotificationDescriptor(
                identifier: "stale-a-notif",
                route: LocalNotificationRoute(
                    accountRef: accountA.label,
                    groupIdHex: "group-a",
                    notificationKey: "stale-a-notif",
                    messageIdHex: "msg-a"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: accountA.accountIdHex
            )
            let notifications = AppNotifications.test(
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: {
                    listingEntered.signal()
                    await releaseListing.hold()
                    return [staleForA]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedForA.withLock { $0.append(contentsOf: ids) }
                }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.setAppSceneActive(true)
            appState.accountStore.accounts = [accountA, accountB]
            appState.activeAccountRef = accountA.label

            await appState.performNotificationAction(
                .react(
                    LocalNotificationRoute(
                        accountRef: accountA.label,
                        groupIdHex: "group-a",
                        notificationKey: "acted-a",
                        messageIdHex: "msg-a"
                    ),
                    accountIdHex: accountA.accountIdHex,
                    messageIdHex: "msg-a",
                    emoji: "👍"
                ),
                notificationPreviewMode: { .senderAndMessage }
            )
            try await listingEntered.wait()
            // Mutate only unrelated account B while cleanup listing is in flight.
            var updatedB = accountB
            updatedB.running = false
            appState.accountStore.accounts = [accountA, updatedB]
            releaseListing.signal()
            try await eventually {
                removedForA.withLock { $0.contains("stale-a-notif") }
            }

            // Part 2: Target A reactivates DURING the runtime-release window -> A's notifications stay.
            let rootPath = client.rootPath
            let relayUrls = client.relayUrls
            try await RuntimeLifecycle.defaultRuntimeCloser(client)

            let liveClient = try MarmotClient(rootPath: rootPath, relayUrls: relayUrls)
            try await liveClient.startRuntime()
            let closerRan = Mutex(false)
            let removedAfterReactivation = Mutex<[String]>([])
            let listingCalledAfterReactivation = Mutex(false)
            var reactivatingState: AppState?
            let notifications2 = AppNotifications.test(
                pendingNotificationDescriptorsProvider: { [] },
                deliveredNotificationDescriptorsProvider: {
                    listingCalledAfterReactivation.withLock { $0 = true }
                    return [staleForA]
                },
                deliveredNotificationIdentifiersRemover: { ids in
                    removedAfterReactivation.withLock { $0.append(contentsOf: ids) }
                }
            )
            let state2 = AppState.test(
                client: liveClient,
                notifications: notifications2,
                runtimeCloser: { closingClient in
                    try await RuntimeLifecycle.defaultRuntimeCloser(closingClient)
                    closerRan.withLock { $0 = true }
                    // Simulate A becoming eligible again during the release window (after listAccounts rejected it).
                    await MainActor.run {
                        var reactivatedA = accountA
                        reactivatedA.signedOut = false
                        reactivatedA.unlinked = false
                        reactivatedA.running = true
                        reactivatingState?.accountStore.accounts = [reactivatedA]
                    }
                }
            )
            reactivatingState = state2
            notifications2.configure(appState: state2)
            state2.setPhase(.ready)
            // UI-less backgrounded live client: `suspendRuntimeAfterNotificationAction` closes storage via `runtimeCloser`
            // before `performNotificationAction` enters post-close rejected-account cleanup.
            #expect(!state2.sceneHasReportedPhase)
            #expect(!state2.hasReportedActiveScene)
            var signedOutA = accountA
            signedOutA.signedOut = true
            signedOutA.running = false
            state2.accountStore.accounts = [signedOutA]

            await state2.performNotificationAction(
                .react(
                    LocalNotificationRoute(
                        accountRef: accountA.label,
                        groupIdHex: "group-a",
                        notificationKey: "acted-a-2",
                        messageIdHex: "msg-a"
                    ),
                    accountIdHex: accountA.accountIdHex,
                    messageIdHex: "msg-a",
                    emoji: "👍"
                ),
                notificationPreviewMode: { .senderAndMessage },
                backgroundTimeRemaining: { 25 },
                makeBackgroundTask: { name, onExpiration in
                    BackgroundRuntimeSuspensionTask(
                        name: name,
                        onExpiration: onExpiration,
                        beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 97) },
                        endBackgroundTask: { _ in }
                    )
                }
            )
            await notifications2.drainNotificationCenterMutations()
            #expect(closerRan.withLock { $0 })
            #expect(!listingCalledAfterReactivation.withLock { $0 })
            #expect(!removedAfterReactivation.withLock { $0.contains("stale-a-notif") })
        }
    }

}

@MainActor
struct NotificationActionCategoryTests {
    @Test func newMessageWithMessageIdGetsMessageCategory() {
        #expect(NotificationActionCategory.identifier(
            trigger: .newMessage,
            messageIdHex: "message-a"
        ) == NotificationActionCategory.message)
    }

    @Test func newMessageWithoutMessageIdGetsNoCategory() {
        #expect(NotificationActionCategory.identifier(trigger: .newMessage, messageIdHex: nil) == nil)
        #expect(NotificationActionCategory.identifier(trigger: .newMessage, messageIdHex: "") == nil)
    }

    @Test func groupInviteGetsNoCategory() {
        #expect(NotificationActionCategory.identifier(
            trigger: .groupInvite,
            messageIdHex: "message-a"
        ) == nil)
    }

    @Test func groupStateUpdatesGetNoMessageActions() {
        #expect(NotificationActionCategory.identifier(
            trigger: .removedFromGroup,
            messageIdHex: "message-a"
        ) == nil)
        #expect(NotificationActionCategory.identifier(
            trigger: .madeAdmin,
            messageIdHex: "message-a"
        ) == nil)
        #expect(NotificationActionCategory.identifier(
            trigger: .removedAsAdmin,
            messageIdHex: "message-a"
        ) == nil)
    }

    @Test func projectionStampsMessageCategoryOnMessagePresentations() {
        let presentation = LocalNotificationProjection.makePresentation(for: actionTestUpdate())
        #expect(presentation?.categoryIdentifier == NotificationActionCategory.message)
    }

    @Test func projectionDoesNotExposeGiphyMediaURLInNotificationBody() {
        let update = actionTestUpdate(
            previewText: "https://media.giphy.com/media/abc/giphy.mp4?cid=client&rid=giphy.mp4\nvia GIPHY · Creator"
        )

        let presentation = LocalNotificationProjection.makePresentation(for: update)

        #expect(presentation?.body == "Alice: GIF via GIPHY")
    }

    @Test func projectionLeavesInvitePresentationsActionFree() {
        let presentation = LocalNotificationProjection.makePresentation(
            for: actionTestUpdate(trigger: .groupInvite, messageIdHex: nil)
        )
        #expect(presentation?.categoryIdentifier == nil)
    }

    @Test func summaryPresentationsStayActionFree() throws {
        let base = try #require(LocalNotificationProjection.makePresentation(for: actionTestUpdate()))
        let summary = NotificationPresentationPolicy.summaryPresentation(
            after: base,
            overflowCount: 3,
            containsMention: false
        )
        #expect(summary.categoryIdentifier == nil)
    }

    @Test func decoratorAppliesCategoryToContent() throws {
        let presentation = try #require(
            LocalNotificationProjection.makePresentation(for: actionTestUpdate())
        )
        let content = NotificationContentDecorator.makeContent(for: presentation)
        #expect(content.categoryIdentifier == NotificationActionCategory.message)
    }

    @Test func decoratorLeavesCategoryEmptyForActionFreePresentations() throws {
        var presentation = try #require(
            LocalNotificationProjection.makePresentation(for: actionTestUpdate())
        )
        presentation.categoryIdentifier = nil
        let content = NotificationContentDecorator.makeContent(for: presentation)
        #expect(content.categoryIdentifier.isEmpty)
    }

    @Test func registeredCategoryWiresReplyAndMarkReadActions() {
        let category = AppNotifications.messageNotificationCategory()
        #expect(category.identifier == NotificationActionCategory.message)
        #expect(category.actions.map(\.identifier) == [
            NotificationActionCategory.replyActionIdentifier,
            NotificationActionCategory.markReadActionIdentifier,
        ])
        #expect(category.actions.first is UNTextInputNotificationAction)
        // Neither action should foreground the app; both run in the background.
        #expect(category.actions.allSatisfy { !$0.options.contains(.foreground) })
    }

    @Test func registeredQuickReactionCategoryRequiresAuthenticationAndBindsEmojiTitle() {
        let fireCategory = AppNotifications.messageWithReactionNotificationCategory(emoji: "🔥")
        let heartCategory = AppNotifications.messageWithReactionNotificationCategory(emoji: "❤️")
        #expect(fireCategory.identifier == NotificationActionCategory.messageWithReaction(emoji: "🔥"))
        #expect(fireCategory.identifier != heartCategory.identifier)
        #expect(fireCategory.actions.map(\.identifier) == [
            NotificationActionCategory.replyActionIdentifier,
            NotificationActionCategory.reactActionIdentifier,
            NotificationActionCategory.markReadActionIdentifier,
        ])
        let reactAction = fireCategory.actions[1]
        #expect(reactAction.title == L10n.formatted("React %@", "🔥"))
        #expect(reactAction.options.contains(.authenticationRequired))
        #expect(!reactAction.options.contains(.foreground))
        #expect(NotificationActionCategory.isMessageCategory(NotificationActionCategory.message))
        #expect(NotificationActionCategory.isMessageCategory(fireCategory.identifier))
        #expect(NotificationActionCategory.isMessageCategory(heartCategory.identifier))
    }

    @Test func projectionBindsQuickReactionOnlyForRevealedNonReactionMessages() throws {
        let revealed = try #require(LocalNotificationProjection.makePresentation(
            for: actionTestUpdate(),
            previewMode: .senderAndMessage,
            quickReactionEmoji: "🔥"
        ))
        #expect(revealed.categoryIdentifier == NotificationActionCategory.messageWithReaction(emoji: "🔥"))
        #expect(LocalNotificationProjection.quickReactionEmoji(from: revealed.userInfo) == "🔥")

        let senderOnly = try #require(LocalNotificationProjection.makePresentation(
            for: actionTestUpdate(),
            previewMode: .senderOnly,
            quickReactionEmoji: "🔥"
        ))
        #expect(senderOnly.categoryIdentifier == NotificationActionCategory.message)
        #expect(LocalNotificationProjection.quickReactionEmoji(from: senderOnly.userInfo) == nil)

        let generic = try #require(LocalNotificationProjection.makePresentation(
            for: actionTestUpdate(),
            previewMode: .generic,
            quickReactionEmoji: "🔥"
        ))
        #expect(generic.categoryIdentifier == NotificationActionCategory.message)
        #expect(LocalNotificationProjection.quickReactionEmoji(from: generic.userInfo) == nil)

        let reactionUpdate = NotificationUpdateFfi(
            notificationKey: "notif-r",
            conversationKey: "conv-a",
            trigger: .newMessage,
            accountRef: "account-a",
            accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
            groupIdHex: "group-a",
            groupName: "Group A",
            isDm: false,
            isMention: false,
            messageIdHex: "message-r",
            sender: NotificationUserFfi(
                accountIdHex: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                displayName: "Alice",
                pictureUrl: nil
            ),
            receiver: NotificationUserFfi(
                accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
                displayName: "Me",
                pictureUrl: nil
            ),
            previewText: nil,
            reactionEmoji: "👍",
            reactedToPreview: "Hello",
            timestampMs: 1_700_000_000_123,
            isFromSelf: false
        )
        let reactionPresentation = try #require(LocalNotificationProjection.makePresentation(
            for: reactionUpdate,
            previewMode: .senderAndMessage,
            quickReactionEmoji: "🔥"
        ))
        #expect(reactionPresentation.categoryIdentifier == NotificationActionCategory.message)
        #expect(LocalNotificationProjection.quickReactionEmoji(from: reactionPresentation.userInfo) == nil)
    }

    @Test func foregroundBatchSummaryDowngradesQuickReactionCategoryAndStripsEmoji() throws {
        var batch = ForegroundNotificationBatch()
        let first = try #require(LocalNotificationProjection.makePresentation(
            for: actionTestUpdate(messageIdHex: "message-1", previewText: "First"),
            previewMode: .senderAndMessage,
            quickReactionEmoji: "🔥"
        ))
        var secondUpdate = actionTestUpdate(messageIdHex: "message-2", previewText: "Second")
        secondUpdate.notificationKey = "notif-b"
        secondUpdate.timestampMs += 500
        let second = try #require(LocalNotificationProjection.makePresentation(
            for: secondUpdate,
            previewMode: .senderAndMessage,
            quickReactionEmoji: "🔥"
        ))

        let singlePlan = batch.schedule(first, now: 10, previewMode: .senderAndMessage)
        #expect(singlePlan.presentation.categoryIdentifier == NotificationActionCategory.messageWithReaction(emoji: "🔥"))
        #expect(LocalNotificationProjection.quickReactionEmoji(from: singlePlan.presentation.userInfo) == "🔥")

        let summaryPlan = batch.schedule(second, now: 10.5, previewMode: .senderAndMessage)
        #expect(summaryPlan.presentation.categoryIdentifier == NotificationActionCategory.message)
        #expect(LocalNotificationProjection.quickReactionEmoji(from: summaryPlan.presentation.userInfo) == nil)
    }

    @Test func rapidABATogglePreservesFinalEmojiAndRetainsIntermediateCategory() async throws {
        let suiteName = "NotificationQuickReactionABA.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let enteredSecond = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)
        defer { releaseSecond.signal() }
        let releaseResult = Mutex<DispatchTimeoutResult?>(nil)
        let thumbsUpCategoryID = NotificationActionCategory.messageWithReaction(emoji: "👍")
        let pauseOnThumbsUp = Mutex(false)
        let registrationCount = Mutex(0)
        let registeredCategoryIDs = Mutex<[Set<String>]>([])

        let notifications = AppNotifications(
            notificationCategoriesSetter: { categories in
                let ids = Set(categories.map(\.identifier))
                let shouldPause = pauseOnThumbsUp.withLock { armed -> Bool in
                    guard armed, ids.contains(thumbsUpCategoryID) else { return false }
                    armed = false
                    return true
                }
                registrationCount.withLock { $0 += 1 }
                registeredCategoryIDs.withLock { $0.append(ids) }
                if shouldPause {
                    enteredSecond.signal()
                    let waitResult = releaseSecond.wait(timeout: .now() + .seconds(5))
                    releaseResult.withLock { $0 = waitResult }
                }
            },
            quickReactionDefaultsSuiteName: suiteName
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        await notifications.drainNotificationCenterMutations()
        registrationCount.withLock { $0 = 0 }
        registeredCategoryIDs.withLock { $0.removeAll() }

        appState.setQuickReactions(["🔥", "👍"])
        await notifications.drainNotificationCenterMutations()
        #expect(NotificationQuickReactionStore.storedEmoji(defaults: defaults) == "🔥")

        // Toggle 🔥 -> 👍, wait until 👍 is mid-flight on centerMutationQueue, then toggle back to 🔥
        // before 👍 has written to defaults. The third update must NOT short-circuit.
        pauseOnThumbsUp.withLock { $0 = true }
        appState.setQuickReactions(["👍", "🔥"])
        #expect(enteredSecond.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(NotificationQuickReactionStore.storedEmoji(defaults: defaults) == "🔥")

        appState.setQuickReactions(["🔥", "👍"])
        releaseSecond.signal()
        await notifications.drainNotificationCenterMutations()

        #expect(releaseResult.withLock { $0 } == .success)

        #expect(registrationCount.withLock { $0 } == 3)
        #expect(NotificationQuickReactionStore.storedEmoji(defaults: defaults) == "🔥")
        let finalCategories = try #require(registeredCategoryIDs.withLock { $0.last })
        #expect(finalCategories.contains(NotificationActionCategory.messageWithReaction(emoji: "🔥")))
        #expect(finalCategories.contains(NotificationActionCategory.messageWithReaction(emoji: "👍")))

        // Saving the already-current emoji once settled short-circuits cleanly.
        appState.setQuickReactions(["🔥", "👍"])
        await notifications.drainNotificationCenterMutations()
        #expect(registrationCount.withLock { $0 } == 3)

        // Draining before domain wipe prevents a pre-wipe resetQuickReactions() block from
        // resurrecting old registered emojis after removePersistentDomain.
        appState.resetQuickReactions()
        await notifications.drainNotificationCenterMutations()
        notifications.resetScheduledQuickReactionState()
        defaults.removePersistentDomain(forName: suiteName)
        notifications.registerNotificationCategories()
        await notifications.drainNotificationCenterMutations()

        #expect(NotificationQuickReactionStore.storedEmoji(defaults: defaults) == NotificationQuickReactionStore.defaultEmoji)
        #expect(
            NotificationQuickReactionStore.registeredEmojis(defaults: defaults)
                == [NotificationQuickReactionStore.defaultEmoji]
        )
    }

    @Test func evictedQuickReactionEmojiStaysRegisteredWhileReferencedByLiveNotifications() async throws {
        // Round-trip decoding and invalid category rejection.
        for emoji in ["🔥", "❤️", "👨‍👩‍👧‍👦"] {
            let categoryID = NotificationActionCategory.messageWithReaction(emoji: emoji)
            #expect(NotificationActionCategory.quickReactionEmoji(fromCategoryIdentifier: categoryID) == emoji)
        }
        #expect(NotificationActionCategory.quickReactionEmoji(fromCategoryIdentifier: NotificationActionCategory.message) == nil)
        #expect(NotificationActionCategory.quickReactionEmoji(fromCategoryIdentifier: "dm_message_actions_react_zz") == nil)
        #expect(NotificationActionCategory.quickReactionEmoji(fromCategoryIdentifier: "dm_message_actions_react_3a637573746f6d3a") == nil)
        #expect(NotificationActionCategory.quickReactionEmoji(fromCategoryIdentifier: "dm_message_actions_react_\(String(repeating: "61", count: 140))") == nil)
        // Producer rejects values exceeding the 128-byte decoder cap so every stored value round-trips.
        let oversizedEmoji = String(repeating: "👨‍👩‍👧", count: 8)
        #expect(oversizedEmoji.utf8.count > NotificationQuickReactionStore.maxEmojiUTF8Bytes)
        #expect(NotificationQuickReactionStore.validatedEmoji(oversizedEmoji) == nil)
        let validMultiScalar = try #require(NotificationQuickReactionStore.validatedEmoji("👨‍👩‍👧"))
        #expect(
            NotificationActionCategory.quickReactionEmoji(
                fromCategoryIdentifier: NotificationActionCategory.messageWithReaction(emoji: validMultiScalar)
            ) == validMultiScalar
        )

        let suiteName = "NotificationQuickReactionEviction.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fireCategoryID = NotificationActionCategory.messageWithReaction(emoji: "🔥")
        let activeCategoryIDs = Mutex<[String]?>([fireCategoryID, NotificationActionCategory.message, "unrelated_category"])
        let latestCategories = Mutex<Set<UNNotificationCategory>>([])

        let notifications = AppNotifications(
            notificationCategoriesSetter: { categories in
                latestCategories.withLock { $0 = categories }
            },
            activeNotificationCategoryIdentifiersProvider: {
                activeCategoryIDs.withLock { $0 }
            },
            quickReactionDefaultsSuiteName: suiteName
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        await notifications.drainNotificationCenterMutations()

        appState.setQuickReactions(["🔥"])
        await notifications.drainNotificationCenterMutations()

        // Twelve distinct subsequent emojis evict 🔥 from the bounded persisted MRU list.
        let replacementEmojis = ["😂", "👍", "🎉", "🚀", "🙏", "👀", "💯", "😍", "🤯", "🫡", "👏", "🦫"]
        for emoji in replacementEmojis {
            appState.setQuickReactions([emoji])
        }
        await notifications.drainNotificationCenterMutations()

        let persisted = NotificationQuickReactionStore.registeredEmojis(defaults: defaults)
        #expect(persisted.count == NotificationQuickReactionStore.maxRetainedRegisteredEmojis)
        #expect(!persisted.contains("🔥"))

        // While a delivered/pending notification still references 🔥, its category (and all three
        // actions: Reply, React 🔥, Mark as read) remains registered without inflating persisted storage.
        let retainedFireCategory = try #require(
            latestCategories.withLock { $0.first { $0.identifier == fireCategoryID } }
        )
        #expect(retainedFireCategory.actions.map(\.identifier) == [
            NotificationActionCategory.replyActionIdentifier,
            NotificationActionCategory.reactActionIdentifier,
            NotificationActionCategory.markReadActionIdentifier,
        ])

        // An incomplete/timed-out Notification Center lookup (`nil`) preserves previously
        // retained live categories instead of pruning them on a partial result.
        activeCategoryIDs.withLock { $0 = nil }
        notifications.registerNotificationCategories()
        await notifications.drainNotificationCenterMutations()
        #expect(latestCategories.withLock { $0.contains { $0.identifier == fireCategoryID } })

        // Post-erasure registration (`includeLiveNotifications: false`) never resurrects stale
        // categories even if Notification Center has not finished asynchronously flushing them
        // or a subsequent lookup times out.
        activeCategoryIDs.withLock { $0 = [fireCategoryID] }
        notifications.registerNotificationCategories(includeLiveNotifications: false)
        await notifications.drainNotificationCenterMutations()
        #expect(!latestCategories.withLock { $0.contains { $0.identifier == fireCategoryID } })

        activeCategoryIDs.withLock { $0 = nil }
        notifications.registerNotificationCategories()
        await notifications.drainNotificationCenterMutations()
        #expect(!latestCategories.withLock { $0.contains { $0.identifier == fireCategoryID } })

        // Re-enabling a complete live lookup while the notification is still present restores it,
        // and dismissing the notification drops it cleanly on the next complete registration.
        activeCategoryIDs.withLock { $0 = [fireCategoryID] }
        notifications.registerNotificationCategories()
        await notifications.drainNotificationCenterMutations()
        #expect(latestCategories.withLock { $0.contains { $0.identifier == fireCategoryID } })

        activeCategoryIDs.withLock { $0 = [] }
        notifications.registerNotificationCategories()
        await notifications.drainNotificationCenterMutations()

        #expect(!latestCategories.withLock { $0.contains { $0.identifier == fireCategoryID } })

        // Live-notification retention stays strictly capped at `maxLiveNotificationEmojis`.
        let excessLiveCategoryIDs = (0x1F600..<(0x1F600 + NotificationQuickReactionStore.maxLiveNotificationEmojis + 10))
            .compactMap { UnicodeScalar($0).map(String.init) }
            .map(NotificationActionCategory.messageWithReaction(emoji:))
        let boundedLive = NotificationQuickReactionStore.liveNotificationEmojis(
            fromCategoryIdentifiers: excessLiveCategoryIDs
        )
        #expect(boundedLive.count == NotificationQuickReactionStore.maxLiveNotificationEmojis)
    }

    @Test func notificationCategoriesPreserveDeviceSecurityAlongsideQuickReactions() async throws {
        #expect(!NotificationActionCategory.isMessageCategory(NotificationActionCategory.deviceSecuritySignIn))
        #expect(!NotificationActionCategory.isMessageCategory(NotificationActionCategory.deviceSecurityCompromise))
        #expect(NotificationActionCategory.quickReactionEmoji(
            fromCategoryIdentifier: NotificationActionCategory.deviceSecuritySignIn
        ) == nil)
        #expect(NotificationActionCategory.quickReactionEmoji(
            fromCategoryIdentifier: NotificationActionCategory.deviceSecurityCompromise
        ) == nil)

        let suiteName = "NotificationCategoryCoexistence.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let latestCategories = Mutex<Set<UNNotificationCategory>>([])
        let notifications = AppNotifications(
            notificationCategoriesSetter: { categories in
                latestCategories.withLock { $0 = categories }
            },
            activeNotificationCategoryIdentifiersProvider: {
                [
                    NotificationActionCategory.deviceSecuritySignIn,
                    NotificationActionCategory.deviceSecurityCompromise,
                    NotificationActionCategory.messageWithReaction(emoji: "🚀"),
                ]
            },
            quickReactionDefaultsSuiteName: suiteName
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        await notifications.drainNotificationCenterMutations()

        appState.setQuickReactions(["🔥", "👍"])
        await notifications.drainNotificationCenterMutations()

        let registered = latestCategories.withLock { $0 }
        let ids = Set(registered.map(\.identifier))
        #expect(ids.contains(NotificationActionCategory.message))
        #expect(ids.contains(NotificationActionCategory.messageWithReaction(emoji: "🔥")))
        #expect(ids.contains(NotificationActionCategory.messageWithReaction(emoji: "🚀")))
        #expect(ids.contains(NotificationActionCategory.deviceSecuritySignIn))
        #expect(ids.contains(NotificationActionCategory.deviceSecurityCompromise))

        let signInCategory = try #require(
            registered.first { $0.identifier == NotificationActionCategory.deviceSecuritySignIn }
        )
        let compromiseCategory = try #require(
            registered.first { $0.identifier == NotificationActionCategory.deviceSecurityCompromise }
        )
        #expect(signInCategory.actions.isEmpty)
        #expect(compromiseCategory.actions.isEmpty)
        #expect(signInCategory.hiddenPreviewsBodyPlaceholder == L10n.string("Sign-in to review"))
        #expect(compromiseCategory.hiddenPreviewsBodyPlaceholder == L10n.string("Security check needed"))

        // Post-erasure registration drops stale live quick-reaction categories
        // while keeping both device-security categories registered.
        notifications.registerNotificationCategories(includeLiveNotifications: false)
        await notifications.drainNotificationCenterMutations()
        let postErasureIDs = Set(latestCategories.withLock { $0.map(\.identifier) })
        #expect(!postErasureIDs.contains(NotificationActionCategory.messageWithReaction(emoji: "🚀")))
        #expect(postErasureIDs.contains(NotificationActionCategory.deviceSecuritySignIn))
        #expect(postErasureIDs.contains(NotificationActionCategory.deviceSecurityCompromise))
    }
}

private func actionTestUpdate(
    trigger: NotificationTriggerFfi = .newMessage,
    messageIdHex: String? = "message-a",
    previewText: String = "Hello"
) -> NotificationUpdateFfi {
    NotificationUpdateFfi(
        notificationKey: "notif-a",
        conversationKey: "conv-a",
        trigger: trigger,
        accountRef: "account-a",
        accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
        groupIdHex: "group-a",
        groupName: "Group A",
        isDm: false,
        isMention: false,
        messageIdHex: messageIdHex,
        sender: NotificationUserFfi(
            accountIdHex: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            displayName: "Alice",
            pictureUrl: nil
        ),
        receiver: NotificationUserFfi(
            accountIdHex: "1111111111111111111111111111111111111111111111111111111111111111",
            displayName: "Me",
            pictureUrl: nil
        ),
        previewText: previewText,
        reactionEmoji: nil,
        reactedToPreview: nil,
        timestampMs: 1_700_000_000_123,
        isFromSelf: false
    )
}
