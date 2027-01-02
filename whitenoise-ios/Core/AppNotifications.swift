import Foundation
import Observation
import UIKit
import UserNotifications
import MarmotKit
import Synchronization

@MainActor
@Observable
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let shared = AppNotifications()

    private let notificationRequestScheduler: ((UNNotificationRequest) async throws -> Void)?
    private let notificationClock: () -> TimeInterval
    private let actionClock: @MainActor () -> ContinuousClock.Instant
    private let notificationPreviewModeProvider: @MainActor () -> NotificationPreviewMode
    private let centerReference: NotificationCenterReference?
    private var center: UNUserNotificationCenter? { centerReference?.value }
    private let requestAuthorizationHandler: (() async throws -> Bool)?
    private let authorizationStatusProvider: (() async -> UNAuthorizationStatus)?
    private let remoteNotificationRegistrar: (() -> Void)?
    private let applicationBadgeCountSetter: ((Int) async throws -> Void)?
    private let pendingNotificationDescriptorsProvider:
        (() async -> [DeliveredNotificationDescriptor])?
    private let deliveredNotificationDescriptorsProvider:
        (() async -> [DeliveredNotificationDescriptor])?
    private let localNotificationsEnabledProvider: ((String) async -> Bool)?
    private let pendingNotificationRequestsRemover: @Sendable ([String]) -> Void
    private let deliveredNotificationIdentifiersRemover: @Sendable ([String]) -> Void
    private let notificationCategoriesSetter: @Sendable (Set<UNNotificationCategory>) -> Void
    private let activeNotificationCategoryIdentifiersProvider: @Sendable () -> [String]?
    @ObservationIgnored nonisolated private let retainedLiveNotificationEmojis = Mutex<[String]>([])
    private let quickReactionDefaultsSuiteName: String?
    /// Notification Center mutations make a synchronous XPC round trip, so they
    /// run on this serial queue instead of the main thread, in call order.
    /// Requests are added through it too, so a removal can't land after a
    /// newer request that reuses its identifier.
    private let centerMutationQueue = DispatchQueue(
        label: "dev.ipf.whitenoise.ios.notification-center",
        qos: .userInitiated
    )
    private enum PendingNotificationRoute {
        case chat(LocalNotificationRoute)
        case devices(LocalDevicesNotificationRoute)
    }

    private struct QueuedNotificationAction {
        let operation: NotificationActionOperation
        let expectedConversationCleanupGeneration: UInt64
    }

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var foregroundBatches = ForegroundNotificationBatch()
    @ObservationIgnored private var pendingRoutes: [PendingNotificationRoute] = []
    @ObservationIgnored private var pendingActionOperations: [QueuedNotificationAction] = []
    @ObservationIgnored private var actionOperationTask: Task<Void, Never>?
    @ObservationIgnored private var queuedActionOperationsCount = 0
    /// Shared absolute fallback cutoff for responses queued together while no
    /// foreground scene is active (`!appState.hasReportedActiveScene`), covering
    /// both cold UI-less launches and background wakes where UIKit returns an
    /// unbounded `backgroundTimeRemaining`. Captured when the first response
    /// enters an empty queue and retired once the queue drains.
    @ObservationIgnored private var activeBackgroundActionBatchCutoff: ContinuousClock.Instant?
    @ObservationIgnored private var applicationBadgeUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var languageChangeObserver: (any NSObjectProtocol)?
    /// Monotonic per-conversation cleanup epochs scoped to this `AppNotifications`
    /// session so an in-flight presentation from before deletion is dropped or
    /// withdrawn while prior-launch notifications never collide on relaunch.
    @ObservationIgnored let cleanupSessionID: String
    @ObservationIgnored private var conversationCleanupEpoch: UInt64 = 0
    @ObservationIgnored private var conversationCleanupEpochsByKey: [String: UInt64] = [:]
    @ObservationIgnored private var latestAdmittedCleanupGenerationByIdentifier: [String: UInt64] = [:]
    @ObservationIgnored private var messageNotificationArrivalGenerationByConversation: [String: UInt64] = [:]
    @ObservationIgnored private var latestAdmittedMessageArrivalGenerationByIdentifier: [String: UInt64] = [:]

    private(set) var apnsTokenHex: String?
    private(set) var lastRegistrationError: String?
    @ObservationIgnored private(set) var lastScheduledQuickReactionEmoji: String?

    var hasIsolatedQuickReactionStore: Bool {
        quickReactionDefaultsSuiteName != nil
    }

    init(
        center: UNUserNotificationCenter? = .current(),
        requestAuthorizationHandler: (() async throws -> Bool)? = nil,
        authorizationStatusProvider: (() async -> UNAuthorizationStatus)? = nil,
        remoteNotificationRegistrar: (() -> Void)? = nil,
        applicationBadgeCountSetter: ((Int) async throws -> Void)? = nil,
        pendingNotificationDescriptorsProvider:
            (() async -> [DeliveredNotificationDescriptor])? = nil,
        deliveredNotificationDescriptorsProvider:
            (() async -> [DeliveredNotificationDescriptor])? = nil,
        localNotificationsEnabledProvider: ((String) async -> Bool)? = nil,
        pendingNotificationRequestsRemover: (@Sendable ([String]) -> Void)? = nil,
        deliveredNotificationIdentifiersRemover: (@Sendable ([String]) -> Void)? = nil,
        notificationCategoriesSetter: (@Sendable (Set<UNNotificationCategory>) -> Void)? = nil,
        activeNotificationCategoryIdentifiersProvider: (@Sendable () -> [String]?)? = nil,
        quickReactionDefaultsSuiteName: String? = nil,
        notificationRequestScheduler: ((UNNotificationRequest) async throws -> Void)? = nil,
        notificationClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        actionClock: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        notificationPreviewModeProvider: @escaping @MainActor () -> NotificationPreviewMode = {
            NotificationPreviewStore.mode()
        },
        cleanupSessionID: String = UUID().uuidString
    ) {
        self.cleanupSessionID = cleanupSessionID
        self.centerReference = center.map(NotificationCenterReference.init(value:))
        self.notificationRequestScheduler = notificationRequestScheduler
        self.notificationClock = notificationClock
        self.actionClock = actionClock
        self.notificationPreviewModeProvider = notificationPreviewModeProvider
        self.requestAuthorizationHandler = requestAuthorizationHandler
        self.authorizationStatusProvider = authorizationStatusProvider
        self.remoteNotificationRegistrar = remoteNotificationRegistrar
        self.applicationBadgeCountSetter = applicationBadgeCountSetter
        self.pendingNotificationDescriptorsProvider = pendingNotificationDescriptorsProvider
        self.deliveredNotificationDescriptorsProvider = deliveredNotificationDescriptorsProvider
        self.localNotificationsEnabledProvider = localNotificationsEnabledProvider
        let centerReference = self.centerReference
        self.pendingNotificationRequestsRemover = pendingNotificationRequestsRemover ?? { identifiers in
            centerReference?.value.removePendingNotificationRequests(withIdentifiers: identifiers)
        }
        self.deliveredNotificationIdentifiersRemover = deliveredNotificationIdentifiersRemover ?? { identifiers in
            centerReference?.value.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
        self.notificationCategoriesSetter = notificationCategoriesSetter ?? { categories in
            centerReference?.value.setNotificationCategories(categories)
        }
        if let activeNotificationCategoryIdentifiersProvider {
            self.activeNotificationCategoryIdentifiersProvider = activeNotificationCategoryIdentifiersProvider
        } else if notificationCategoriesSetter == nil, let centerReference {
            self.activeNotificationCategoryIdentifiersProvider = {
                Self.fetchActiveNotificationCategoryIdentifiers(from: centerReference)
            }
        } else {
            self.activeNotificationCategoryIdentifiersProvider = { [] }
        }
        self.quickReactionDefaultsSuiteName = quickReactionDefaultsSuiteName
        super.init()
    }

    func installDelegate() {
        center?.delegate = self
        registerNotificationCategories()
        guard languageChangeObserver == nil else { return }
        // Action titles are baked into the registered category; re-register on
        // in-app language changes so they don't stay in the launch language.
        languageChangeObserver = NotificationCenter.default.addObserver(
            forName: AppLanguage.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.registerNotificationCategories()
            }
        }
    }

    func configure(appState: AppState) {
        self.appState = appState
        installDelegate()
        flushPendingRoutes()
        flushPendingActionOperations()
    }

    func storedQuickReactionEmoji() -> String? {
        if let suiteName = quickReactionDefaultsSuiteName {
            return UserDefaults(suiteName: suiteName).flatMap {
                NotificationQuickReactionStore.storedEmoji(defaults: $0)
            }
        }
        return NotificationQuickReactionStore.storedEmoji()
    }

    func resetScheduledQuickReactionState() {
        lastScheduledQuickReactionEmoji = nil
    }

    func registerNotificationCategories(includeLiveNotifications: Bool = true) {
        let notificationCategoriesSetter = notificationCategoriesSetter
        let activeCategoryIdentifiersProvider = activeNotificationCategoryIdentifiersProvider
        let suiteName = quickReactionDefaultsSuiteName
        let currentEmoji = appState?.notificationQuickReactionEmoji
        let shouldPublish = appState?.publishesNotificationQuickReaction == true || suiteName != nil
        let publishQuickReaction = shouldPublish ? currentEmoji : nil
        lastScheduledQuickReactionEmoji = currentEmoji
        let replyTitle = L10n.string("Reply")
        let sendTitle = L10n.string("Send")
        let messagePlaceholder = L10n.string("Message")
        let markReadTitle = L10n.string("Mark as read")
        let deviceSecuritySignInPlaceholder = L10n.string("Sign-in to review")
        let deviceSecurityCompromisePlaceholder = L10n.string("Security check needed")
        let locale = AppLanguage.current.locale ?? .autoupdatingCurrent
        let baseBundle = Bundle.main
        centerMutationQueue.async {
            let isolatedDefaults = suiteName.flatMap { UserDefaults(suiteName: $0) }
            let persistedEmojis = isolatedDefaults.map {
                NotificationQuickReactionStore.registeredEmojis(current: currentEmoji, defaults: $0)
            } ?? NotificationQuickReactionStore.registeredEmojis(current: currentEmoji)
            let liveEmojis: [String]
            if !includeLiveNotifications {
                self.retainedLiveNotificationEmojis.withLock { $0.removeAll() }
                liveEmojis = []
            } else if let activeCategoryIdentifiers = activeCategoryIdentifiersProvider() {
                let resolved = NotificationQuickReactionStore.liveNotificationEmojis(
                    fromCategoryIdentifiers: activeCategoryIdentifiers,
                    excluding: persistedEmojis
                )
                self.retainedLiveNotificationEmojis.withLock { $0 = resolved }
                liveEmojis = resolved
            } else {
                liveEmojis = self.retainedLiveNotificationEmojis.withLock { existing in
                    existing.filter { !persistedEmojis.contains($0) }
                }
            }
            let emojis = persistedEmojis + liveEmojis
            var categorySet: Set<UNNotificationCategory> = [
                Self.makeMessageNotificationCategory(
                    identifier: NotificationActionCategory.message,
                    quickReactionEmoji: nil,
                    replyTitle: replyTitle,
                    sendTitle: sendTitle,
                    messagePlaceholder: messagePlaceholder,
                    markReadTitle: markReadTitle,
                    reactTitle: nil
                ),
                Self.makeDeviceSecuritySignInCategory(
                    hiddenPreviewsBodyPlaceholder: deviceSecuritySignInPlaceholder
                ),
                Self.makeDeviceSecurityCompromiseCategory(
                    hiddenPreviewsBodyPlaceholder: deviceSecurityCompromisePlaceholder
                ),
            ]
            for emoji in emojis {
                let safeEmoji = NotificationQuickReactionStore.validatedEmoji(emoji)
                    ?? NotificationQuickReactionStore.defaultEmoji
                let reactTitle = L10n.formatted(
                    "React %@",
                    arguments: [safeEmoji],
                    locale: locale,
                    baseBundle: baseBundle
                )
                categorySet.insert(
                    Self.makeMessageNotificationCategory(
                        identifier: NotificationActionCategory.messageWithReaction(emoji: safeEmoji),
                        quickReactionEmoji: safeEmoji,
                        replyTitle: replyTitle,
                        sendTitle: sendTitle,
                        messagePlaceholder: messagePlaceholder,
                        markReadTitle: markReadTitle,
                        reactTitle: reactTitle
                    )
                )
            }
            notificationCategoriesSetter(categorySet)
            if let publishQuickReaction {
                if let isolatedDefaults {
                    _ = NotificationQuickReactionStore.setEmoji(
                        from: [publishQuickReaction],
                        defaults: isolatedDefaults
                    )
                } else {
                    _ = NotificationQuickReactionStore.setEmoji(from: [publishQuickReaction])
                }
            }
        }
    }

    static func deviceSecuritySignInCategory() -> UNNotificationCategory {
        makeDeviceSecuritySignInCategory(
            hiddenPreviewsBodyPlaceholder: L10n.string("Sign-in to review")
        )
    }

    static func deviceSecurityCompromiseCategory() -> UNNotificationCategory {
        makeDeviceSecurityCompromiseCategory(
            hiddenPreviewsBodyPlaceholder: L10n.string("Security check needed")
        )
    }

    private nonisolated static func makeDeviceSecuritySignInCategory(
        hiddenPreviewsBodyPlaceholder: String
    ) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationActionCategory.deviceSecuritySignIn,
            actions: [],
            intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: hiddenPreviewsBodyPlaceholder,
            options: []
        )
    }

    private nonisolated static func makeDeviceSecurityCompromiseCategory(
        hiddenPreviewsBodyPlaceholder: String
    ) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationActionCategory.deviceSecurityCompromise,
            actions: [],
            intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: hiddenPreviewsBodyPlaceholder,
            options: []
        )
    }

    /// Reads category identifiers from pending and delivered notifications on
    /// `centerMutationQueue` with a bounded wait so already-delivered
    /// notifications keep their actions even after their emoji ages out of the
    /// persisted 12-item MRU list. Reads pending before delivered so a request
    /// transitioning between the two is still captured. Returns `nil` when
    /// either lookup times out so callers preserve previously retained live
    /// categories instead of pruning on a partial view.
    private nonisolated static func fetchActiveNotificationCategoryIdentifiers(
        from centerReference: NotificationCenterReference
    ) -> [String]? {
        let deadline = DispatchTime.now() + .milliseconds(500)
        let collected = Mutex<[String]>([])

        let pendingDone = DispatchSemaphore(value: 0)
        centerReference.value.getPendingNotificationRequests { requests in
            let ids = requests.map(\.content.categoryIdentifier)
            collected.withLock { $0.append(contentsOf: ids) }
            pendingDone.signal()
        }
        guard pendingDone.wait(timeout: deadline) == .success else { return nil }

        let deliveredDone = DispatchSemaphore(value: 0)
        centerReference.value.getDeliveredNotifications { notifications in
            let ids = notifications.map(\.request.content.categoryIdentifier)
            collected.withLock { $0.append(contentsOf: ids) }
            deliveredDone.signal()
        }
        guard deliveredDone.wait(timeout: deadline) == .success else { return nil }

        return collected.withLock { $0 }
    }

    static func messageNotificationCategory() -> UNNotificationCategory {
        makeMessageNotificationCategory(
            identifier: NotificationActionCategory.message,
            quickReactionEmoji: nil
        )
    }

    static func messageWithReactionNotificationCategory(
        emoji: String = NotificationQuickReactionStore.defaultEmoji
    ) -> UNNotificationCategory {
        let safeEmoji = NotificationQuickReactionStore.validatedEmoji(emoji)
            ?? NotificationQuickReactionStore.defaultEmoji
        return makeMessageNotificationCategory(
            identifier: NotificationActionCategory.messageWithReaction(emoji: safeEmoji),
            quickReactionEmoji: safeEmoji
        )
    }

    private nonisolated static func makeMessageNotificationCategory(
        identifier: String,
        quickReactionEmoji: String?,
        replyTitle: String? = nil,
        sendTitle: String? = nil,
        messagePlaceholder: String? = nil,
        markReadTitle: String? = nil,
        reactTitle: String? = nil
    ) -> UNNotificationCategory {
        let reply = UNTextInputNotificationAction(
            identifier: NotificationActionCategory.replyActionIdentifier,
            title: replyTitle ?? L10n.string("Reply"),
            options: [],
            textInputButtonTitle: sendTitle ?? L10n.string("Send"),
            textInputPlaceholder: messagePlaceholder ?? L10n.string("Message")
        )
        let markRead = UNNotificationAction(
            identifier: NotificationActionCategory.markReadActionIdentifier,
            title: markReadTitle ?? L10n.string("Mark as read"),
            options: []
        )
        var actions: [UNNotificationAction] = [reply]
        if let quickReactionEmoji {
            let react = UNNotificationAction(
                identifier: NotificationActionCategory.reactActionIdentifier,
                title: reactTitle ?? L10n.formatted("React %@", quickReactionEmoji),
                options: [.authenticationRequired]
            )
            actions.append(react)
        }
        actions.append(markRead)
        return UNNotificationCategory(
            identifier: identifier,
            actions: actions,
            intentIdentifiers: [],
            options: []
        )
    }

    func requestAuthorizationAndRegister() async throws -> Bool {
        let granted = try await requestAuthorization()
        if granted {
            registerForRemoteNotifications()
        }
        return granted
    }

    func requestAuthorization() async throws -> Bool {
        let recorder = appState?.productAnalytics
        let ticket = recorder?.ticket()
        let granted: Bool
        if let requestAuthorizationHandler {
            granted = try await requestAuthorizationHandler()
        } else if let center {
            granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
        } else {
            granted = false
        }
        let status = await authorizationStatus()
        let outcome: ProductPermissionOutcome?
        switch status {
        case .authorized: outcome = .granted
        case .denied: outcome = .denied
        case .provisional, .ephemeral: outcome = .provisional
        case .notDetermined: outcome = nil
        @unknown default: outcome = nil
        }
        if let outcome { recorder?.record(.permission(outcome), ticket: ticket) }
        return granted
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        if let authorizationStatusProvider {
            return await authorizationStatusProvider()
        }
        guard let center else { return .notDetermined }
        return await center.notificationSettings().authorizationStatus
    }

    func registerForRemoteNotifications() {
        if let remoteNotificationRegistrar {
            remoteNotificationRegistrar()
            return
        }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// Serializes app-icon badge writes so an older asynchronous system call
    /// can never land after a newer unread projection and restore a stale count.
    @discardableResult
    func scheduleApplicationBadgeCount(_ count: Int) -> Task<Void, Never> {
        let previous = applicationBadgeUpdateTask
        let center = center
        let applicationBadgeCountSetter = applicationBadgeCountSetter
        let boundedCount = max(count, 0)
        let task = Task { @MainActor in
            await previous?.value
            do {
                if let applicationBadgeCountSetter {
                    try await applicationBadgeCountSetter(boundedCount)
                } else if let center {
                    try await center.setBadgeCount(boundedCount)
                }
            } catch {
                // A disabled system Badges setting is not an application error.
                // The next unread-state mutation retries the authoritative count.
            }
        }
        applicationBadgeUpdateTask = task
        return task
    }

    func setApplicationBadgeCount(_ count: Int) async {
        await scheduleApplicationBadgeCount(count).value
    }

    func drainApplicationBadgeUpdates() async {
        await applicationBadgeUpdateTask?.value
    }

    @discardableResult
    func registerForRemoteNotificationsIfAuthorized() async -> Bool {
        switch await authorizationStatus() {
        case .authorized, .provisional, .ephemeral:
            registerForRemoteNotifications()
            return true
        case .denied, .notDetermined:
            return false
        @unknown default:
            return false
        }
    }

    /// Clears the cached APNS token and asks iOS for a fresh one. Waits until
    /// the app delegate receives a token, registration fails, or the timeout
    /// elapses. A successful refresh schedules native push re-registration.
    func refreshApnsToken(
        timeoutNanoseconds: UInt64 = 10_000_000_000,
        pollIntervalNanoseconds: UInt64 = 100_000_000
    ) async throws -> String {
        guard await registerForRemoteNotificationsIfAuthorized() else {
            throw NotificationSettingsActionError.permissionDenied
        }

        apnsTokenHex = nil
        lastRegistrationError = nil
        registerForRemoteNotifications()

        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let errorMessage = lastRegistrationError {
                throw NotificationSettingsActionError.apnsRegistrationFailed(errorMessage)
            }
            if let token = apnsTokenHex, !token.isEmpty {
                return token
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }

        if let errorMessage = lastRegistrationError {
            throw NotificationSettingsActionError.apnsRegistrationFailed(errorMessage)
        }
        throw NotificationSettingsActionError.apnsTokenRefreshTimedOut
    }

    func recordDeviceToken(_ deviceToken: Data) {
        apnsTokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        lastRegistrationError = nil
        appState?.scheduleNativePushRegistrationIfEnabled()
    }

    func recordRegistrationFailure(_ error: Error) {
        lastRegistrationError = UserFacingError.message(for: error)
    }

    /// `knownNames` names the accounts the preview mentions; the caller reads
    /// them before its last eligibility check.
    func present(
        update: NotificationUpdateFfi,
        knownNames: [String: String] = [:],
        expectedConversationCleanupGeneration: UInt64? = nil
    ) async {
        guard !(appState?.isAccountUnlinked(
            accountIdHex: update.accountIdHex,
            accountRef: update.accountRef
        ) ?? false) else { return }
        let cleanupGeneration = expectedConversationCleanupGeneration
            ?? conversationCleanupGeneration(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef,
                groupIdHex: update.groupIdHex
            )
        guard conversationCleanupGeneration(
            accountIdHex: update.accountIdHex,
            accountRef: update.accountRef,
            groupIdHex: update.groupIdHex
        ) == cleanupGeneration else { return }
        // A private contact nickname (App-Group-backed, owner→contact keyed)
        // overrides the kind:0 sender name in the foreground-presented alert,
        // matching what the in-app UI and the NSE render.
        let previewMode = NotificationPreviewStore.mode()
        let quickReactionEmoji = appState?.notificationQuickReactionEmoji
            ?? NotificationQuickReactionStore.emoji()
        let contactNicknames = ContactNicknameStore.nicknamesByKey()
        guard var presentation = LocalNotificationProjection.makePresentation(
            for: update,
            nickname: { ownerAccountIdHex, contactAccountIdHex in
                ContactNicknameStore.nickname(
                    ownerAccountIdHex: ownerAccountIdHex,
                    contactAccountIdHex: contactAccountIdHex,
                    in: contactNicknames
                )
            },
            knownName: { knownNames[$0] },
            previewMode: previewMode,
            quickReactionEmoji: quickReactionEmoji
        ) else {
            return
        }

        let cleanupStamp = ConversationCleanupStamp(
            sessionID: cleanupSessionID,
            generation: cleanupGeneration
        )
        var trigger: UNNotificationTrigger?
        var admittedMessageArrivalGeneration: UInt64?
        if update.trigger == .newMessage {
            admittedMessageArrivalGeneration = recordMessageNotificationArrival(
                accountRef: update.accountRef,
                groupIdHex: update.groupIdHex
            )
            let plan = foregroundBatches.schedule(
                presentation,
                now: notificationClock(),
                previewMode: previewMode,
                cleanupStamp: cleanupStamp
            )
            presentation = plan.presentation
            if plan.delay > 0 { trigger = UNTimeIntervalNotificationTrigger(timeInterval: plan.delay, repeats: false) }
        }
        // Notification arrival never initiates remote HTTPS avatar fetches.
        let baseContent = NotificationContentDecorator.makeContent(for: presentation)
        baseContent.userInfo[LocalNotificationProjection.conversationCleanupGenerationKey] = cleanupStamp.encoded
        let content = NotificationCommunicationDecorator.decorated(
            baseContent,
            presentation: presentation,
            avatarData: nil
        )

        let request = UNNotificationRequest(
            identifier: presentation.identifier,
            content: content,
            trigger: trigger
        )

        let previousAdmittedGeneration = latestAdmittedCleanupGenerationByIdentifier[request.identifier]
        latestAdmittedCleanupGenerationByIdentifier[request.identifier] = max(
            previousAdmittedGeneration ?? 0,
            cleanupGeneration
        )
        let previousAdmittedArrival = latestAdmittedMessageArrivalGenerationByIdentifier[request.identifier]
        if let admittedMessageArrivalGeneration {
            latestAdmittedMessageArrivalGenerationByIdentifier[request.identifier] = max(
                previousAdmittedArrival ?? 0,
                admittedMessageArrivalGeneration
            )
        }
        do {
            try await addNotificationRequest(request)
            let deletedMidFlight = conversationCleanupGeneration(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef,
                groupIdHex: update.groupIdHex
            ) != cleanupGeneration
            if (appState?.isAccountUnlinked(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef
            ) ?? false) || deletedMidFlight {
                removePendingNotificationRequests(withIdentifiers: [request.identifier])
                removeDeliveredNotifications(withIdentifiers: [request.identifier])
                await drainNotificationCenterMutations()
            }
        } catch {
            if latestAdmittedCleanupGenerationByIdentifier[request.identifier] == cleanupGeneration {
                latestAdmittedCleanupGenerationByIdentifier[request.identifier] = previousAdmittedGeneration
            }
            if let admittedMessageArrivalGeneration,
               latestAdmittedMessageArrivalGenerationByIdentifier[request.identifier] == admittedMessageArrivalGeneration {
                latestAdmittedMessageArrivalGenerationByIdentifier[request.identifier] = previousAdmittedArrival
            }
            let deletedMidFlight = conversationCleanupGeneration(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef,
                groupIdHex: update.groupIdHex
            ) != cleanupGeneration
            guard !(appState?.isAccountUnlinked(
                accountIdHex: update.accountIdHex,
                accountRef: update.accountRef
            ) ?? false), !deletedMidFlight else { return }
            appState?.present(.error(
                L10n.string("Notification failed"),
                message: L10n.string("We'll keep trying in the background.")
            ))
        }
    }

    func presentDeviceSecurityNotification(
        accountIdHex: String,
        accountRef: String,
        kind: DeviceSecurityNotificationKind,
        count: Int = 1,
        alerting: Bool = true,
        isCurrent: @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard !accountIdHex.isEmpty, !accountRef.isEmpty, isCurrent() else { return false }
        guard !(appState?.isAccountUnlinked(
            accountIdHex: accountIdHex,
            accountRef: accountRef
        ) ?? false) else { return false }

        switch await authorizationStatus() {
        case .authorized, .provisional, .ephemeral:
            break
        case .denied, .notDetermined:
            return false
        @unknown default:
            return false
        }
        guard isCurrent() else { return false }

        guard await localNotificationsEnabledForDeviceSecurity(accountRef: accountRef),
              isCurrent() else { return false }
        guard !(appState?.isAccountUnlinked(
            accountIdHex: accountIdHex,
            accountRef: accountRef
        ) ?? false) else { return false }

        let previewMode = NotificationPreviewStore.mode()
        let presentation = LocalNotificationProjection.makeDeviceSecurityPresentation(
            accountIdHex: accountIdHex,
            accountRef: accountRef,
            kind: kind,
            count: count,
            previewMode: previewMode,
            quiet: !alerting
        )
        let content = UNMutableNotificationContent()
        content.title = presentation.title
        content.body = presentation.body
        content.threadIdentifier = presentation.threadIdentifier
        content.targetContentIdentifier = presentation.identifier
        content.categoryIdentifier = presentation.categoryIdentifier
        if presentation.quiet {
            content.sound = nil
            content.interruptionLevel = .passive
            content.relevanceScore = 0.2
        } else {
            content.sound = .default
            content.interruptionLevel = .active
            content.relevanceScore = presentation.highPriority ? 1.0 : 0.8
        }
        var userInfo = content.userInfo
        for (key, value) in presentation.userInfo {
            userInfo[key] = value
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: presentation.identifier,
            content: content,
            trigger: nil
        )
        do {
            try await addNotificationRequest(request)
            let stillEnabled = await localNotificationsEnabledForDeviceSecurity(accountRef: accountRef)
            if !stillEnabled || !isCurrent() || (appState?.isAccountUnlinked(
                accountIdHex: accountIdHex,
                accountRef: accountRef
            ) ?? false) {
                removePendingNotificationRequests(withIdentifiers: [request.identifier])
                removeDeliveredNotifications(withIdentifiers: [request.identifier])
                await drainNotificationCenterMutations()
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func localNotificationsEnabledForDeviceSecurity(accountRef: String) async -> Bool {
        if let localNotificationsEnabledProvider {
            return await localNotificationsEnabledProvider(accountRef)
        }
        return await appState?.client?
            .localNotificationsEnabledForPresentation(accountRef: accountRef) ?? true
    }

    func withdrawDeviceSecurityNotification(
        accountIdHex: String,
        kind: DeviceSecurityNotificationKind
    ) {
        guard !accountIdHex.isEmpty else { return }
        let identifier = LocalNotificationProjection.deviceSecurityNotificationIdentifier(
            accountIdHex: accountIdHex,
            kind: kind
        )
        removePendingNotificationRequests(withIdentifiers: [identifier])
        removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func withdrawDeviceSecurityNotifications(accountIdHex: String) {
        guard !accountIdHex.isEmpty else { return }
        let identifiers = [
            LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: accountIdHex,
                kind: .signIn
            ),
            LocalNotificationProjection.deviceSecurityNotificationIdentifier(
                accountIdHex: accountIdHex,
                kind: .compromise
            ),
        ]
        removePendingNotificationRequests(withIdentifiers: identifiers)
        removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await presentationOptions(for: notification.request.content.userInfo)
    }

    func presentationOptions(
        for userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        let accountIdHex = LocalNotificationProjection.accountIdHex(from: userInfo)
        let route = LocalNotificationProjection.route(from: userInfo)
        let accountRef = userInfo[LocalNotificationProjection.accountRefKey] as? String
        if appState?.isAccountUnlinked(accountIdHex: accountIdHex, accountRef: accountRef) ?? false {
            return []
        }
        if LocalNotificationProjection.isActionFailure(from: userInfo) {
            return [.banner, .list, .sound]
        }
        if LocalNotificationProjection.isQuietOrFallback(from: userInfo) {
            return []
        }
        if let devicesRoute = LocalNotificationProjection.devicesRoute(from: userInfo) {
            if let appState, !appState.isAccountEligibleForDeviceSecurity(
                accountIdHex: devicesRoute.accountIdHex,
                accountRef: devicesRoute.accountRef
            ) {
                return []
            }
            let localNotificationsEnabled = await localNotificationsEnabledForDeviceSecurity(
                accountRef: devicesRoute.accountRef
            )
            if !localNotificationsEnabled
                || !(appState?.isAccountEligibleForDeviceSecurity(
                    accountIdHex: devicesRoute.accountIdHex,
                    accountRef: devicesRoute.accountRef
                ) ?? true) {
                return []
            }
            if LocalNotificationProjection.isQuietDeviceSecurityNotification(from: userInfo) {
                return [.list]
            }
            return [.banner, .list, .sound]
        }
        if let route {
            let localNotificationsEnabled: Bool
            if let localNotificationsEnabledProvider {
                localNotificationsEnabled = await localNotificationsEnabledProvider(route.accountRef)
            } else {
                localNotificationsEnabled = await appState?.client?
                    .localNotificationsEnabledForPresentation(accountRef: route.accountRef) ?? true
            }
            let isArchived = await routeIsArchived(route)
            if appState?.isAccountUnlinked(accountIdHex: accountIdHex, accountRef: accountRef) ?? false {
                return []
            }
            guard NotificationPresentationPolicy.shouldPresent(
                localNotificationsEnabled: localNotificationsEnabled,
                isArchived: isArchived,
                notifyMode: routeNotifyMode(route, userInfo: userInfo),
                isMention: LocalNotificationProjection.isMention(from: userInfo),
                mentionsBreakThroughMute: LocalNotificationSuppressionPolicy.storedNotificationBreaksThroughMute(
                    userInfo: userInfo,
                    preference: MutedChatMentionsStore.mentionsBreakThroughMute()
                ),
                appSceneActive: appState?.isAppSceneActive ?? true,
                updateAccountRef: route.accountRef,
                updateGroupIdHex: route.groupIdHex,
                visibleAccountRef: appState?.visibleChat?.accountRef,
                visibleGroupIdHex: appState?.visibleChat?.groupIdHex
            ) else {
                return []
            }
        }
        return [.banner, .list, .sound]
    }

    /// Archived chats shed notification attention; a missing client or
    /// failed read fails open (presents).
    private func routeIsArchived(_ route: LocalNotificationRoute) async -> Bool {
        guard let client = appState?.client,
              let row = try? await client.chatListRow(
                  accountRef: route.accountRef,
                  groupIdHex: route.groupIdHex
              )
        else { return false }
        return row.archived
    }

    /// Resolve the mute key from the account id persisted with the notification.
    /// Missing pre-upgrade metadata fails safe so a signed-out/missing account
    /// cannot become audibly unmuted.
    private func routeNotifyMode(
        _ route: LocalNotificationRoute,
        userInfo: [AnyHashable: Any]
    ) -> ChatNotifyMode {
        guard let accountIdHex = LocalNotificationProjection.accountIdHex(from: userInfo) else {
            return .nothing
        }
        return ChatMuteStore.notifyMode(accountIdHex: accountIdHex, groupIdHex: route.groupIdHex)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let devicesRoute = LocalNotificationProjection.devicesRoute(from: userInfo) {
            handle(devicesRoute: devicesRoute)
            return
        }
        guard let route = LocalNotificationProjection.route(
            from: userInfo
        ) else { return }
        guard let operation = NotificationActionRouting.operation(
            actionIdentifier: response.actionIdentifier,
            userText: (response as? UNTextInputNotificationResponse)?.userText,
            route: route,
            accountIdHex: LocalNotificationProjection.accountIdHex(from: userInfo),
            reactionEmoji: LocalNotificationProjection.quickReactionEmoji(from: userInfo)
        ) else { return }
        await dispatchActionResponse(operation)
    }

    func dispatchActionResponse(_ operation: NotificationActionOperation) async {
        switch operation {
        case .openChat(let route):
            handle(route: route)
        case .reply, .rejectedReply, .react, .markRead:
            // Await completion: returning from the async delegate method ends
            // the system's response-handling grace period.
            await performOrBufferAction(operation)
        }
    }

    /// Notification taps that arrive before `appState` is ready are buffered.
    /// Bound the buffer so a notification flood during startup can't grow memory
    /// unboundedly; keep the most recent routes (#18).
    nonisolated static let maxPendingRoutes = 32

    nonisolated static func appendingBounded<T>(_ element: T, to array: [T], limit: Int) -> [T] {
        var next = array
        next.append(element)
        if next.count > limit {
            next.removeFirst(next.count - limit)
        }
        return next
    }

    private func handle(route: LocalNotificationRoute) {
        guard let appState, appState.phase == .ready else {
            pendingRoutes = Self.appendingBounded(.chat(route), to: pendingRoutes, limit: Self.maxPendingRoutes)
            return
        }
        appState.productActivation(.foregroundNotification)
        appState.presentNotification(route: route)
    }

    func handle(devicesRoute: LocalDevicesNotificationRoute) {
        guard let appState, appState.phase == .ready else {
            pendingRoutes = Self.appendingBounded(
                .devices(devicesRoute),
                to: pendingRoutes,
                limit: Self.maxPendingRoutes
            )
            return
        }
        appState.productActivation(.foregroundNotification)
        appState.presentDevices(route: devicesRoute)
    }

    private func flushPendingRoutes() {
        guard let appState, appState.phase == .ready else { return }
        guard !pendingRoutes.isEmpty else { return }
        appState.productActivation(.foregroundNotification)
        let routes = pendingRoutes
        pendingRoutes.removeAll()
        for route in routes {
            switch route {
            case .chat(let chatRoute):
                appState.presentNotification(route: chatRoute)
            case .devices(let devicesRoute):
                appState.presentDevices(route: devicesRoute)
            }
        }
    }

    private func performOrBufferAction(_ operation: NotificationActionOperation) async {
        let queued = QueuedNotificationAction(
            operation: operation,
            expectedConversationCleanupGeneration: conversationCleanupGeneration(for: operation)
        )
        guard let appState else {
            pendingActionOperations = Self.appendingBounded(
                queued,
                to: pendingActionOperations,
                limit: Self.maxPendingRoutes
            )
            return
        }
        await enqueueActionOperations([queued], appState: appState).value
    }

    private func flushPendingActionOperations() {
        guard let appState, !pendingActionOperations.isEmpty else { return }
        let operations = pendingActionOperations
        pendingActionOperations.removeAll()
        _ = enqueueActionOperations(operations, appState: appState)
    }

    /// Serializes reply/mark-read work so two responses can't interleave two
    /// runtime restart/suspend cycles over the same App Group store, and binds
    /// responses queued together outside an active foreground scene to one
    /// shared fallback cutoff until the queue drains.
    private func enqueueActionOperations(
        _ operations: [QueuedNotificationAction],
        appState: AppState
    ) -> Task<Void, Never> {
        let backgroundBatchCutoff: ContinuousClock.Instant?
        if !appState.hasReportedActiveScene {
            if let existing = activeBackgroundActionBatchCutoff {
                backgroundBatchCutoff = existing
            } else {
                let cutoff = actionClock().advanced(
                    by: .seconds(NotificationActionBackgroundBudget.coldLaunchMaximumWorkSeconds)
                )
                activeBackgroundActionBatchCutoff = cutoff
                backgroundBatchCutoff = cutoff
            }
        } else {
            activeBackgroundActionBatchCutoff = nil
            backgroundBatchCutoff = nil
        }
        queuedActionOperationsCount += operations.count
        let clock = actionClock
        let previewMode = notificationPreviewModeProvider
        let previousTask = actionOperationTask
        let accepted = operations.map { queued in
            (
                queued.operation,
                appState.keepReply(of: queued.operation),
                queued.expectedConversationCleanupGeneration
            )
        }
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            for (operation, reply, expectedConversationCleanupGeneration) in accepted {
                await appState.performNotificationAction(
                    operation,
                    reply: reply,
                    expectedConversationCleanupGeneration: expectedConversationCleanupGeneration,
                    backgroundBatchCutoff: backgroundBatchCutoff,
                    now: clock,
                    notificationPreviewMode: previewMode
                )
                self?.queuedActionOperationsCount -= 1
            }
            if let self, self.queuedActionOperationsCount == 0 {
                self.activeBackgroundActionBatchCutoff = nil
            }
        }
        actionOperationTask = task
        return task
    }

    /// Visible failure surface for a notification action: a toast is invisible
    /// while backgrounded, so post a local notification carrying the
    /// conversation route; fall back to a toast when the scene is active (or
    /// when posting fails). Bodies stay generic — no backend error text.
    func presentNotificationActionFailure(
        title: String,
        body: String,
        route: LocalNotificationRoute,
        accountIdHex: String? = nil,
        expectedConversationCleanupGeneration: UInt64? = nil
    ) async {
        let resolvedAccountIdHex = resolvedAccountIdHex(
            explicit: accountIdHex,
            accountRef: route.accountRef
        )
        guard !(appState?.isAccountUnlinked(
            accountIdHex: resolvedAccountIdHex,
            accountRef: route.accountRef
        ) ?? false) else { return }
        let cleanupGeneration = expectedConversationCleanupGeneration
            ?? conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            )
        guard conversationCleanupGeneration(
            accountIdHex: resolvedAccountIdHex,
            accountRef: route.accountRef,
            groupIdHex: route.groupIdHex
        ) == cleanupGeneration else { return }
        // Only present an in-app toast when a UI scene has actually reported
        // `.active`; a cold UI-less launch keeps the optimistic `isAppSceneActive`
        // default with no window to show a toast.
        if appState?.hasReportedActiveScene == true {
            appState?.present(.error(title, message: body))
            return
        }
        let cleanupStamp = ConversationCleanupStamp(
            sessionID: cleanupSessionID,
            generation: cleanupGeneration
        )
        let presentation = LocalNotificationPresentation(
            identifier: "action-failure:\(route.notificationKey)",
            threadIdentifier: "\(route.accountRef):\(route.groupIdHex)",
            title: title,
            body: body,
            route: route,
            timestamp: Date(),
            userInfo: LocalNotificationProjection.userInfo(for: route).merging(
                [
                    LocalNotificationProjection.deliveryDispositionKey:
                        LocalNotificationProjection.actionFailureDisposition,
                    LocalNotificationProjection.conversationCleanupGenerationKey:
                        cleanupStamp.encoded,
                ],
                uniquingKeysWith: { _, new in new }
            )
        )
        let request = UNNotificationRequest(
            identifier: presentation.identifier,
            content: NotificationContentDecorator.makeContent(for: presentation),
            trigger: nil
        )
        let previousAdmittedGeneration = latestAdmittedCleanupGenerationByIdentifier[request.identifier]
        latestAdmittedCleanupGenerationByIdentifier[request.identifier] = max(
            previousAdmittedGeneration ?? 0,
            cleanupGeneration
        )
        do {
            try await addNotificationRequest(request)
            let deletedMidFlight = conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            ) != cleanupGeneration
            if (appState?.isAccountUnlinked(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef
            ) ?? false) || deletedMidFlight {
                removePendingNotificationRequests(withIdentifiers: [request.identifier])
                removeDeliveredNotifications(withIdentifiers: [request.identifier])
                await drainNotificationCenterMutations()
            }
        } catch {
            if latestAdmittedCleanupGenerationByIdentifier[request.identifier] == cleanupGeneration {
                latestAdmittedCleanupGenerationByIdentifier[request.identifier] = previousAdmittedGeneration
            }
            let deletedMidFlight = conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            ) != cleanupGeneration
            guard !(appState?.isAccountUnlinked(
                accountIdHex: resolvedAccountIdHex,
                accountRef: route.accountRef
            ) ?? false), !deletedMidFlight else { return }
            appState?.present(.error(title, message: body))
        }
    }

    func cancelForegroundBatches(accountRef: String? = nil, groupIdHex: String? = nil) {
        removePendingNotificationRequests(
            withIdentifiers: foregroundBatches.cancel(account: accountRef, group: groupIdHex)
        )
    }

    /// Current cleanup generation for a conversation. Callers can capture this
    /// before suspending so any chat deletion that lands mid-flight withdraws
    /// the stale notification instead of restoring it.
    func conversationCleanupGeneration(
        accountIdHex: String?,
        accountRef: String,
        groupIdHex: String
    ) -> UInt64 {
        conversationCleanupKeys(
            accountIdHex: accountIdHex,
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
        .compactMap { conversationCleanupEpochsByKey[$0] }
        .max() ?? 0
    }

    func conversationCleanupGeneration(for operation: NotificationActionOperation) -> UInt64 {
        switch operation {
        case .openChat(let route),
             .reply(let route, _),
             .rejectedReply(let route, _),
             .markRead(let route, _):
            return conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex(accountRef: route.accountRef),
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            )
        case .react(let route, let accountIdHex, _, _):
            return conversationCleanupGeneration(
                accountIdHex: resolvedAccountIdHex(explicit: accountIdHex, accountRef: route.accountRef),
                accountRef: route.accountRef,
                groupIdHex: route.groupIdHex
            )
        }
    }

    private func resolvedAccountIdHex(
        explicit: String? = nil,
        accountRef: String
    ) -> String? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        return appState?.accounts.first(where: { $0.label == accountRef })?.accountIdHex
    }

    @discardableResult
    private func recordConversationCleanup(
        accountIdHex: String?,
        accountRef: String,
        groupIdHex: String
    ) -> UInt64 {
        let keys = conversationCleanupKeys(
            accountIdHex: accountIdHex,
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
        guard !keys.isEmpty else { return 0 }
        conversationCleanupEpoch &+= 1
        for key in keys {
            conversationCleanupEpochsByKey[key] = conversationCleanupEpoch
        }
        return conversationCleanupEpoch
    }

    private func conversationCleanupKeys(
        accountIdHex: String?,
        accountRef: String,
        groupIdHex: String
    ) -> [String] {
        let normalizedGroup = groupIdHex.lowercased()
        guard !normalizedGroup.isEmpty else { return [] }
        var keys: [String] = []
        if let accountIdHex = accountIdHex?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountIdHex.isEmpty {
            keys.append("id:\(accountIdHex.lowercased()):\(normalizedGroup)")
        }
        if !accountRef.isEmpty {
            keys.append("ref:\(accountRef):\(normalizedGroup)")
        }
        return keys
    }

    /// Synchronously establishes the cleanup generation boundary for a deleted
    /// or reset conversation and cancels any pending foreground batch for it.
    /// Call immediately after MDK commits local removal, before awaiting
    /// post-delete work such as decrypted-media purging.
    @discardableResult
    func beginConversationCleanup(
        forGroupIdHex groupIdHex: String,
        accountRef: String,
        accountIdHex: String? = nil
    ) -> ConversationCleanupStamp? {
        guard !groupIdHex.isEmpty, !accountRef.isEmpty else { return nil }
        let resolvedAccountIdHex = accountIdHex
            ?? appState?.accounts.first(where: { $0.label == accountRef })?.accountIdHex
        let sweepGeneration = recordConversationCleanup(
            accountIdHex: resolvedAccountIdHex,
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
        cancelForegroundBatches(accountRef: accountRef, groupIdHex: groupIdHex)
        return ConversationCleanupStamp(
            sessionID: cleanupSessionID,
            generation: sweepGeneration
        )
    }

    /// Withdraws pending and delivered notifications (messages, invitations,
    /// membership notices, action-failure alerts, and pending foreground
    /// batches) belonging to one deleted or locally reset conversation without
    /// touching other conversations or other profiles.
    func removeNotifications(
        forGroupIdHex groupIdHex: String,
        accountRef: String,
        accountIdHex: String? = nil,
        preparedStamp: ConversationCleanupStamp? = nil
    ) async {
        guard !groupIdHex.isEmpty, !accountRef.isEmpty else { return }
        let resolvedAccountIdHex = accountIdHex
            ?? appState?.accounts.first(where: { $0.label == accountRef })?.accountIdHex
        let sweepStamp: ConversationCleanupStamp
        if let preparedStamp, preparedStamp.sessionID == cleanupSessionID {
            sweepStamp = preparedStamp
        } else if let startedStamp = beginConversationCleanup(
            forGroupIdHex: groupIdHex,
            accountRef: accountRef,
            accountIdHex: resolvedAccountIdHex
        ) {
            sweepStamp = startedStamp
        } else {
            return
        }
        let sweepGeneration = sweepStamp.generation
        // Read pending before delivered so a request transitioning between the
        // two reads is still caught by the second read.
        let pending = await pendingNotificationDescriptors()
        let delivered = await deliveredNotificationDescriptors()
        guard !Task.isCancelled else { return }
        // Delivered notifications never transition back to pending, so only
        // pending snapshots contribute pending removals; delivered removals
        // still inspect pending + delivered so a request that transitioned
        // between the two reads is caught.
        let pendingCandidates = ConversationNotificationCleanupPolicy.identifiersToRemove(
            from: pending,
            accountIdHex: resolvedAccountIdHex,
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            cleanupStamp: sweepStamp
        )
        let deliveredCandidates = ConversationNotificationCleanupPolicy.identifiersToRemove(
            from: pending + delivered,
            accountIdHex: resolvedAccountIdHex,
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            cleanupStamp: sweepStamp
        )
        let admittedAtOrAfterSweep = Set(
            latestAdmittedCleanupGenerationByIdentifier.compactMap { identifier, generation in
                generation >= sweepGeneration ? identifier : nil
            }
        )
        let protectedPending = Set(
            pending.compactMap { descriptor in
                descriptor.conversationCleanupStamp?.protects(against: sweepStamp) == true
                    ? descriptor.identifier
                    : nil
            }
        ).union(admittedAtOrAfterSweep)
        let protectedDelivered = Set(
            delivered.compactMap { descriptor in
                descriptor.conversationCleanupStamp?.protects(against: sweepStamp) == true
                    ? descriptor.identifier
                    : nil
            }
        ).union(admittedAtOrAfterSweep)
        let pendingToRemove = pendingCandidates.filter { !protectedPending.contains($0) }
        let deliveredToRemove = deliveredCandidates.filter { !protectedDelivered.contains($0) }
        if !pendingToRemove.isEmpty {
            removePendingNotificationRequests(withIdentifiers: pendingToRemove)
        }
        if !deliveredToRemove.isEmpty {
            removeDeliveredNotifications(withIdentifiers: deliveredToRemove)
        }
        await drainNotificationCenterMutations()
    }

    /// Withdraws pending and delivered notifications belonging to any of the
    /// given accounts.
    func removeNotifications(
        forAccountIdHexes accountIdHexes: Set<String>,
        accountRefs: Set<String> = [],
        shouldRemoveNotifications: @MainActor () -> Bool = { true }
    ) async {
        guard !Task.isCancelled, shouldRemoveNotifications() else { return }
        for accountRef in accountRefs {
            cancelForegroundBatches(accountRef: accountRef)
        }
        // Read pending before delivered so a request transitioning between the
        // two reads is still caught by the second read.
        let pending = await pendingNotificationDescriptors()
        let delivered = await deliveredNotificationDescriptors()
        guard !Task.isCancelled, shouldRemoveNotifications() else { return }
        let identifiers = AccountNotificationCleanupPolicy.identifiersToRemove(
            from: pending + delivered,
            matchingAccountIdHexes: accountIdHexes,
            accountRefs: accountRefs
        )
        if !identifiers.isEmpty {
            removePendingNotificationRequests(withIdentifiers: identifiers)
            removeDeliveredNotifications(withIdentifiers: identifiers)
        }
        await drainNotificationCenterMutations()
    }

    /// App-data erasure: drops every pending and delivered notification.
    func removeAllNotifications() {
        latestAdmittedCleanupGenerationByIdentifier.removeAll()
        latestAdmittedMessageArrivalGenerationByIdentifier.removeAll()
        _ = foregroundBatches.cancel()
        if let centerReference {
            centerMutationQueue.async {
                centerReference.value.removeAllDeliveredNotifications()
                centerReference.value.removeAllPendingNotificationRequests()
            }
        }
    }

    /// Waits until every Notification Center mutation enqueued so far has run.
    func drainNotificationCenterMutations() async {
        let queue = centerMutationQueue
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let remover = pendingNotificationRequestsRemover
        centerMutationQueue.async { remover(identifiers) }
    }

    private func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let remover = deliveredNotificationIdentifiersRemover
        centerMutationQueue.async { remover(identifiers) }
    }

    private func addNotificationRequest(_ request: sending UNNotificationRequest) async throws {
        if let notificationRequestScheduler {
            await drainNotificationCenterMutations()
            try await notificationRequestScheduler(request)
            return
        }
        guard let centerReference else {
            await drainNotificationCenterMutations()
            return
        }
        let request = Mutex(request)
        let queue = centerMutationQueue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                request.withLock { request in
                    centerReference.value.add(request) { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            }
        }
    }

    /// Legacy exact-message cleanup; batches are reconciled using their read marker.
    func removeDeliveredNotification(identifier: String) {
        // The exact-action fallback must not dismiss a newer batch for this chat.
        // Batched requests carry full routing metadata and use read reconciliation.
        guard !identifier.hasPrefix("foreground-chat:") else { return }
        removeDeliveredNotifications(
            withIdentifiers: NotificationActionDeliveredNotificationPolicy.identifiersToRemove(
                actedNotificationIdentifier: identifier
            )
        )
    }

    func messageNotificationArrivalGeneration(accountRef: String, groupIdHex: String) -> UInt64 {
        messageNotificationArrivalGenerationByConversation[
            messageArrivalKey(accountRef: accountRef, groupIdHex: groupIdHex)
        ] ?? 0
    }

    @discardableResult
    private func recordMessageNotificationArrival(accountRef: String, groupIdHex: String) -> UInt64 {
        let key = messageArrivalKey(accountRef: accountRef, groupIdHex: groupIdHex)
        let next = (messageNotificationArrivalGenerationByConversation[key] ?? 0) &+ 1
        messageNotificationArrivalGenerationByConversation[key] = next
        return next
    }

    private func messageArrivalKey(accountRef: String, groupIdHex: String) -> String {
        "\(accountRef)\u{0}\(groupIdHex.lowercased())"
    }

    /// Reconciles Notification Center only after MDK confirms a read-marker
    /// mutation. A fully read chat sheds its whole delivered message stack;
    /// a partially read chat sheds only notifications for the messages that
    /// actually advanced the marker, preserving newer unread attention.
    func reconcileDeliveredNotificationsAfterRead(
        accountRef: String,
        groupIdHex: String,
        readMessageIdHexes: Set<String>,
        conversationStillHasUnread: Bool?,
        deliveredAtOrBefore: Date? = nil,
        expectedMessageArrivalGeneration: UInt64? = nil,
        shouldRemoveDeliveredNotifications: @MainActor () -> Bool = { true }
    ) async {
        guard !Task.isCancelled, !readMessageIdHexes.isEmpty, shouldRemoveDeliveredNotifications() else { return }
        let baselineArrivalGeneration = expectedMessageArrivalGeneration
            ?? messageNotificationArrivalGeneration(accountRef: accountRef, groupIdHex: groupIdHex)
        let noNewerForegroundMessageBeforeList = expectedMessageArrivalGeneration == nil
            || messageNotificationArrivalGeneration(accountRef: accountRef, groupIdHex: groupIdHex)
                == expectedMessageArrivalGeneration
        let clearAllPending = conversationStillHasUnread == false && noNewerForegroundMessageBeforeList
        let pending = foregroundBatches.cancel(account: accountRef, group: groupIdHex,
            readMessages: clearAllPending ? nil : readMessageIdHexes)
        removePendingNotificationRequests(withIdentifiers: pending)
        let descriptors = await deliveredNotificationDescriptors()
        guard !Task.isCancelled, shouldRemoveDeliveredNotifications() else { return }
        let noNewerForegroundMessageAfterList = expectedMessageArrivalGeneration == nil
            || messageNotificationArrivalGeneration(accountRef: accountRef, groupIdHex: groupIdHex)
                == expectedMessageArrivalGeneration
        let candidateIdentifiers = DeliveredNotificationReadCleanupPolicy.identifiersToRemove(
            from: descriptors,
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            readMessageIdHexes: readMessageIdHexes,
            removeEntireConversation: conversationStillHasUnread == false && noNewerForegroundMessageAfterList,
            deliveredAtOrBefore: deliveredAtOrBefore
        )
        // Guard shared identifiers (such as `foreground-chat:`) that were reused
        // by a newer unread message before the delivered-notification listing
        // callback returned.
        let identifiers = candidateIdentifiers.filter { identifier in
            guard let admittedGeneration = latestAdmittedMessageArrivalGenerationByIdentifier[identifier] else {
                return true
            }
            return admittedGeneration <= baselineArrivalGeneration
        }
        removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// Removes delivered local notifications for waiting agent items (approvals/questions)
    /// that transitioned out of `waiting`, keyed by each item's first-event `messageIdHex`.
    func removeDeliveredNotificationsForSettledAgentItems(
        accountRef: String,
        groupIdHex: String,
        settledItemMessageIdHexes: Set<String>
    ) async {
        await reconcileDeliveredNotificationsAfterRead(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            readMessageIdHexes: settledItemMessageIdHexes,
            conversationStillHasUnread: true
        )
    }

    private func pendingNotificationDescriptors() async -> [DeliveredNotificationDescriptor] {
        if let pendingNotificationDescriptorsProvider {
            return await pendingNotificationDescriptorsProvider()
        }
        guard let center else { return [] }
        return await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                continuation.resume(returning: requests.map { DeliveredNotificationDescriptor(request: $0) })
            }
        }
    }

    private func deliveredNotificationDescriptors() async -> [DeliveredNotificationDescriptor] {
        if let deliveredNotificationDescriptorsProvider {
            return await deliveredNotificationDescriptorsProvider()
        }
        guard let center else { return [] }
        return await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                continuation.resume(
                    returning: notifications.map(DeliveredNotificationDescriptor.init(notification:))
                )
            }
        }
    }
}

