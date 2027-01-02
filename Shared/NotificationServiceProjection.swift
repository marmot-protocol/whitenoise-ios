import Foundation
import MarmotKit

nonisolated enum NotificationServiceRenderDecision: Equatable {
    case decorate(LocalNotificationPresentation, additionalPresentations: [LocalNotificationPresentation])
    /// Every presentable record in the wake belongs to a muted chat. The alert
    /// that woke the extension must still be delivered, but with generic
    /// content and no banner or sound.
    case deliverQuietly
    case fallback

    var diagnosticOutcome: NotificationServiceDiagnosticOutcome {
        switch self {
        case .decorate:
            .decorated
        case .deliverQuietly:
            .quiet
        case .fallback:
            .fallback
        }
    }
}

nonisolated enum NotificationServiceDiagnosticStage: String, Codable, Equatable {
    case received
    case runtimeCreated
    case runtimeStarted
    case collectionCompleted
    case rendered
}

nonisolated enum NotificationServiceDiagnosticOutcome: String, Codable, Equatable {
    case decorated
    case quiet
    case fallback
    case failed
    case runtimeOwnershipContention
    case replaced
    case expired
}

nonisolated enum NotificationServiceTimeoutPolicy {
    /// Leaves enough of the system-owned NSE window to stop workers and close
    /// SQLite before iOS is allowed to suspend the extension.
    static let proactiveExpirationDelay: Duration = .seconds(18)
    /// Explicit grace floor for `collectNotificationsAfterWake` when the wake
    /// already spent almost all of its proactive budget draining a prior
    /// runtime or starting up, so MDK can still drain already-queued local
    /// records (capped by `configuredMaxWaitMs`).
    static let minimumCollectionWaitMs: UInt32 = 250
    /// Minimum remaining proactive budget required before starting the optional
    /// aggregate SQLite badge scan, leaving margin for terminal storage closure.
    static let minimumBadgeScanRemainingBudget: Duration = .seconds(6)
    /// Bounded backoff when `makeRuntime()` briefly contends with the main
    /// app's background suspension drain releasing `.marmot-runtime.lock`.
    static let runtimeOwnershipContentionRetryDelays: [Duration] = [
        .milliseconds(100),
        .milliseconds(200),
        .milliseconds(400),
        .milliseconds(800),
    ]
    /// Minimum remaining proactive budget that must survive after a contention
    /// backoff sleep so the wake still has room to start, collect, and close.
    static let minimumContentionRetryRemainingBudget: Duration = .seconds(1)

    static func canRetryRuntimeOwnershipContention(
        delay: Duration,
        proactiveBudget: Duration,
        elapsed: Duration
    ) -> Bool {
        proactiveBudget - elapsed > delay + minimumContentionRetryRemainingBudget
    }

    /// Bounds `collectNotificationsAfterWake`'s wait window to what remains of
    /// `proactiveBudget` after prior-runtime draining and runtime startup,
    /// preserving the explicit `minimumCollectionWaitMs` grace floor.
    static func effectiveCollectionWaitMs(
        configuredMaxWaitMs: UInt32,
        proactiveBudget: Duration = proactiveExpirationDelay,
        elapsed: Duration
    ) -> UInt32 {
        let remaining = max(.zero, proactiveBudget - elapsed)
        let remainingMs = remaining / .milliseconds(1)
        let boundedRemaining = UInt32(
            max(Double(minimumCollectionWaitMs), min(Double(UInt32.max), remainingMs.rounded(.down)))
        )
        return min(configuredMaxWaitMs, boundedRemaining)
    }
}

nonisolated enum NotificationServiceSettingsReadPolicy {
    static func localNotificationsEnabled(readSetting: () throws -> Bool) -> Bool {
        do {
            return try readSetting()
        } catch {
            return true
        }
    }

    // `decision` invokes the `localNotificationsEnabled` predicate once per
    // record while filtering. The NSE's underlying predicate is a synchronous
    // `marmot.notificationSettings(accountRef:)` FFI read + decode, so an offline
    // backlog of N records issues N FFI reads inside the extension's tight (~8 s)
    // wake budget even though distinct accounts are typically 1–2. Wrap the read
    // so each distinct `accountRef` is resolved at most once per wake. The
    // predicate runs single-threaded on the NSE's MainActor while `decision`
    // filters synchronously, so a captured plain dictionary needs no locking.
    static func memoizingLocalNotificationsEnabled(
        read: @escaping (String) -> Bool
    ) -> (String) -> Bool {
        var cache: [String: Bool] = [:]
        return { accountRef in
            if let cached = cache[accountRef] {
                return cached
            }
            let resolved = read(accountRef)
            cache[accountRef] = resolved
            return resolved
        }
    }
}

