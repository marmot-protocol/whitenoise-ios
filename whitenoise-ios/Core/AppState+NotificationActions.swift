import Foundation
import MarmotKit
import UIKit

/// Reserves time for SQLCipher storage closure before UIKit's background
/// expiration fires, refusing to open a new background runtime when the
/// remaining system window cannot fit both work and teardown.
nonisolated enum NotificationActionBackgroundBudget {
    enum Context: Equatable {
        /// A UI scene has reported `.active`.
        case foreground
        /// A UI scene entered `.background` (where UIKit documents
        /// `UIApplication.backgroundTimeRemaining` as a valid countdown).
        case background
        /// Cold UI-less launch (`!sceneHasReportedPhase`), where UIKit does not
        /// guarantee a finite `backgroundTimeRemaining` countdown.
        case coldBackgroundLaunch
    }

    static let storageCloseReserveSeconds: TimeInterval = 6
    static let minimumWorkSeconds: TimeInterval = 1
    /// Conservative cap for cold UI-less launches where UIKit can report
    /// `DBL_MAX` even though the system grants roughly 25–30 seconds total.
    static let coldLaunchMaximumWorkSeconds: TimeInterval = 18

    /// Returns the effective deadline for a notification action, or `nil` when
    /// remaining background time is too short to safely open and close storage.
    static func effectiveDeadline(
        requested: Duration,
        backgroundTimeRemaining: TimeInterval,
        context: Context
    ) -> Duration? {
        let requestedSeconds = durationSeconds(requested)
        guard requestedSeconds > 0 else { return nil }
        switch context {
        case .foreground:
            return requested
        case .background:
            return boundedBackgroundDeadline(
                requested: requested,
                backgroundTimeRemaining: backgroundTimeRemaining
            )
        case .coldBackgroundLaunch:
            let cappedDuration: Duration = coldLaunchMaximumWorkSeconds < requestedSeconds
                ? .seconds(coldLaunchMaximumWorkSeconds)
                : requested
            return boundedBackgroundDeadline(
                requested: cappedDuration,
                backgroundTimeRemaining: backgroundTimeRemaining
            )
        }
    }

    /// True when UIKit reports an unbounded positive `backgroundTimeRemaining`
    /// (`DBL_MAX` / `.greatestFiniteMagnitude` or `.infinity`) rather than a
    /// real countdown.
    static func isUnboundedBackgroundTimeRemaining(_ backgroundTimeRemaining: TimeInterval) -> Bool {
        guard !backgroundTimeRemaining.isNaN, backgroundTimeRemaining > 0 else { return false }
        return !backgroundTimeRemaining.isFinite
            || backgroundTimeRemaining >= TimeInterval.greatestFiniteMagnitude / 2
    }

    /// Clamps `requested` to the remaining background-batch budget before
    /// `cutoff`, or returns `nil` when less than `minimumWorkSeconds` remains.
    static func remainingBackgroundBatchWorkDeadline(
        requested: Duration,
        now: ContinuousClock.Instant,
        cutoff: ContinuousClock.Instant
    ) -> Duration? {
        let remaining = now.duration(to: cutoff)
        guard remaining >= .seconds(minimumWorkSeconds) else { return nil }
        return min(requested, remaining)
    }

    private static func boundedBackgroundDeadline(
        requested: Duration,
        backgroundTimeRemaining: TimeInterval
    ) -> Duration? {
        let requestedSeconds = durationSeconds(requested)
        guard requestedSeconds > 0, !backgroundTimeRemaining.isNaN else { return nil }
        guard backgroundTimeRemaining.isFinite else {
            return backgroundTimeRemaining > 0 ? requested : nil
        }
        // Compare in TimeInterval seconds before calling `Duration.seconds(...)`
        // so `TimeInterval.greatestFiniteMagnitude` never traps on Int64 overflow.
        if backgroundTimeRemaining >= requestedSeconds + storageCloseReserveSeconds {
            return requested
        }
        let availableForWork = backgroundTimeRemaining - storageCloseReserveSeconds
        guard availableForWork >= minimumWorkSeconds else { return nil }
        return .seconds(availableForWork)
    }

    private static func durationSeconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds)
            + TimeInterval(duration.components.attoseconds) / 1e18
    }
}

/// Settles a notification action once: whichever of completion, the deadline
/// or UIKit's background expiration resolves first wins.
@MainActor
final class NotificationActionDeadlineGate {
    enum Outcome: Equatable {
        case completed(succeeded: Bool)
        case expired
    }

    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func resolve(_ outcome: Outcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func wait() async -> Outcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation in
            if let outcome {
                continuation.resume(returning: outcome)
            } else {
                self.continuation = continuation
            }
        }
    }
}