/// Snapshot of a pending or delivered notification's routing metadata used by
/// read reconciliation and unlinked-account cleanup.
nonisolated struct DeliveredNotificationDescriptor: Equatable, Sendable {
    let identifier: String
    let route: LocalNotificationRoute?
    let isMessageNotification: Bool
    let isActionFailure: Bool
    let accountIdHex: String?
    let accountRef: String?
    let isAggregateOverflowSummary: Bool
    let conversationCleanupStamp: ConversationCleanupStamp?
    let deliveredDate: Date?

    init(
        identifier: String,
        route: LocalNotificationRoute?,
        isMessageNotification: Bool,
        isActionFailure: Bool,
        accountIdHex: String? = nil,
        accountRef: String? = nil,
        isAggregateOverflowSummary: Bool = false,
        conversationCleanupStamp: ConversationCleanupStamp? = nil,
        deliveredDate: Date? = nil
    ) {
        self.identifier = identifier
        self.route = route
        self.isMessageNotification = isMessageNotification
        self.isActionFailure = isActionFailure
        self.accountIdHex = accountIdHex
        self.accountRef = accountRef ?? route?.accountRef
        self.isAggregateOverflowSummary = isAggregateOverflowSummary
        self.conversationCleanupStamp = conversationCleanupStamp
        self.deliveredDate = deliveredDate
    }

    init(request: UNNotificationRequest) {
        self.init(request: request, deliveredDate: nil)
    }

    init(request: UNNotificationRequest, deliveredDate: Date?) {
        let content = request.content
        let route = LocalNotificationProjection.route(from: content.userInfo)
        self.init(
            identifier: request.identifier,
            route: route,
            isMessageNotification: NotificationActionCategory.isMessageCategory(content.categoryIdentifier),
            isActionFailure: LocalNotificationProjection.isActionFailure(from: content.userInfo),
            accountIdHex: LocalNotificationProjection.accountIdHex(from: content.userInfo),
            accountRef: content.userInfo[LocalNotificationProjection.accountRefKey] as? String,
            isAggregateOverflowSummary: LocalNotificationProjection.isAggregateOverflowSummary(from: content.userInfo),
            conversationCleanupStamp: LocalNotificationProjection.conversationCleanupStamp(from: content.userInfo),
            deliveredDate: deliveredDate
        )
    }

    init(notification: UNNotification) {
        self.init(request: notification.request, deliveredDate: notification.date)
    }
}