/// Runs the NSE's synchronous storage projections away from its MainActor so
/// `serviceExtensionTimeWillExpire()` can begin terminal cleanup even if a
/// SQLite read is slow. Only small Sendable values cross back to the extension.
nonisolated enum NotificationServiceStorageReader {
    static func applicationBadgeCount(marmot: Marmot) async -> Int? {
        await applicationBadgeCount(
            readAccounts: { try marmot.listAccounts() },
            readSummaries: { try marmot.accountUnreadSummary() }
        )
    }

    static func applicationBadgeCount(
        readAccounts: @escaping @Sendable () throws -> [AccountSummaryFfi],
        readSummaries: @escaping @Sendable () throws -> [AccountUnreadFfi]
    ) async -> Int? {
        await offMain {
            guard let accounts = try? readAccounts(),
                  let summaries = try? readSummaries()
            else { return nil }
            return ApplicationBadgeCountProjection.count(for: summaries, accounts: accounts)
        }
    }

    static func localNotificationsEnabled(
        marmot: Marmot,
        accountRefs: Set<String>
    ) async -> [String: Bool] {
        await offMain {
            var settings: [String: Bool] = [:]
            for accountRef in accountRefs {
                guard !Task.isCancelled else { break }
                settings[accountRef] = NotificationServiceSettingsReadPolicy
                    .localNotificationsEnabled {
                        try marmot.notificationSettings(
                            accountRef: accountRef
                        ).localNotificationsEnabled
                    }
            }
            return settings
        }
    }

    static func archivedChatKeys(
        marmot: Marmot,
        accountRefs: Set<String>
    ) async -> Set<String> {
        await offMain {
            var rowsByAccountRef: [String: [ChatListRowFfi]] = [:]
            for accountRef in accountRefs {
                guard !Task.isCancelled else { break }
                rowsByAccountRef[accountRef] =
                    (try? marmot.chatList(accountRef: accountRef, includeArchived: true)) ?? []
            }
            return NotificationServiceProjection.archivedChatKeys(
                rowsByAccountRef: rowsByAccountRef
            )
        }
    }

    /// Names for mentioned accounts from MDK's local identity cache, in one
    /// bounded read. Accounts without a known name are left out.
    static func knownDisplayNames(
        marmot: Marmot,
        accountIdHexes: [String]
    ) async -> [String: String] {
        let ids = Array(accountIdHexes.prefix(NotificationMentionText.maxLookups))
        guard !ids.isEmpty else { return [:] }
        return await offMain {
            guard let rows = try? marmot.cachedIdentityProjections(accountIdHexes: ids) else { return [:] }
            var names: [String: String] = [:]
            for (id, row) in zip(ids, rows) {
                names[id] = IdentityPresentation.knownName(
                    profile: row.profile,
                    projectedName: nil,
                    localAccountLabel: row.localLabel
                )
            }
            return names
        }
    }

    private static func offMain<Value: Sendable>(
        _ operation: @escaping @Sendable () -> Value
    ) async -> Value {
        let task = Task.detached(priority: .userInitiated, operation: operation)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

nonisolated enum NotificationServiceProjection {
    // Keep room for extension startup and fallback delivery before iOS expires
    // the notification service extension.
    static let maxWakeWaitMs: UInt32 = 8_000

    // Upper bound on the number of *additional* message presentations the NSE
    // adds individually (the primary presentation woke the extension and is not
    // counted here). A large offline backlog can make `collectNotificationsAfterWake`
    // return dozens or hundreds of records; issuing one `UNUserNotificationCenter.add`
    // per record inside the extension's tight time budget risks expiration and floods
    // the user. Mirrors the bounding applied to other large/untrusted collections
    // (e.g. `DuckDuckGoImageSearchClient.maximumResultCount`).
    static let maxAdditionalPresentations = NotificationPresentationPolicy.maxAdditionalPresentations

    /// Archived state is read once per wake as full chat lists (one sync
    /// storage read per account) and folded into a key set the decision's
    /// resolver checks; a throwing read contributes nothing (fail open —
    /// archived suppression is attention hygiene, not privacy).
    static func archivedChatKeys(rowsByAccountRef: [String: [ChatListRowFfi]]) -> Set<String> {
        var keys: Set<String> = []
        for (accountRef, rows) in rowsByAccountRef {
            for row in rows where row.archived {
                keys.insert(archivedChatKey(accountRef: accountRef, groupIdHex: row.groupIdHex))
            }
        }
        return keys
    }

    static func archivedChatKey(accountRef: String, groupIdHex: String) -> String {
        "\(accountRef)\u{0}\(groupIdHex)"
    }

    static func decision(
        for collection: BackgroundNotificationCollectionFfi,
        localNotificationsEnabled: (String) -> Bool = { _ in true },
        isArchived: (String, String) -> Bool = { _, _ in false },
        notifyMode: (String, String) -> ChatNotifyMode = { _, _ in .all },
        mentionsBreakThroughMute: Bool = false,
        nickname: (String, String) -> String? = { _, _ in nil },
        knownName: (String) -> String? = { _ in nil },
        previewMode: NotificationPreviewMode = .senderAndMessage,
        quickReactionEmoji: String? = nil
    ) -> NotificationServiceRenderDecision {
        NotificationPresentationPolicy.serviceDecision(
            for: collection,
            localNotificationsEnabled: localNotificationsEnabled,
            isArchived: isArchived,
            notifyMode: notifyMode,
            mentionsBreakThroughMute: mentionsBreakThroughMute,
            nickname: nickname,
            knownName: knownName,
            previewMode: previewMode,
            quickReactionEmoji: quickReactionEmoji
        )
    }

}