extension AppState {
    /// Executes a notification-action response. Reply and mark-read run against
    /// a runtime leased for the action: the live foreground runtime when the app
    /// is active, or — when it arrives while backgrounded with the runtime
    /// suspended or on a cold UI-less launch — a lease-owned frozen ephemeral
    /// runtime that is shut down when the action completes, leaving the durable
    /// runtime untouched. Either way the work is held open by the same
    /// idempotent UIKit background-task helper the suspension path uses.
    ///
    /// Maximum time a background or cold UI-less notification action holds a
    /// post-close background assertion for Notification Center cleanup and badge
    /// updates after SQLCipher storage has already closed.
    static let notificationActionPostCleanupTimeout: Duration = .seconds(3)

    /// `reply` is what `keepReply(of:)` returned if the action had to wait.
    @MainActor
    func performNotificationAction(
        _ operation: NotificationActionOperation,
        reply: NotificationReply? = nil,
        expectedConversationCleanupGeneration: UInt64? = nil,
        backgroundBatchCutoff: ContinuousClock.Instant? = nil,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        notificationPreviewMode: @escaping @MainActor () -> NotificationPreviewMode = {
            NotificationPreviewStore.mode()
        },
        wallClockSeconds: (@MainActor () -> UInt64)? = nil,
        wallClockDate: @escaping @MainActor () -> Date = Date.init,
        postCleanupTimeout: Duration = AppState.notificationActionPostCleanupTimeout,
        postCleanupSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval = {
            UIApplication.shared.backgroundTimeRemaining
        },
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask = { name, onExpiration in
            BackgroundRuntimeSuspensionTask(name: name, onExpiration: onExpiration)
        }
    ) async {
        let reply = reply ?? keepReply(of: operation)
        await perform(
            operation,
            reply: reply,
            expectedConversationCleanupGeneration: expectedConversationCleanupGeneration,
            backgroundBatchCutoff: backgroundBatchCutoff,
            now: now,
            notificationPreviewMode: notificationPreviewMode,
            wallClockSeconds: wallClockSeconds,
            wallClockDate: wallClockDate,
            postCleanupTimeout: postCleanupTimeout,
            postCleanupSleeper: postCleanupSleeper,
            backgroundTimeRemaining: backgroundTimeRemaining,
            makeBackgroundTask: makeBackgroundTask
        )
        if let reply { await conversationDraftStore.endReply(reply) }
    }

    /// Writes down the reply an action carries. iOS can end the app before the
    /// action has run, or while it waits for the one before it.
    @MainActor
    func keepReply(of operation: NotificationActionOperation) -> NotificationReply? {
        guard !blocksAccountWork else { return nil }
        switch operation {
        case .reply(let route, let text), .rejectedReply(let route, let text):
            return conversationDraftStore.beginReply(text, accountRef: route.accountRef, groupIdHex: route.groupIdHex)
        case .openChat, .react, .markRead:
            return nil
        }
    }

    private struct NotificationActionReadCleanup {
        let messageIdHex: String
        let conversationStillHasUnread: Bool?
        let readCommittedAt: Date
        let expectedMessageArrivalGeneration: UInt64
    }

    private enum NotificationReactionPostAction {
        case silentReject(
            accountIdHexes: Set<String>,
            accountRefs: Set<String>,
            baselineAccountRevision: UInt64
        )
        case previewBlocked
        case published(readCleanup: NotificationActionReadCleanup?)
    }