/// Matches pending and delivered notifications belonging to one or more
/// accounts so device unlinking withdraws every alert for the unlinked account
/// without touching other accounts or account-agnostic fallback alerts.
nonisolated enum AccountNotificationCleanupPolicy {
    /// True when a notification with the given metadata belongs to any target
    /// account id or ref. When an explicit `accountIdHex` is present, matching
    /// uses `accountIdHex` alone (even when `accountIdHexes` is empty) so label
    /// reuse can never cross accounts.
    static func matchesAccount(
        accountIdHex: String?,
        accountRef: String?,
        accountIdHexes: Set<String>,
        accountRefs: Set<String>
    ) -> Bool {
        if let accountIdHex, !accountIdHex.isEmpty {
            return accountIdHexes.contains(accountIdHex)
        }
        if let accountRef, !accountRef.isEmpty, accountRefs.contains(accountRef) {
            return true
        }
        return false
    }

    static func identifiersToRemove(
        from notifications: [DeliveredNotificationDescriptor],
        matchingAccountIdHexes accountIdHexes: Set<String>,
        accountRefs: Set<String> = []
    ) -> [String] {
        var seen = Set<String>()
        return notifications.compactMap { notification -> String? in
            guard matchesAccount(
                accountIdHex: notification.accountIdHex,
                accountRef: notification.accountRef,
                accountIdHexes: accountIdHexes,
                accountRefs: accountRefs
            ) else { return nil }
            guard !notification.identifier.isEmpty, seen.insert(notification.identifier).inserted else {
                return nil
            }
            return notification.identifier
        }
    }
}

/// Matches pending and delivered notifications belonging to one deleted or
/// locally reset conversation (messages, invitations, group membership notices,
/// and action-failure alerts) without crossing into other conversations or
/// other profiles that happen to share the same `groupIdHex`.
nonisolated enum ConversationNotificationCleanupPolicy {
    static func identifiersToRemove(
        from notifications: [DeliveredNotificationDescriptor],
        accountIdHex: String?,
        accountRef: String,
        groupIdHex: String,
        cleanupStamp: ConversationCleanupStamp? = nil
    ) -> [String] {
        guard !groupIdHex.isEmpty else { return [] }
        let targetGroup = groupIdHex.lowercased()
        let normalizedAccountIdHex = accountIdHex?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let hasTargetAccountId = !(normalizedAccountIdHex?.isEmpty ?? true)
        guard hasTargetAccountId || !accountRef.isEmpty else { return [] }

        var seen = Set<String>()
        return notifications.compactMap { notification -> String? in
            // Multi-conversation overflow summaries point at only the first folded
            // chat; removing them would drop attention for untouched chats.
            guard !notification.isAggregateOverflowSummary else {
                return nil
            }
            // Notifications admitted in this session at or after this sweep
            // belong to a recreated local chat and must survive the sweep;
            // notifications from prior launches or NSE have no matching session
            // and remain eligible for removal.
            if let cleanupStamp,
               let notificationStamp = notification.conversationCleanupStamp,
               notificationStamp.protects(against: cleanupStamp) {
                return nil
            }
            guard let route = notification.route,
                  route.groupIdHex.lowercased() == targetGroup else {
                return nil
            }
            let matchesAccount: Bool
            if let notifAccountId = notification.accountIdHex, !notifAccountId.isEmpty {
                if let normalizedAccountIdHex, !normalizedAccountIdHex.isEmpty {
                    matchesAccount = notifAccountId.lowercased() == normalizedAccountIdHex
                } else {
                    matchesAccount = notification.accountRef == accountRef
                }
            } else {
                matchesAccount = !accountRef.isEmpty && notification.accountRef == accountRef
            }
            guard matchesAccount,
                  !notification.identifier.isEmpty,
                  seen.insert(notification.identifier).inserted else {
                return nil
            }
            return notification.identifier
        }
    }
}