    @MainActor
    private func runBoundedPostActionCleanup(
        backgroundBatchCutoff: ContinuousClock.Instant?,
        now: @escaping @MainActor () -> ContinuousClock.Instant,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval,
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask,
        cleanup: @escaping @MainActor () async -> Void
    ) async {
        // Active foreground scene: keep Notification Center cleanup and badge
        // updates asynchronous so a stalled system callback never delays the
        // notification-action queue.
        if hasReportedActiveScene {
            Task { @MainActor in
                await cleanup()
            }
            return
        }
        // Background / cold UI-less wake: storage has already closed. Hold a
        // short bounded background assertion so healthy Notification Center
        // cleanup and badge writes complete before iOS suspends the process,
        // without ever reopening the runtime or reporting a second failure.
        let gate = NotificationActionDeadlineGate()
        let backgroundTask = makeBackgroundTask("Notification action cleanup") {
            gate.resolve(.expired)
        }
        let budgetContext: NotificationActionBackgroundBudget.Context =
            sceneHasReportedPhase ? .background : .coldBackgroundLaunch
        let remainingBackgroundTime = backgroundTimeRemaining()
        let usesSharedFallbackCutoff = budgetContext == .coldBackgroundLaunch
            || (budgetContext == .background
                && NotificationActionBackgroundBudget.isUnboundedBackgroundTimeRemaining(
                    remainingBackgroundTime
                ))
        let requestedTimeout: Duration? = if usesSharedFallbackCutoff, let backgroundBatchCutoff {
            NotificationActionBackgroundBudget.remainingBackgroundBatchWorkDeadline(
                requested: timeout,
                now: now(),
                cutoff: backgroundBatchCutoff
            )
        } else {
            timeout
        }
        guard backgroundTask.isActive,
              let requestedTimeout,
              let effectiveTimeout = NotificationActionBackgroundBudget.effectiveDeadline(
                  requested: requestedTimeout,
                  backgroundTimeRemaining: remainingBackgroundTime,
                  context: budgetContext
              )
        else {
            backgroundTask.endIfNeeded()
            return
        }
        let cleanupTask = Task { @MainActor [weak self] in
            await cleanup()
            await self?.notifications.drainApplicationBadgeUpdates()
            gate.resolve(.completed(succeeded: true))
        }
        let timeoutTask = Task { @MainActor in
            do {
                try await sleeper(effectiveTimeout)
                gate.resolve(.expired)
            } catch {
                // Cleanup completed before the bounded post-close window expired.
            }
        }
        switch await gate.wait() {
        case .completed:
            break
        case .expired:
            cleanupTask.cancel()
        }
        timeoutTask.cancel()
        backgroundTask.endIfNeeded()
    }