nonisolated enum DeliveredNotificationReadCleanupPolicy {
    static func identifiersToRemove(
        from notifications: [DeliveredNotificationDescriptor],
        accountRef: String,
        groupIdHex: String,
        readMessageIdHexes: Set<String>,
        removeEntireConversation: Bool,
        deliveredAtOrBefore: Date? = nil
    ) -> [String] {
        notifications.compactMap { notification in
            guard notification.isMessageNotification,
                  !notification.isActionFailure,
                  let route = notification.route,
                  route.accountRef == accountRef,
                  route.groupIdHex == groupIdHex
            else { return nil }
            if removeEntireConversation {
                if let cutoff = deliveredAtOrBefore,
                   let deliveredDate = notification.deliveredDate,
                   deliveredDate > cutoff {
                    guard let messageIdHex = route.messageIdHex,
                          readMessageIdHexes.contains(messageIdHex)
                    else { return nil }
                    return notification.identifier
                }
                return notification.identifier
            }
            guard let messageIdHex = route.messageIdHex,
                  readMessageIdHexes.contains(messageIdHex)
            else { return nil }
            return notification.identifier
        }
    }
}

nonisolated enum NotificationActionDeliveredNotificationPolicy {
    static func identifiersToRemove(actedNotificationIdentifier: String) -> [String] {
        [actedNotificationIdentifier]
    }
}