    @MainActor
    private func scheduleNotificationActionReadCleanup(
        route: LocalNotificationRoute,
        accountIdHex: String? = nil,
        expectedConversationCleanupGeneration: UInt64,
        readCleanup: NotificationActionReadCleanup?,
        backgroundBatchCutoff: ContinuousClock.Instant?,
        now: @escaping @MainActor () -> ContinuousClock.Instant,
        postCleanupTimeout: Duration,
        postCleanupSleeper: @escaping @Sendable (Duration) async throws -> Void,
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval,
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask
    ) async {
        // Exact-action fallback runs synchronously on `centerMutationQueue`
        // without blocking on Notification Center's async listing callback.
        notifications.removeDeliveredNotification(identifier: route.notificationKey)
        let notifications = notifications
        let canReconcile: @MainActor () -> Bool = { [weak self] in
            guard let self, !self.blocksAccountWork else { return false }
            let resolvedAccountIdHex = accountIdHex
                ?? self.accounts.first(where: { $0.label == route.accountRef })?.accountIdHex
            guard !self.isAccountUnlinked(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef
            ) else { return false }
            return self.notifications.conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            ) == expectedConversationCleanupGeneration
        }
        await runBoundedPostActionCleanup(
            backgroundBatchCutoff: backgroundBatchCutoff,
            now: now,
            timeout: postCleanupTimeout,
            sleeper: postCleanupSleeper,
            backgroundTimeRemaining: backgroundTimeRemaining,
            makeBackgroundTask: makeBackgroundTask
        ) {
            if let readCleanup, canReconcile() {
                await notifications.reconcileDeliveredNotificationsAfterRead(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex,
                    readMessageIdHexes: [readCleanup.messageIdHex],
                    conversationStillHasUnread: readCleanup.conversationStillHasUnread,
                    deliveredAtOrBefore: readCleanup.readCommittedAt,
                    expectedMessageArrivalGeneration: readCleanup.expectedMessageArrivalGeneration,
                    shouldRemoveDeliveredNotifications: canReconcile
                )
            }
            await notifications.drainNotificationCenterMutations()
        }
    }

    @MainActor
    private func scheduleNotificationActionRejectedAccountCleanup(
        route: LocalNotificationRoute,
        accountIdHexes: Set<String>,
        accountRefs: Set<String>,
        baselineAccountRevision: UInt64,
        backgroundBatchCutoff: ContinuousClock.Instant?,
        now: @escaping @MainActor () -> ContinuousClock.Instant,
        postCleanupTimeout: Duration,
        postCleanupSleeper: @escaping @Sendable (Duration) async throws -> Void,
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval,
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask
    ) async {
        notifications.removeDeliveredNotification(identifier: route.notificationKey)
        let notifications = notifications
        await runBoundedPostActionCleanup(
            backgroundBatchCutoff: backgroundBatchCutoff,
            now: now,
            timeout: postCleanupTimeout,
            sleeper: postCleanupSleeper,
            backgroundTimeRemaining: backgroundTimeRemaining,
            makeBackgroundTask: makeBackgroundTask
        ) { [weak self] in
            guard let self, !self.blocksAccountWork else { return }
            await notifications.removeNotifications(
                forAccountIdHexes: accountIdHexes,
                accountRefs: accountRefs,
                shouldRemoveNotifications: { [weak self] in
                    guard let self, !self.blocksAccountWork else { return false }
                    // Only a target-specific change making a rejected account
                    // eligible after the rejection read can veto the sweep;
                    // stale pre-suspension entries or unrelated account edits
                    // must never suppress cleanup.
                    let anyTargetReactivated = self.accounts.contains { account in
                        guard NotificationReactionEligibility.isAccountEligible(account),
                              !self.isAccountUnlinked(
                                  accountIdHex: account.accountIdHex,
                                  accountRef: account.label
                              )
                        else { return false }
                        let matchesTarget = accountIdHexes.contains(account.accountIdHex.lowercased())
                            || accountRefs.contains(account.label)
                        guard matchesTarget else { return false }
                        return self.accountStore.hasAccountChanged(
                            accountIdHex: account.accountIdHex,
                            accountRef: account.label,
                            since: baselineAccountRevision
                        )
                    }
                    return !anyTargetReactivated
                }
            )
        }
    }

    @MainActor
    private func perform(
        _ operation: NotificationActionOperation,
        reply: NotificationReply?,
        expectedConversationCleanupGeneration: UInt64?,
        backgroundBatchCutoff: ContinuousClock.Instant?,
        now: @escaping @MainActor () -> ContinuousClock.Instant,
        notificationPreviewMode: @escaping @MainActor () -> NotificationPreviewMode,
        wallClockSeconds: (@MainActor () -> UInt64)?,
        wallClockDate: @escaping @MainActor () -> Date,
        postCleanupTimeout: Duration,
        postCleanupSleeper: @escaping @Sendable (Duration) async throws -> Void,
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval,
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask
    ) async {
        guard !blocksAccountWork else { return }
        let cleanupGeneration = expectedConversationCleanupGeneration
            ?? notifications.conversationCleanupGeneration(for: operation)
        let resolvedWallClockSeconds: @MainActor () -> UInt64 = wallClockSeconds ?? {
            UInt64(max(0, wallClockDate().timeIntervalSince1970))
        }
        let resolvedReadCutoffDate: @MainActor () -> Date = {
            if let wallClockSeconds {
                return Date(timeIntervalSince1970: TimeInterval(wallClockSeconds()))
            }
            return wallClockDate()
        }
        switch operation {
        case .openChat(let route):
            presentNotification(route: route)
        case .reply(let route, let text):
            guard let reply else { return }
            var replyCommitted = false
            var readCleanup: NotificationActionReadCleanup?
            await runNotificationAction(
                route: route,
                failureTitle: L10n.string("Reply not sent"),
                expectedConversationCleanupGeneration: cleanupGeneration,
                backgroundBatchCutoff: backgroundBatchCutoff,
                now: now,
                backgroundTimeRemaining: backgroundTimeRemaining,
                makeBackgroundTask: makeBackgroundTask
            ) { [conversationDraftStore] client, markSucceeded in
                do {
                    _ = try await client.sendTextWithClientToken(
                        accountRef: route.accountRef,
                        groupIdHex: route.groupIdHex,
                        text: text,
                        clientToken: reply.clientToken
                    )
                } catch MarmotKitError.UnknownAccount {
                    conversationDraftStore.forgetReply(reply)
                    throw NotificationActionError.replyRejected
                }
                conversationDraftStore.forgetReply(reply)
                try await client.waitForSendAttempt(
                    accountRef: route.accountRef, groupIdHex: route.groupIdHex, clientToken: reply.clientToken)
                markSucceeded()
                replyCommitted = true
                // Replying implies the notified message was read. Best-effort:
                // a failed or timed-out follow-up must not report the delivered
                // reply as failed.
                if let messageIdHex = route.messageIdHex, !messageIdHex.isEmpty {
                    // The read cursor only advances for an initialized chat —
                    // the conversation screen normally does this on open.
                    _ = try? await client.initializeChatReadState(
                        accountRef: route.accountRef,
                        groupIdHex: route.groupIdHex
                    )
                    let results = await client.markTimelineMessagesRead(
                        accountRef: route.accountRef,
                        groupIdHex: route.groupIdHex,
                        messageIdHexes: [messageIdHex]
                    )
                    if results.contains(where: \.succeeded) {
                        readCleanup = NotificationActionReadCleanup(
                            messageIdHex: messageIdHex,
                            conversationStillHasUnread: results.compactMap(\.row).last?.hasUnread,
                            readCommittedAt: resolvedReadCutoffDate(),
                            expectedMessageArrivalGeneration: self.notifications.messageNotificationArrivalGeneration(
                                accountRef: route.accountRef,
                                groupIdHex: route.groupIdHex
                            )
                        )
                    }
                }
                await self.refreshAccountUnreadSummaries(using: client, awaitBadgeWrite: false)
            }
            if replyCommitted, !blocksAccountWork {
                await scheduleNotificationActionReadCleanup(
                    route: route,
                    expectedConversationCleanupGeneration: cleanupGeneration,
                    readCleanup: readCleanup,
                    backgroundBatchCutoff: backgroundBatchCutoff,
                    now: now,
                    postCleanupTimeout: postCleanupTimeout,
                    postCleanupSleeper: postCleanupSleeper,
                    backgroundTimeRemaining: backgroundTimeRemaining,
                    makeBackgroundTask: makeBackgroundTask
                )
            }
        case .rejectedReply(let route, _):
            let notice = ConversationSendRecovery.notice(for: .text, restored: true)
            await notifications.presentNotificationActionFailure(
                title: notice.title,
                body: notice.message,
                route: route,
                expectedConversationCleanupGeneration: cleanupGeneration
            )
        case .react(let route, let expectedAccountIdHex, let messageIdHex, let emoji):
            guard !isAccountUnlinked(
                accountIdHex: expectedAccountIdHex,
                accountRef: route.accountRef
            ) else { return }
            guard let safeEmoji = NotificationQuickReactionStore.validatedEmoji(emoji) else {
                return
            }
            guard notificationPreviewMode().revealsMessageContent else {
                await notifications.presentNotificationActionFailure(
                    title: L10n.string("Couldn't react"),
                    body: L10n.string("Open the chat to react."),
                    route: route,
                    accountIdHex: expectedAccountIdHex,
                    expectedConversationCleanupGeneration: cleanupGeneration
                )
                return
            }
            var postAction: NotificationReactionPostAction?
            await runNotificationAction(
                route: route,
                accountIdHex: expectedAccountIdHex,
                failureTitle: L10n.string("Couldn't react"),
                expectedConversationCleanupGeneration: cleanupGeneration,
                backgroundBatchCutoff: backgroundBatchCutoff,
                now: now,
                backgroundTimeRemaining: backgroundTimeRemaining,
                makeBackgroundTask: makeBackgroundTask
            ) { client, markSucceeded in
                let baselineAccountRevision = self.accountStore.accountsRevision
                let accounts = try await client.listAccounts()
                guard let account = accounts.first(where: { $0.label == route.accountRef }) else {
                    let missingIds: Set<String> = expectedAccountIdHex.flatMap {
                        $0.isEmpty ? nil : [$0.lowercased()]
                    } ?? []
                    postAction = .silentReject(
                        accountIdHexes: missingIds,
                        accountRefs: [route.accountRef],
                        baselineAccountRevision: baselineAccountRevision
                    )
                    markSucceeded()
                    return
                }
                if let expectedAccountIdHex,
                   !expectedAccountIdHex.isEmpty,
                   account.accountIdHex.caseInsensitiveCompare(expectedAccountIdHex) != .orderedSame {
                    postAction = .silentReject(
                        accountIdHexes: [expectedAccountIdHex.lowercased()],
                        accountRefs: [],
                        baselineAccountRevision: baselineAccountRevision
                    )
                    markSucceeded()
                    return
                }
                guard NotificationReactionEligibility.isAccountEligible(account),
                      !self.isAccountUnlinked(
                          accountIdHex: account.accountIdHex,
                          accountRef: route.accountRef
                      )
                else {
                    postAction = .silentReject(
                        accountIdHexes: [account.accountIdHex.lowercased()],
                        accountRefs: [route.accountRef],
                        baselineAccountRevision: baselineAccountRevision
                    )
                    markSucceeded()
                    return
                }
                guard let row = try await client.chatListRow(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex
                ), NotificationReactionEligibility.isChatEligible(row) else {
                    throw NotificationActionError.targetUnavailable
                }
                let blockedUsers = try await client.getBlockedUsers(accountRef: route.accountRef)
                let blockedSenders = Set(blockedUsers.map { $0.publicKey.lowercased() })
                let outcome = try await Self.executeNotificationReaction(
                    accountIdHex: account.accountIdHex,
                    emoji: safeEmoji,
                    blockedSenders: blockedSenders,
                    notificationPreviewMode: notificationPreviewMode,
                    wallClockSeconds: resolvedWallClockSeconds,
                    loadTarget: {
                        try await client.findTimelineMessage(
                            accountRef: route.accountRef,
                            groupIdHex: route.groupIdHex,
                            messageIdHex: messageIdHex
                        )
                    },
                    loadReactions: {
                        try await client.messageReactions(
                            accountRef: route.accountRef,
                            groupIdHex: route.groupIdHex,
                            messageIdHex: messageIdHex
                        )
                    },
                    publishReaction: {
                        _ = try await client.reactToMessage(
                            accountRef: route.accountRef,
                            groupIdHex: route.groupIdHex,
                            targetMessageId: messageIdHex,
                            emoji: safeEmoji
                        )
                    }
                )
                if outcome == .previewBlocked {
                    postAction = .previewBlocked
                    markSucceeded()
                    return
                }
                markSucceeded()
                postAction = .published(readCleanup: nil)
                // Acknowledging a message with a reaction implies it was read.
                // Best-effort follow-up so a delivered reaction is never reported failed.
                _ = try? await client.initializeChatReadState(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex
                )
                let results = await client.markTimelineMessagesRead(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex,
                    messageIdHexes: [messageIdHex]
                )
                if results.contains(where: \.succeeded) {
                    postAction = .published(
                        readCleanup: NotificationActionReadCleanup(
                            messageIdHex: messageIdHex,
                            conversationStillHasUnread: results.compactMap(\.row).last?.hasUnread,
                            readCommittedAt: resolvedReadCutoffDate(),
                            expectedMessageArrivalGeneration: self.notifications.messageNotificationArrivalGeneration(
                                accountRef: route.accountRef,
                                groupIdHex: route.groupIdHex
                            )
                        )
                    )
                }
                await self.refreshAccountUnreadSummaries(using: client, awaitBadgeWrite: false)
            }
            guard !blocksAccountWork, let postAction else { return }
            switch postAction {
            case .silentReject(let accountIdHexes, let accountRefs, let baselineAccountRevision):
                await scheduleNotificationActionRejectedAccountCleanup(
                    route: route,
                    accountIdHexes: accountIdHexes,
                    accountRefs: accountRefs,
                    baselineAccountRevision: baselineAccountRevision,
                    backgroundBatchCutoff: backgroundBatchCutoff,
                    now: now,
                    postCleanupTimeout: postCleanupTimeout,
                    postCleanupSleeper: postCleanupSleeper,
                    backgroundTimeRemaining: backgroundTimeRemaining,
                    makeBackgroundTask: makeBackgroundTask
                )
            case .previewBlocked:
                await notifications.presentNotificationActionFailure(
                    title: L10n.string("Couldn't react"),
                    body: L10n.string("Open the chat to react."),
                    route: route,
                    accountIdHex: expectedAccountIdHex,
                    expectedConversationCleanupGeneration: cleanupGeneration
                )
            case .published(let readCleanup):
                await scheduleNotificationActionReadCleanup(
                    route: route,
                    accountIdHex: expectedAccountIdHex,
                    expectedConversationCleanupGeneration: cleanupGeneration,
                    readCleanup: readCleanup,
                    backgroundBatchCutoff: backgroundBatchCutoff,
                    now: now,
                    postCleanupTimeout: postCleanupTimeout,
                    postCleanupSleeper: postCleanupSleeper,
                    backgroundTimeRemaining: backgroundTimeRemaining,
                    makeBackgroundTask: makeBackgroundTask
                )
            }
        case .markRead(let route, let messageIdHex):
            var readCleanup: NotificationActionReadCleanup?
            await runNotificationAction(
                route: route,
                failureTitle: L10n.string("Couldn't mark as read"),
                expectedConversationCleanupGeneration: cleanupGeneration,
                backgroundBatchCutoff: backgroundBatchCutoff,
                now: now,
                backgroundTimeRemaining: backgroundTimeRemaining,
                makeBackgroundTask: makeBackgroundTask
            ) { client, markSucceeded in
                // The read cursor only advances for an initialized chat — the
                // conversation screen normally does this on open.
                _ = try? await client.initializeChatReadState(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex
                )
                let results = await client.markTimelineMessagesRead(
                    accountRef: route.accountRef,
                    groupIdHex: route.groupIdHex,
                    messageIdHexes: [messageIdHex]
                )
                guard results.contains(where: \.succeeded) else {
                    throw NotificationActionError.markReadFailed
                }
                markSucceeded()
                readCleanup = NotificationActionReadCleanup(
                    messageIdHex: messageIdHex,
                    conversationStillHasUnread: results.compactMap(\.row).last?.hasUnread,
                    readCommittedAt: resolvedReadCutoffDate(),
                    expectedMessageArrivalGeneration: self.notifications.messageNotificationArrivalGeneration(
                        accountRef: route.accountRef,
                        groupIdHex: route.groupIdHex
                    )
                )
                await self.refreshAccountUnreadSummaries(using: client, awaitBadgeWrite: false)
            }
            if let readCleanup, !blocksAccountWork {
                await scheduleNotificationActionReadCleanup(
                    route: route,
                    expectedConversationCleanupGeneration: cleanupGeneration,
                    readCleanup: readCleanup,
                    backgroundBatchCutoff: backgroundBatchCutoff,
                    now: now,
                    postCleanupTimeout: postCleanupTimeout,
                    postCleanupSleeper: postCleanupSleeper,
                    backgroundTimeRemaining: backgroundTimeRemaining,
                    makeBackgroundTask: makeBackgroundTask
                )
            }
        }
    }

    enum NotificationReactionPublishOutcome: Equatable {
        case published
        case previewBlocked
    }

    @MainActor
    static func executeNotificationReaction(
        accountIdHex: String,
        emoji: String,
        blockedSenders: Set<String>,
        notificationPreviewMode: @MainActor () -> NotificationPreviewMode,
        wallClockSeconds: @MainActor () -> UInt64,
        loadTarget: () async throws -> TimelineMessageRecordFfi?,
        loadReactions: () async throws -> [TimelineUserReactionFfi],
        publishReaction: () async throws -> Void
    ) async throws -> NotificationReactionPublishOutcome {
        guard let target = try await loadTarget(),
              NotificationReactionEligibility.isMessageEligible(
                  target,
                  nowSeconds: wallClockSeconds(),
                  blockedSenders: blockedSenders
              )
        else {
            throw NotificationActionError.targetUnavailable
        }
        let existingReactions = try await loadReactions()
        guard notificationPreviewMode().revealsMessageContent else {
            return .previewBlocked
        }
        guard NotificationReactionEligibility.isMessageEligible(
            target,
            nowSeconds: wallClockSeconds(),
            blockedSenders: blockedSenders
        ) else {
            throw NotificationActionError.targetUnavailable
        }
        try Task.checkCancellation()
        if !NotificationReactionEligibility.alreadyReacted(
            existingReactions,
            accountIdHex: accountIdHex,
            emoji: emoji
        ) {
            try await publishReaction()
        }
        return .published
    }

    @MainActor
    func runNotificationAction(
        route: LocalNotificationRoute,
        accountIdHex: String? = nil,
        failureTitle: String,
        expectedConversationCleanupGeneration: UInt64? = nil,
        deadline: Duration = .seconds(20),
        backgroundBatchCutoff: ContinuousClock.Instant? = nil,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        deadlineSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        backgroundTimeRemaining: @escaping @MainActor () -> TimeInterval = {
            UIApplication.shared.backgroundTimeRemaining
        },
        makeBackgroundTask: @MainActor (
            _ name: String,
            _ onExpiration: @escaping @MainActor () -> Void
        ) -> BackgroundRuntimeSuspensionTask = { name, onExpiration in
            BackgroundRuntimeSuspensionTask(name: name, onExpiration: onExpiration)
        },
        perform: @escaping @MainActor (MarmotClient, @escaping @MainActor () -> Void) async throws -> Void
    ) async {
        guard !blocksAccountWork else { return }
        let actionID = UUID()
        let actionStartedAt = now()
        let cleanupGeneration = expectedConversationCleanupGeneration
            ?? notifications.conversationCleanupGeneration(
                accountIdHex: accountIdHex
                    ?? accounts.first(where: { $0.label == route.accountRef })?.accountIdHex,
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            )
        let gate = NotificationActionDeadlineGate()
        let backgroundTask = makeBackgroundTask("Notification action") {
            gate.resolve(.expired)
        }
        // Only a UI scene that has actually reported `.active` may proceed
        // without a background assertion; on a cold UI-less launch
        // `isAppSceneActive` still holds its optimistic initial `true` while
        // `sceneHasReportedPhase` is false.
        let budgetContext: NotificationActionBackgroundBudget.Context = if !sceneHasReportedPhase {
            .coldBackgroundLaunch
        } else if hasReportedActiveScene {
            .foreground
        } else {
            .background
        }
        let remainingBackgroundTime = backgroundTimeRemaining()
        let usesSharedFallbackCutoff = budgetContext == .coldBackgroundLaunch
            || (budgetContext == .background
                && NotificationActionBackgroundBudget.isUnboundedBackgroundTimeRemaining(
                    remainingBackgroundTime
                ))
        let requestedDeadline: Duration? = if usesSharedFallbackCutoff,
                                              let backgroundBatchCutoff {
            NotificationActionBackgroundBudget.remainingBackgroundBatchWorkDeadline(
                requested: deadline,
                now: actionStartedAt,
                cutoff: backgroundBatchCutoff
            )
        } else {
            deadline
        }
        guard budgetContext == .foreground || backgroundTask.isActive,
              let requestedDeadline,
              let effectiveDeadline = NotificationActionBackgroundBudget.effectiveDeadline(
                  requested: requestedDeadline,
                  backgroundTimeRemaining: remainingBackgroundTime,
                  context: budgetContext
              )
        else {
            backgroundTask.endIfNeeded()
            await notifications.presentNotificationActionFailure(
                title: failureTitle,
                body: L10n.string("Open the chat to try again."),
                route: route,
                accountIdHex: accountIdHex,
                expectedConversationCleanupGeneration: cleanupGeneration
            )
            return
        }
        // Record operation success as soon as the core mutation commits (and
        // before runtime teardown) so a deadline firing during post-mutation
        // follow-up or cold storage close drains cleanly without falsely
        // reporting "Reply not sent" after a delivered reply.
        var performSucceeded = false
        let actionTask = Task { @MainActor [weak self] in
            guard let self else {
                gate.resolve(.completed(succeeded: false))
                return
            }
            await self.runNotificationActionAgainstRuntime(
                actionID: actionID,
                markSucceeded: { performSucceeded = true },
                perform: perform
            )
            gate.resolve(.completed(succeeded: performSucceeded))
        }
        func makeDeadlineTask(for duration: Duration) -> Task<Void, Never> {
            Task { @MainActor in
                do {
                    try await deadlineSleeper(duration)
                    gate.resolve(.expired)
                } catch {
                    // Normal completion or budget tightening cancels the deadline.
                }
            }
        }
        var currentDeadlineInstant = actionStartedAt.advanced(by: effectiveDeadline)
        var deadlineTask = makeDeadlineTask(for: effectiveDeadline)
        // If the app enters `.background` while the action is running (e.g.
        // with an invalid foreground assertion or a short background grant),
        // re-evaluate against UIKit's now-valid `backgroundTimeRemaining` so
        // SQLCipher closes proactively before UIKit suspends the process.
        // Tightening is strictly monotonic: never extend an already-tighter
        // deadline (such as the cold-launch cap).
        runtimeLifecycle.setNotificationActionBackgroundEntryHandler(actionID: actionID) {
            guard backgroundTask.isActive else {
                deadlineTask.cancel()
                gate.resolve(.expired)
                return
            }
            let currentInstant = now()
            let remainingCurrent = currentInstant.duration(to: currentDeadlineInstant)
            guard remainingCurrent > .zero,
                  let tightenedDeadline = NotificationActionBackgroundBudget.effectiveDeadline(
                      requested: remainingCurrent,
                      backgroundTimeRemaining: backgroundTimeRemaining(),
                      context: .background
                  )
            else {
                deadlineTask.cancel()
                gate.resolve(.expired)
                return
            }
            let candidateInstant = currentInstant.advanced(by: tightenedDeadline)
            guard candidateInstant < currentDeadlineInstant else { return }
            currentDeadlineInstant = candidateInstant
            deadlineTask.cancel()
            deadlineTask = makeDeadlineTask(for: tightenedDeadline)
        }
        defer {
            runtimeLifecycle.clearNotificationActionBackgroundEntryHandler(actionID: actionID)
        }
        let succeeded: Bool
        switch await gate.wait() {
        case .completed(let actionSucceeded):
            succeeded = actionSucceeded
        case .expired:
            actionTask.cancel()
            await runtimeLifecycle.expireActiveNotificationAction(actionID: actionID)
            succeeded = performSucceeded
        }
        deadlineTask.cancel()
        backgroundTask.endIfNeeded()

        if !succeeded, !blocksAccountWork {
            await notifications.presentNotificationActionFailure(
                title: failureTitle,
                body: L10n.string("Open the chat to try again."),
                route: route,
                accountIdHex: accountIdHex,
                expectedConversationCleanupGeneration: cleanupGeneration
            )
        }
    }

    @MainActor
    private func runNotificationActionAgainstRuntime(
        actionID: UUID,
        markSucceeded: @escaping @MainActor () -> Void,
        perform: @MainActor (MarmotClient, @escaping @MainActor () -> Void) async throws -> Void
    ) async {
        guard !blocksAccountWork else { return }
        do {
            let lease = try await runtimeLifecycle.startRuntimeForNotificationAction(actionID: actionID)
            do {
                try await perform(lease.client, markSucceeded)
                markSucceeded()
            } catch {
                // `performSucceeded` already reflects whether the core mutation committed.
            }
            await runtimeLifecycle.suspendRuntimeAfterNotificationAction(lease)
        } catch {
            // Runtime could not be leased; `performSucceeded` remains false.
        }
    }
}