enum NotificationSettingsActionError: LocalizedError {
    case noActiveAccount
    case permissionDenied
    case nativePushNotConfigured
    case missingApnsToken
    case apnsTokenRefreshTimedOut
    case apnsRegistrationFailed(String)

    var errorDescription: String? {
        switch self {
        case .noActiveAccount:
            return L10n.string("No active account.")
        case .permissionDenied:
            return L10n.string("Notifications are disabled in system settings.")
        case .nativePushNotConfigured:
            return L10n.string("Native push server configuration is missing.")
        case .missingApnsToken:
            return L10n.string("APNS has not returned a device token yet.")
        case .apnsTokenRefreshTimedOut:
            return L10n.string("APNS did not return a new device token in time. Try again, or check notification permission in Settings.")
        case let .apnsRegistrationFailed(message):
            return L10n.formatted("APNS registration failed: %@", message)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppNotifications.shared.installDelegate()
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        AppNotifications.shared.recordDeviceToken(deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        AppNotifications.shared.recordRegistrationFailure(error)
    }
}

/// Apple documents concurrent access to the shared center as safe. Keep this
/// exception local to the SDK handle; request/category payloads are transferred
/// into mutexes and mutations retain their existing serial queue order.
/// https://developer.apple.com/documentation/usernotifications/unusernotificationcenter
// swiftlint:disable:next no_unchecked_sendable
nonisolated private struct NotificationCenterReference: @unchecked Sendable {
    let value: UNUserNotificationCenter
}
