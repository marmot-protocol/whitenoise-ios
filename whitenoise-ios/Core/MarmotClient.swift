import Foundation
import OSLog
import Synchronization
@preconcurrency import MarmotKit

nonisolated struct TimelineReadMarkResult {
    let messageIdHex: String
    let row: ChatListRowFfi?
    let succeeded: Bool
    let failureCategory: String?

    init(
        messageIdHex: String,
        row: ChatListRowFfi?,
        succeeded: Bool,
        failureCategory: String? = nil
    ) {
        self.messageIdHex = messageIdHex
        self.row = row
        self.succeeded = succeeded
        self.failureCategory = failureCategory
    }
}

/// Thin wrapper around the UniFFI-generated `Marmot` handle.
///
/// Centralizes the on-disk root path, bootstrap relay set, and the few places
/// the iOS app needs to make blocking-ish startup choices. Everything else
/// the app does goes through the underlying `Marmot` instance directly.
///
/// Many generated calls are synchronous and read storage. Put each in an
/// `@concurrent` method: it leaves the caller's actor, usually the main one, and
/// runs at the caller's priority.
nonisolated final class MarmotClient: Sendable {
    private static let coldBootstrapLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "cold-bootstrap"
    )

    private static let readMarkLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "read-mark"
    )

    /// Seed relays used to start the Rust relay plane and bootstrap new local
    /// identities. Per-account relay lists live in Marmot after setup.
    static let seedRelays = AppContainerConfig.seedRelays

    let marmot: Marmot
    /// Whether this build's IPF reports destination was accepted. It is set
    /// once from build settings at construction and never changes at runtime.
    let moderationReportingAvailable: Bool
    let rootPath: String
    let relayUrls: [String]
    /// Durable transport-cursor policy this runtime was constructed with.
    let cursorPersistence: CursorPersistenceFfi
    let productConfig: ProductAnalyticsBuildConfig
    let telemetryConfig: TelemetryBuildConfig
    private let attachmentPolicyBridgeStorage: Mutex<AttachmentPolicyBridge>

    var attachmentPolicyBridge: AttachmentPolicyBridge {
        attachmentPolicyBridgeStorage.withLock { $0 }
    }

    convenience init() throws {
        try self.init(rootPath: AppContainerConfig.productionMarmotRoot().path, relayUrls: Self.seedRelays)
    }

    /// Designated init that lets callers override the on-disk root, relay set,
    /// and cursor policy. The app's durable runtime is constructed by the
    /// lifecycle coordinator with `.advance`; short-lived background passes
    /// use `.frozen` so they cannot ratchet the durable transport-cursor floor.
    /// Throwing because the keychain-backed account store can fail to
    /// initialize (account secrets are stored in the Keychain, not on disk).
    convenience init(
        rootPath: String,
        relayUrls: [String],
        cursorPersistence: CursorPersistenceFfi = .advance,
        attachmentPolicyBridge: AttachmentPolicyBridge = .shared
    ) throws {
        try self.init(
            rootPath: rootPath,
            relayUrls: relayUrls,
            cursorPersistence: cursorPersistence,
            telemetryConfig: TelemetryBuildConfig.current(),
            attachmentPolicyBridge: attachmentPolicyBridge
        )
    }

    init(
        rootPath: String,
        relayUrls: [String],
        cursorPersistence: CursorPersistenceFfi,
        telemetryConfig: TelemetryBuildConfig,
        attachmentPolicyBridge: AttachmentPolicyBridge = .shared
    ) throws {
        let constructionStartedAt = ContinuousClock.now
        self.rootPath = rootPath
        self.relayUrls = relayUrls
        self.cursorPersistence = cursorPersistence
        self.telemetryConfig = telemetryConfig
        self.attachmentPolicyBridgeStorage = Mutex(attachmentPolicyBridge)
        self.productConfig = .current()
        // Every MarmotKit constructor opens with device groups (multi-device) on.
        self.marmot = try Marmot.newWithConfiguration(
            rootPath: rootPath,
            relayUrls: relayUrls,
            options: MarmotOptions(cursorPersistence: cursorPersistence, clientName: "whitenoise",
                devicePlatform: AppContainerConfig.marmotDevicePlatform,
                attachmentAcquisitionMode: .hostManaged,
                moderationReportConfig: ModerationReportBuildConfig.current()?.ffi,
                deployment: marmotDeploymentWhiteNoise())
        )
        moderationReportingAvailable = marmot.moderationReportingAvailable()
        // Opt-in startup capture must begin before the first account read.
        if StartupDiagnosticsPreference.isEnabled() {
            try? marmot.setStartupDiagnosticsEnabled(enabled: true)
        }
        // The audit source must be set before any account opens: an open
        // recorder keeps the source it started with.
        do {
            _ = try marmot.setAuditLogSource(source: telemetryConfig.auditLogSource())
        } catch {
            Self.coldBootstrapLog.error("audit_log_source_rejected")
        }
        // A rejected audit destination must not block startup; recordings stay local.
        do {
            _ = try marmot.setAuditOtlpConfigV5(config: telemetryConfig.auditOtlpConfig())
        } catch {
            Self.coldBootstrapLog.error("audit_otlp_config_rejected")
        }
        Self.coldBootstrapLog.info(
            "runtime_constructed duration_ms=\(Self.elapsedMilliseconds(since: constructionStartedAt), format: .fixed(precision: 0), privacy: .public)"
        )
    }

    @concurrent
    func messageEditHistory(
        accountRef: String, groupID: String, messageID: String,
        before: TimelineEditVersionFfi?
    ) async throws -> TimelineEditHistoryPageFfi {
        try marmot.messageEditHistory(accountRef: accountRef, groupIdHex: groupID,
            targetMessageIdHex: messageID, beforeEditedAt: before?.editedAt,
            beforeMessageIdHex: before?.messageIdHex, limit: 100)
    }

    func freshRuntime() throws -> MarmotClient {
        try MarmotClient(rootPath: rootPath, relayUrls: relayUrls, cursorPersistence: cursorPersistence,
                         attachmentPolicyBridge: attachmentPolicyBridge)
    }

    /// The lifecycle binds factory-created clients to its owner before startup.
    /// Keep the reference synchronized because clients also start off MainActor.
    @MainActor
    func bindAttachmentPolicyBridge(_ bridge: AttachmentPolicyBridge) {
        let previous = attachmentPolicyBridgeStorage.withLock { current in
            let previous = current
            current = bridge
            return previous
        }
        if previous !== bridge {
            previous.detach(client: self)
        }
    }

    /// Lists local accounts off the main actor. `Marmot.listAccounts()` is a
    /// synchronous FFI call that reads Keychain/storage, so running it inline on
    /// MainActor would block the UI (#51).
    @concurrent
    func listAccounts() async throws -> [AccountSummaryFfi] {
        try marmot.listAccounts()
    }

    @concurrent
    func onboardingSnapshot(accountID: String) async throws -> OnboardingSnapshotFfi? {
        try marmot.onboardingSnapshot(accountRef: accountID)
    }

    @concurrent
    func subscribeOnboarding(accountID: String) async throws -> OnboardingSubscription {
        try marmot.subscribeOnboarding(accountRef: accountID)
    }

    /// Reads the durable generated-identity setup state off MainActor. Demo
    /// setup uses this local milestone instead of guessing when its KeyPackage
    /// publication has finished.
    @concurrent
    func accountSetupReadiness(accountRef: String) async throws -> AccountSetupReadinessFfi {
        try marmot.accountSetupReadiness(accountRef: accountRef)
    }

    /// Reads the active account's locally cached kind-3 follow list without
    /// blocking SwiftUI on the generated synchronous FFI call.
    @concurrent
    func accountFollows(accountRef: String) async throws -> Set<String> {
        Set(try marmot.accountFollows(accountRef: accountRef).map { $0.lowercased() })
    }

    /// Resolves one follow relationship from Marmot's local kind-3 cache.
    @concurrent
    func isFollowing(accountRef: String, userRef: String) async throws -> Bool {
        try marmot.isFollowing(accountRef: accountRef, userRef: userRef)
    }

    /// Publishes a follow-list replacement through Marmot and reports the
    /// resulting relationship rather than assuming the requested mutation.
    func setFollowing(
        accountRef: String,
        accountIdHex: String,
        isFollowing: Bool
    ) async throws -> Bool {
        let normalizedAccountId = accountIdHex.lowercased()
        let updated = if isFollowing {
            try await marmot.followUser(
                accountRef: accountRef,
                userRef: normalizedAccountId
            )
        } else {
            try await marmot.unfollowUser(
                accountRef: accountRef,
                userRef: normalizedAccountId
            )
        }
        return updated.contains { $0.caseInsensitiveCompare(normalizedAccountId) == .orderedSame }
    }

    /// Reads the durable chat-list projection off the main actor. Chat-list
    /// screens call this on account bind and pull-to-refresh, and the generated
    /// `Marmot.chatList` binding is a synchronous storage read.
    @concurrent
    func chatList(
        accountRef: String,
        includeArchived: Bool
    ) async throws -> [ChatListRowFfi] {
        try marmot.chatList(accountRef: accountRef, includeArchived: includeArchived)
    }

    /// Reads one known chat-list row without transferring the complete list.
    @concurrent
    func chatListRow(accountRef: String, groupIdHex: String) async throws -> ChatListRowFfi? {
        try marmot.chatListRow(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Reads metadata-only composer drafts off the main actor. Attachment
    /// plaintext is deliberately omitted by the binding until one conversation
    /// is opened.
    @concurrent
    func messageDrafts(accountRef: String) async throws -> [MessageDraftSummaryFfi] {
        try marmot.messageDrafts(accountRef: accountRef)
    }

    /// Hydrates one composer draft, including attachment plaintext, off the main
    /// actor so opening a media-heavy draft cannot block SwiftUI.
    @concurrent
    func messageDraft(accountRef: String, groupIdHex: String) async throws -> MessageDraftFfi? {
        try marmot.messageDraft(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Persists one complete composer draft in the account's encrypted
    /// SQLCipher store without performing synchronous FFI work on MainActor.
    @concurrent
    func saveMessageDraft(
        accountRef: String,
        groupIdHex: String,
        content: String,
        replyToMessageIdHex: String?,
        mediaAttachments: [MessageDraftAttachmentFfi]
    ) async throws -> MessageDraftFfi {
        try marmot.saveMessageDraft(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            content: content,
            replyToMessageIdHex: replyToMessageIdHex,
            mediaAttachments: mediaAttachments
        )
    }

    /// Deletes one composer draft from the encrypted account store.
    @concurrent
    func deleteMessageDraft(accountRef: String, groupIdHex: String) async throws {
        try marmot.deleteMessageDraft(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Reads everything required for all account and application badges in one
    /// local aggregate call, including manual-only reminders; pending invitations are excluded.
    @concurrent
    func accountUnreadSummaries() async throws -> [AccountUnreadFfi] {
        try marmot.accountUnreadSummary()
    }

    /// Reads published account relay-list projections off the main actor.
    /// `Marmot.accountRelayLists` is synchronous FFI backed by local storage, so
    /// MainActor-bound settings screens should await this wrapper.
    @concurrent
    func accountRelayLists(accountRef: String) async throws -> AccountRelayListsFfi {
        try marmot.accountRelayLists(accountRef: accountRef)
    }

    /// Applies the relay plane's exact dial-boundary policy off the main actor.
    /// Results preserve input order and cardinality, including rejected URLs.
    @concurrent
    func classifyRelayEndpoints(_ endpoints: [String]) async -> [RelayEndpointClassificationFfi] {
        marmot.classifyRelayEndpoints(endpoints: endpoints)
    }

    /// Normalizes a staged recipient reference off the main actor.
    /// `Marmot.normalizeMemberRef` is a synchronous FFI call (bech32/TLV decode
    /// plus possible relay-hint normalization), so running it inline on the
    /// MainActor blocks the UI on every add / QR scan / submit. Offloading it
    /// here lets the add-members / new-chat paths read as a plain `await` and
    /// only hop back to the MainActor to stage the result (#260).
    @concurrent
    func normalizeMemberRef(memberRef: String) async throws -> MemberRefFfi {
        try marmot.normalizeMemberRef(memberRef: memberRef)
    }

    /// Normalizes a scanned or deep-linked public-key reference off the main
    /// actor. `Marmot.accountIdHex` is synchronous FFI, so profile presentation
    /// must await this wrapper instead of decoding attacker-influenced input on
    /// the MainActor (#297).
    @concurrent
    func accountIdHex(reference: String) async -> String? {
        marmot.accountIdHex(reference: reference)
    }

    @concurrent
    func randomProfilePseudonym() async -> String {
        marmot.randomProfilePseudonym()
    }

    /// Parses markdown off the main actor. `Marmot.parseMarkdown(text:)` is a
    /// synchronous `rustCall()` binding whose cost scales with message length,
    /// so running it inline on MainActor stalls the composer/send animation for
    /// long messages. Offloading here keeps the send path's optimistic-record
    /// build off the UI thread (#226).
    @concurrent
    func parseMarkdown(text: String) async -> MarkdownDocumentFfi {
        marmot.parseMarkdown(text: text)
    }

    /// Reads notification settings off the main actor before deciding which
    /// local accounts should refresh native push registration.
    @concurrent
    func nativePushEnabledAccountRefs(accountRefs: [String]) async -> [String] {
        NativePushRegistrationPolicy.enabledAccountRefs(accountRefs: accountRefs) { accountRef in
            try? marmot.notificationSettings(accountRef: accountRef)
        }
    }

    /// Reads notification settings off the main actor. The generated Marmot
    /// binding is synchronous storage FFI, so settings screens should await this
    /// wrapper instead of touching the handle on MainActor.
    @concurrent
    func notificationSettings(accountRef: String) async throws -> NotificationSettingsFfi {
        try marmot.notificationSettings(accountRef: accountRef)
    }

    /// Writes the local-notification preference off the main actor. The
    /// generated Marmot binding is synchronous storage FFI.
    @concurrent
    func setLocalNotificationsEnabled(
        accountRef: String,
        enabled: Bool
    ) async throws -> NotificationSettingsFfi {
        try marmot.setLocalNotificationsEnabled(accountRef: accountRef, enabled: enabled)
    }

    /// Reads the native-push registration off the main actor. The generated
    /// Marmot binding is synchronous storage FFI.
    @concurrent
    func pushRegistration(accountRef: String) async throws -> PushRegistrationFfi? {
        try marmot.pushRegistration(accountRef: accountRef)
    }

    /// Reads the local-notification preference off the main actor. Presentation
    /// should fail open if storage is temporarily unavailable.
    @concurrent
    func localNotificationsEnabledForPresentation(accountRef: String) async -> Bool {
        do {
            return try marmot.notificationSettings(accountRef: accountRef).localNotificationsEnabled
        } catch {
            return true
        }
    }

    /// Reveals the account's raw `nsec1…` backup off the main actor. Logged to
    /// the per-account audit log and marks the key as handled insecurely.
    @concurrent
    func revealNsec(accountRef: String) async throws -> String {
        try marmot.revealNsec(accountRef: accountRef)
    }

    /// Exports a NIP-49 `ncryptsec1…` backup off the main actor. The Rust
    /// boundary zeroes the passphrase copy; the export is audit-logged without
    /// downgrading key-security metadata.
    @concurrent
    func exportEncryptedSecretKey(accountRef: String, passphrase: String) async throws -> String {
        try marmot.exportEncryptedSecretKey(accountRef: accountRef, passphrase: passphrase)
    }

    /// Destructive sign-out: leave MLS groups, delete relay KeyPackages, and
    /// wipe all local account state. Returns per-stage outcomes for UI.
    func signOutAndWipe(accountRef: String) async throws -> WipeOutcomeFfi {
        try await marmot.signOutAndWipe(accountRef: accountRef)
    }

    /// Non-destructive sign-out: deactivate the account while preserving its
    /// local store, keys, media, and drafts for a later sign-in.
    func signOut(accountRef: String, deleteKeyPackages: Bool = true) async throws -> SignOutOutcomeFfi {
        try await marmot.signOut(accountRef: accountRef, deleteKeyPackages: deleteKeyPackages)
    }

    /// Reactivates a locally signed-out account without re-importing keys.
    func signInAccount(accountRef: String) async throws -> AccountSummaryFfi {
        try await marmot.signInAccount(accountRef: accountRef)
    }

    @concurrent
    func auditLogSettings() async throws -> AuditLogSettingsFfi {
        try marmot.auditLogSettings()
    }

    @concurrent
    func auditLogFiles() async throws -> [AuditLogFileFfi] {
        try marmot.auditLogFiles()
    }

    /// Per-profile v5 audit delivery state from local files; never dials.
    @concurrent
    func auditDeliveryStatus() async throws -> [AuditDeliveryStatusV5Ffi] {
        try marmot.auditDeliveryStatusV5()
    }

    /// Runs MDK's manual audit delivery pass, which also lifts a paused delivery.
    func resumeAuditDelivery() async throws {
        _ = try await marmot.postAuditLogTrackerUpdateV5()
    }

    @concurrent
    func auditLogRetention() async throws -> AuditLogRetentionFfi {
        try marmot.auditLogRetention()
    }

    /// Persists the device-wide policy and returns the clamped value MDK stored.
    @concurrent
    func setAuditLogRetention(_ retention: AuditLogRetentionFfi) async throws -> AuditLogRetentionFfi {
        try marmot.setAuditLogRetention(retention: retention)
    }

    @concurrent
    func auditFileRows() async throws -> [AuditFileRow] {
        AuditFileRowProjection.rows(from: try marmot.auditLogFiles())
    }

    @concurrent
    func privacySecuritySettingsProjection() async throws -> PrivacySecuritySettingsProjection {
        try PrivacySecuritySettingsProjection(
            usageEnabled: marmot.usageDiagnosticsSettings().decision == .granted,
            auditSettings: PrivacyAuditSettingsProjection(settings: marmot.auditLogSettings()),
            auditFileRows: AuditFileRowProjection.rows(from: marmot.auditLogFiles())
        )
    }

    @concurrent
    func markTimelineMessagesRead(
        accountRef: String,
        groupIdHex: String,
        messageIdHexes: [String]
    ) async -> [TimelineReadMarkResult] {
        messageIdHexes.map { messageIdHex in
            do {
                let row = try marmot.markTimelineMessageRead(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex
                )
                return TimelineReadMarkResult(messageIdHex: messageIdHex, row: row, succeeded: true)
            } catch {
                let category = Self.readMarkFailureCategory(for: error)
                Self.readMarkLog.error(
                    """
                    markTimelineMessageRead rejected \
                    group=\(groupIdHex, privacy: .private(mask: .hash)) \
                    message=\(messageIdHex, privacy: .private(mask: .hash)) \
                    category=\(category, privacy: .public)
                    """
                )
                return TimelineReadMarkResult(
                    messageIdHex: messageIdHex,
                    row: nil,
                    succeeded: false,
                    failureCategory: category
                )
            }
        }
    }

    static func readMarkFailureCategory(for error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if error is ForegroundRuntimeMutationError { return "runtime_unavailable" }
        if let marmotError = error as? MarmotKitError {
            switch marmotError {
            case .StorageClosed: return "storage_closed"
            case .RuntimeBusy: return "runtime_busy"
            case .Io: return "io"
            default: return "marmot_error"
            }
        }
        return "other"
    }

    /// Sets or clears a manual unread reminder without blocking MainActor on
    /// the synchronous storage-backed FFI command.
    @concurrent
    func setChatManuallyUnread(
        accountRef: String,
        groupIdHex: String,
        manuallyUnread: Bool
    ) async throws -> ChatListRowFfi? {
        try marmot.setChatManuallyUnread(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            manuallyUnread: manuallyUnread
        )
    }

    /// Updates the device-local pinned section off MainActor. Marmot returns
    /// the complete authoritative order and publishes a full chat-list
    /// subscription snapshot for row projection updates.
    @concurrent
    func setChatPinned(
        accountRef: String,
        groupIdHex: String,
        pinned: Bool
    ) async throws -> ChatPinStateFfi {
        try marmot.setChatPinned(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            pinned: pinned
        )
    }

    /// Reorders the complete device-local pinned section off MainActor.
    @concurrent
    func setPinnedChatOrder(
        accountRef: String,
        orderedGroupIds: [String]
    ) async throws -> ChatPinStateFfi {
        try marmot.setPinnedChatOrder(
            accountRef: accountRef,
            orderedGroupIds: orderedGroupIds
        )
    }

    @concurrent
    func initializeChatReadState(
        accountRef: String,
        groupIdHex: String
    ) async throws -> ChatListRowFfi? {
        try marmot.initializeChatReadState(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    @concurrent
    func timelineMessages(
        accountRef: String,
        query: TimelineMessageQueryFfi
    ) async throws -> TimelinePageFfi {
        try marmot.timelineMessages(accountRef: accountRef, query: query)
    }

    @concurrent
    func getBlockedUsers(accountRef: String) async throws -> [BlockedUserFfi] {
        try Task.checkCancellation()
        return try marmot.getBlockedUsers(accountRef: accountRef)
    }

    nonisolated enum TimelineMessageLookupResult {
        case found(TimelineMessageRecordFfi)
        case notFound
        case inconclusive
    }

    @concurrent
    func findTimelineMessageStatus(
        accountRef: String,
        groupIdHex: String,
        messageIdHex: String,
        anchorTimelineAt: UInt64? = nil,
        pageSize: UInt32 = 100,
        maxPages: Int = 5
    ) async throws -> TimelineMessageLookupResult {
        if let anchorTimelineAt {
            let pointPage = try marmot.timelineMessages(
                accountRef: accountRef,
                query: TimelineMessageQueryFfi(
                    groupIdHex: groupIdHex,
                    search: nil,
                    sender: nil,
                    since: anchorTimelineAt,
                    until: anchorTimelineAt,
                    cursorGroupId: nil,
                    before: nil,
                    beforeMessageId: nil,
                    after: nil,
                    afterMessageId: nil,
                    limit: pageSize
                )
            )
            let targetId = messageIdHex.trimmingCharacters(in: .whitespacesAndNewlines)
            if let match = pointPage.messages.reversed().first(where: {
                $0.messageIdHex.caseInsensitiveCompare(targetId) == .orderedSame
            }) {
                return .found(match)
            }
        }
        return try Self.findTimelineMessageStatus(
            messageIdHex: messageIdHex,
            pageSize: pageSize,
            maxPages: maxPages
        ) { before, beforeMessageId, limit in
            try marmot.timelineMessages(
                accountRef: accountRef,
                query: TimelineMessageQueryFfi(
                    groupIdHex: groupIdHex,
                    search: nil,
                    sender: nil,
                    since: nil,
                    until: nil,
                    cursorGroupId: nil,
                    before: before,
                    beforeMessageId: beforeMessageId,
                    after: nil,
                    afterMessageId: nil,
                    limit: limit
                )
            )
        }
    }

    @concurrent
    func findTimelineMessage(
        accountRef: String,
        groupIdHex: String,
        messageIdHex: String,
        pageSize: UInt32 = 100,
        maxPages: Int = 5
    ) async throws -> TimelineMessageRecordFfi? {
        switch try await findTimelineMessageStatus(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            messageIdHex: messageIdHex,
            pageSize: pageSize,
            maxPages: maxPages
        ) {
        case .found(let record): return record
        case .notFound, .inconclusive: return nil
        }
    }

    nonisolated static func findTimelineMessage(
        messageIdHex: String,
        pageSize: UInt32 = 100,
        maxPages: Int = 5,
        readPage: (_ before: UInt64?, _ beforeMessageId: String?, _ limit: UInt32) throws -> TimelinePageFfi
    ) throws -> TimelineMessageRecordFfi? {
        switch try findTimelineMessageStatus(
            messageIdHex: messageIdHex,
            pageSize: pageSize,
            maxPages: maxPages,
            readPage: readPage
        ) {
        case .found(let record): return record
        case .notFound, .inconclusive: return nil
        }
    }

    nonisolated static func findTimelineMessageStatus(
        messageIdHex: String,
        pageSize: UInt32 = 100,
        maxPages: Int = 5,
        readPage: (_ before: UInt64?, _ beforeMessageId: String?, _ limit: UInt32) throws -> TimelinePageFfi
    ) throws -> TimelineMessageLookupResult {
        let targetId = messageIdHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetId.isEmpty, pageSize > 0, maxPages > 0 else { return .inconclusive }
        var before: UInt64?
        var beforeMessageId: String?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page = try readPage(before, beforeMessageId, pageSize)
            try Task.checkCancellation()
            if let match = page.messages.reversed().first(where: {
                $0.messageIdHex.caseInsensitiveCompare(targetId) == .orderedSame
            }) {
                return .found(match)
            }
            guard page.hasMoreBefore, let oldest = page.messages.first else {
                return .notFound
            }
            let nextBefore = oldest.timelineAt
            let nextBeforeMessageId = oldest.messageIdHex
            if before == nextBefore, beforeMessageId == nextBeforeMessageId {
                return .inconclusive
            }
            before = nextBefore
            beforeMessageId = nextBeforeMessageId
        }
        return .inconclusive
    }

    /// Materializes a live group-state subscription snapshot off the main actor.
    /// `GroupStateSubscription.snapshot()` is synchronous and may touch Marmot
    /// storage while building the current group record.
    @concurrent
    func groupStateSubscriptionSnapshot(
        _ subscription: GroupStateSubscription
    ) async -> AppGroupRecordFfi? {
        subscription.snapshot()
    }

    @concurrent
    func exportConversationTranscript(
        accountRef: String,
        group: AppGroupRecordFfi
    ) async throws -> URL {
        let messages = try ConversationTranscriptExport.fetchAllMessages(
            marmot: marmot,
            accountRef: accountRef,
            groupIdHex: group.groupIdHex
        )
        try Task.checkCancellation()
        let document = ConversationTranscriptExport.makeDocument(group: group, messages: messages)
        let data = try ConversationTranscriptExport.encodeJSON(document)
        return try ConversationTranscriptExport.writeTemporaryFile(
            data: data,
            groupIdHex: group.groupIdHex
        )
    }

    @concurrent
    func listMedia(
        accountRef: String,
        groupIdHex: String,
        limit: UInt32? = nil
    ) async throws -> [MediaRecordFfi] {
        try marmot.listMedia(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            limit: limit
        )
    }

    /// Reads profile/display-name projections off the main actor so SwiftUI row
    /// rendering can consume an app-owned cache instead of synchronously
    /// touching Marmot storage.
    func profileProjections(for requests: [ProfileProjectionRequest]) async -> [String: ProfileDisplayProjection] {
        await Self.profileProjections(for: requests, marmot: marmot)
    }

    /// Throwing read for callers that must distinguish "no kind:0 exists"
    /// from a failed read — the projection batch above erases errors with
    /// `try?`, so its output can't gate a destructive publish.
    @concurrent
    func userProfileForEditing(accountIdHex: String) async throws -> UserProfileMetadataFfi? {
        try marmot.userProfile(accountIdHex: accountIdHex)
    }

    @concurrent
    static func profileProjections(
        for requests: [ProfileProjectionRequest],
        marmot: Marmot
    ) async -> [String: ProfileDisplayProjection] {
        var projections: [String: ProfileDisplayProjection] = [:]
        for start in stride(from: 0, to: requests.count, by: 100) {
            let page = Array(requests[start..<min(start + 100, requests.count)])
            let rows = try? marmot.cachedIdentityProjections(
                accountIdHexes: page.map(\.accountIdHex)
            )
            for (index, request) in page.enumerated() {
                let row = rows.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                let profile = row?.profile
                projections[request.accountIdHex] = ProfileDisplayProjection(
                    profile: profile,
                    projectedName: profile?.displayName ?? profile?.name,
                    localAccountLabel: request.localAccountLabel ?? row?.localLabel
                )
            }
        }
        return projections
    }

    func existingDirectConversation(
        accountRef: String,
        peerAccountId: String
    ) async throws -> ExistingDirectConversationFfi? {
        try await marmot.existingDirectConversation(
            accountRef: accountRef,
            peerAccountId: peerAccountId
        )
    }

    /// Reuses or creates the canonical direct chat and returns its group id.
    /// Success means local state is canonical, not that the Welcome arrived.
    func startDirectConversation(
        accountRef: String,
        peerAccountId: String
    ) async throws -> String {
        try await marmot.startDirectConversation(
            accountRef: accountRef,
            peerAccountId: peerAccountId
        )
    }

    // MARK: - Group mutations & reads

    /// Group/message mutation and read wrappers. The generated `Marmot`
    /// bindings are already `async throws` (they suspend, not block), so these
    /// forward directly, without `@concurrent`, exactly like `signOutAndWipe`.
    /// Routing them here keeps the raw handle out of feature code (the one
    /// seam).
    /// Creates and invites go ahead with the members MDK can reach; read
    /// `memberOutcomes` for the rest. A missing group or summary means nothing changed.

    func createGroupWithOptionsDetailed(
        accountRef: String,
        name: String,
        memberRefs: [String],
        options: CreateGroupOptionsFfi
    ) async throws -> DetailedGroupCreationResultFfi {
        try await marmot.createGroupWithOptionsDetailed(
            accountRef: accountRef,
            name: name,
            memberRefs: memberRefs,
            options: options
        )
    }

    func prewarmGroupMemberKeyPackages(
        accountRef: String,
        memberRefs: [String]
    ) async throws -> MemberKeyPackagePrewarmSummaryFfi {
        try await marmot.prewarmGroupMemberKeyPackages(
            accountRef: accountRef,
            memberRefs: memberRefs
        )
    }

    func setGroupArchived(accountRef: String, groupIdHex: String, archived: Bool) async throws -> AppGroupRecordFfi {
        try await marmot.setGroupArchived(accountRef: accountRef, groupIdHex: groupIdHex, archived: archived)
    }

    func sendText(accountRef: String, groupIdHex: String, text: String) async throws -> SendSummaryFfi {
        try await marmot.sendText(accountRef: accountRef, groupIdHex: groupIdHex, text: text)
    }

    /// Re-drives a group's committed-but-undelivered messages to the relays
    /// without minting new events.
    func retryGroupConvergence(accountRef: String, groupIdHex: String) async throws -> SendSummaryFfi {
        try await marmot.retryGroupConvergence(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Pumps every account worker's relay catch-up — the same recovery the
    /// app runs on foreground activation.
    func catchUpAccounts() async throws {
        try await marmot.catchUpAccounts()
    }

    /// Wakes MDK's exact durable outbound retries after the host observes that
    /// connectivity is usable again. This does not create a new app event.
    func notifyConnectivityRestored() async throws {
        try await marmot.notifyConnectivityRestored()
    }

    /// Removes a failed own send from this device and publishes nothing.
    func discardFailedSend(accountRef: String, groupIdHex: String, messageIdHex: String) async throws -> DiscardFailedSendResultFfi {
        try await marmot.discardFailedSend(accountRef: accountRef, groupIdHex: groupIdHex, messageIdHex: messageIdHex)
    }

    func replyToMessage(accountRef: String, groupIdHex: String, targetMessageId: String, text: String) async throws -> SendSummaryFfi {
        try await marmot.replyToMessage(accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: targetMessageId, text: text)
    }

    func uploadMedia(accountRef: String, groupIdHex: String, request: MediaUploadRequestFfi) async throws -> MediaUploadResultFfi {
        try await marmot.uploadMedia(accountRef: accountRef, groupIdHex: groupIdHex, request: request)
    }

    /// File-backed upload; `control` is the only cancellation input and must be
    /// fresh for this call. Keep every source file in place until it returns.
    func uploadMediaFiles(accountRef: String, groupIdHex: String, request: MediaFileUploadRequestFfi,
                          control: MediaFileTransferControlFfi) async throws -> MediaUploadResultFfi {
        try await marmot.uploadMediaFiles(accountRef: accountRef, groupIdHex: groupIdHex,
            request: request, control: control)
    }

    func downloadMedia(
        accountRef: String,
        groupIdHex: String,
        messageIdHex: String,
        reference: MediaAttachmentReferenceFfi
    ) async throws -> MediaDownloadResultFfi {
        try await marmot.downloadMedia(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            messageIdHex: messageIdHex,
            reference: reference
        )
    }

    func inviteMembersDetailed(
        accountRef: String,
        groupIdHex: String,
        memberRefs: [String],
        initialAdminRefs: [String] = []
    ) async throws -> GroupInviteResultFfi {
        if initialAdminRefs.isEmpty {
            return try await marmot.inviteMembersDetailed(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                memberRefs: memberRefs
            )
        }
        return try await marmot.inviteMembersDetailedWithInitialAdmins(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            memberRefs: memberRefs,
            initialAdminRefs: initialAdminRefs
        )
    }

    func acceptGroupInvite(accountRef: String, groupIdHex: String) async throws -> AppGroupRecordFfi {
        try await marmot.acceptGroupInvite(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func declineGroupInvite(accountRef: String, groupIdHex: String) async throws -> GroupInviteDeclineResultFfi {
        try await marmot.declineGroupInvite(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func removeMembersDetailed(accountRef: String, groupIdHex: String, memberRefs: [String]) async throws -> GroupMutationResultFfi {
        try await marmot.removeMembersDetailed(accountRef: accountRef, groupIdHex: groupIdHex, memberRefs: memberRefs)
    }

    func promoteAdminDetailed(accountRef: String, groupIdHex: String, memberRef: String) async throws -> GroupMutationResultFfi {
        try await marmot.promoteAdminDetailed(accountRef: accountRef, groupIdHex: groupIdHex, memberRef: memberRef)
    }

    func demoteAdminDetailed(accountRef: String, groupIdHex: String, memberRef: String) async throws -> GroupMutationResultFfi {
        try await marmot.demoteAdminDetailed(accountRef: accountRef, groupIdHex: groupIdHex, memberRef: memberRef)
    }

    func selfDemoteAdminDetailed(accountRef: String, groupIdHex: String) async throws -> GroupMutationResultFfi {
        try await marmot.selfDemoteAdminDetailed(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func enableGroupDisbanding(accountRef: String, groupIdHex: String) async throws -> GroupMutationResultFfi {
        try await marmot.enableGroupDisbanding(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func disbandGroup(accountRef: String, groupIdHex: String) async throws -> DisbandRequestFfi {
        try await marmot.disbandGroup(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func acknowledgeDisbandFailure(accountRef: String, groupIdHex: String) async throws -> Bool {
        try await marmot.acknowledgeDisbandFailure(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// The group's owed and permanently refused relays for this device's
    /// confirmed changes; nil once nothing is owed and every refusal is acknowledged.
    func groupCommitDelivery(accountRef: String, groupIdHex: String) async throws -> GroupCommitDeliveryFfi? {
        try await marmot.groupCommitDelivery(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    /// Admits one group-change attempt after the user accepts an advisory refusal.
    /// `false` means the condition already lifted; retrying is still correct.
    func acknowledgeGroupChangeAdvisory(
        _ advisory: GroupChangeAdvisory, accountRef: String, groupIdHex: String
    ) async throws -> Bool {
        switch advisory {
        case .catchingUp:
            try await marmot.acknowledgeGroupCatchingUp(accountRef: accountRef, groupIdHex: groupIdHex)
        case .commitUndelivered:
            try await marmot.acknowledgeGroupCommitUndelivered(accountRef: accountRef, groupIdHex: groupIdHex)
        }
    }

    func updateGroupProfile(accountRef: String, groupIdHex: String, name: String?, description: String?) async throws -> SendSummaryFfi {
        try await marmot.updateGroupProfile(accountRef: accountRef, groupIdHex: groupIdHex, name: name, description: description)
    }

    func updateGroupAvatarUrl(accountRef: String, groupIdHex: String, url: String?, dim: String?, thumbhash: String?) async throws -> SendSummaryFfi {
        try await marmot.updateGroupAvatarUrl(accountRef: accountRef, groupIdHex: groupIdHex, url: url, dim: dim, thumbhash: thumbhash)
    }

    func updateGroupImage(
        accountRef: String,
        groupIdHex: String,
        plaintext: Data,
        mediaType: String
    ) async throws -> SendSummaryFfi {
        try await marmot.updateGroupImage(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            plaintext: plaintext,
            mediaType: mediaType
        )
    }

    func clearGroupImage(accountRef: String, groupIdHex: String) async throws -> SendSummaryFfi {
        try await marmot.clearGroupImage(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func downloadGroupBlossomImage(accountRef: String, groupIdHex: String) async throws -> Data {
        try await marmot.downloadGroupBlossomImage(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func downloadProfileImage(
        accountRef: String,
        profileAccountIdHex: String,
        url: String,
        maxBytes: UInt64
    ) async throws -> Data {
        try await marmot.downloadProfileImage(
            accountRef: accountRef,
            profileAccountIdHex: profileAccountIdHex,
            url: url,
            maxBytes: maxBytes
        )
    }

    func updateMessageRetention(accountRef: String, groupIdHex: String, disappearingMessageSecs: UInt64) async throws -> SendSummaryFfi {
        try await marmot.updateMessageRetention(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            disappearingMessageSecs: disappearingMessageSecs
        )
    }

    func sweepExpiredRetention(
        accountRef: String,
        nowMs: UInt64
    ) async throws -> RetentionSweepReportFfi {
        try await marmot.sweepExpiredRetention(accountRef: accountRef, nowMs: nowMs)
    }

    func nextRetentionSweepDue(
        accountRef: String,
        nowMs: UInt64
    ) async throws -> RetentionSweepDueFfi {
        try await marmot.nextRetentionSweepDue(accountRef: accountRef, nowMs: nowMs)
    }

    func dismissReinitSuccessorNotice(
        accountRef: String,
        groupIdHex: String
    ) async throws {
        try await marmot.dismissReinitSuccessorNotice(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func peerPqKeyAlerts(accountRef: String) async throws -> [PeerPqKeyAlertFfi] {
        try await marmot.peerPqKeyAlerts(accountRef: accountRef)
    }

    func confirmPeerPqKey(
        accountRef: String,
        peerAccountIdHex: String,
        observedPqKeyHashHex: String?
    ) async throws {
        try await marmot.confirmPeerPqKey(
            accountRef: accountRef,
            peerAccountIdHex: peerAccountIdHex,
            observedPqKeyHashHex: observedPqKeyHashHex
        )
    }

    func dismissPeerPqKeyAlert(
        accountRef: String,
        peerAccountIdHex: String,
        observedPqKeyHashHex: String?
    ) async throws {
        try await marmot.dismissPeerPqKeyAlert(
            accountRef: accountRef,
            peerAccountIdHex: peerAccountIdHex,
            observedPqKeyHashHex: observedPqKeyHashHex
        )
    }

    func leaveGroup(accountRef: String, groupIdHex: String) async throws -> SendSummaryFfi {
        try await marmot.leaveGroup(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func cancelLeave(accountRef: String, groupIdHex: String) async throws {
        try await marmot.cancelLeave(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func deleteGroupLocal(
        accountRef: String,
        groupIdHex: String,
        onDeleted: (@MainActor () -> Void)? = nil,
        purgeDecryptedMedia: @Sendable () async -> Void = {
            _ = await MessageMediaCache.purgeAllDecryptedMedia()
        }
    ) async throws -> Bool {
        let deleted = try await marmot.deleteGroupLocal(accountRef: accountRef, groupIdHex: groupIdHex)
        if deleted {
            if let onDeleted {
                await onDeleted()
            }
            // If this fails, the next pass over MDK's removals tries again.
            await purgeDecryptedMedia()
        }
        return deleted
    }

    func groupMembers(accountRef: String, groupIdHex: String) async throws -> [AppGroupMemberRecordFfi] {
        try await marmot.groupMembers(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupMemberIdsPage(
        accountRef: String,
        groupIdsHex: [String]
    ) async throws -> [AppGroupMemberIdsFfi] {
        try await marmot.groupMemberIdsPage(
            accountRef: accountRef,
            groupIdsHex: groupIdsHex
        )
    }

    func groupDetails(accountRef: String, groupIdHex: String) async throws -> GroupDetailsFfi {
        try await marmot.groupDetails(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupRoster(accountRef: String, groupIdHex: String) async throws -> GroupRosterFfi {
        try await marmot.groupRoster(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupManagementState(accountRef: String, groupIdHex: String) async throws -> GroupManagementStateFfi {
        try await marmot.groupManagementState(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupConversationSnapshot(
        accountRef: String,
        groupIdHex: String
    ) async throws -> GroupConversationSnapshotFfi {
        try await marmot.groupConversationSnapshot(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    func groupMlsState(accountRef: String, groupIdHex: String) async throws -> AppGroupMlsStateFfi {
        try await marmot.groupMlsState(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupPushDebugInfo(accountRef: String, groupIdHex: String) async throws -> GroupPushDebugInfoFfi {
        try await marmot.groupPushDebugInfo(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func groupMaintenanceStatus(
        accountRef: String,
        groupIdHex: String
    ) async throws -> GroupMaintenanceStatusFfi {
        try await marmot.groupMaintenanceStatus(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    func quarantinedGroups(accountRef: String) async throws -> [AppQuarantinedGroupFfi] {
        try await marmot.quarantinedGroups(accountRef: accountRef)
    }

    func retryHydrateQuarantinedGroup(
        accountRef: String,
        groupIdHex: String
    ) async throws -> Bool {
        try await marmot.retryHydrateQuarantinedGroup(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    @concurrent
    func messageReports(accountRef: String, groupID: String, messageID: String, after: String?) async throws -> ContentReportPageFfi {
        try marmot.contentReports(accountRef: accountRef, groupIdHex: groupID, messageId: messageID, after: after, limit: 50)
    }

    @concurrent
    func contentReports(accountRef: String, groupID: String, after: String?) async throws -> ContentReportPageFfi {
        try marmot.contentReports(accountRef: accountRef, groupIdHex: groupID, messageId: nil, after: after, limit: 50)
    }

    @concurrent
    func reportedMessage(accountRef: String, groupID: String, messageID: String) async throws -> TimelineMessageRecordFfi? {
        try marmot.reportedMessage(accountRef: accountRef, groupIdHex: groupID, messageId: messageID)
    }

    func submitModerationReport(
        accountRef: String,
        reportedPubkey: String,
        reason: ReportReasonFfi,
        explanation: String,
        origin: ModerationReportOriginFfi
    ) async throws -> ModerationReportOutcomeFfi {
        try await marmot.submitModerationReport(
            accountRef: accountRef,
            reportedPubkey: reportedPubkey,
            reason: reason,
            explanation: explanation,
            origin: origin
        )
    }

    func reportMessage(accountRef: String, groupID: String, messageID: String,
                       reason: ReportReasonFfi, explanation: String) async throws -> SendSummaryFfi {
        try await marmot.reportMessage(accountRef: accountRef, groupIdHex: groupID,
                                      messageId: messageID, reason: reason, explanation: explanation)
    }

    func dismissReport(accountRef: String, groupID: String, reportID: String) async throws -> SendSummaryFfi {
        try await marmot.dismissReports(accountRef: accountRef, groupIdHex: groupID,
                                       reportIds: [reportID], explanation: "")
    }

    func deleteMessage(accountRef: String, groupIdHex: String, targetMessageId: String) async throws -> SendSummaryFfi {
        try await marmot.deleteMessage(accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: targetMessageId)
    }

    func editMessage(accountRef: String, groupIdHex: String, targetMessageId: String, content: String) async throws -> SendSummaryFfi {
        try await marmot.editMessage(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            targetMessageId: targetMessageId,
            content: content
        )
    }

    /// Durably queues an edit behind an original that has not settled yet.
    func editLocalMessageWithClientToken(accountRef: String, groupIdHex: String, originalClientToken: String,
                                         content: String, editClientToken: String) async throws -> LocalSendAcceptanceFfi {
        try await marmot.editLocalMessageWithClientToken(accountRef: accountRef, groupIdHex: groupIdHex,
            originalClientToken: originalClientToken, content: content, editClientToken: editClientToken)
    }

    func reactToMessage(accountRef: String, groupIdHex: String, targetMessageId: String, emoji: String) async throws -> SendSummaryFfi {
        try await marmot.reactToMessage(accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: targetMessageId, emoji: emoji)
    }

    /// NIP-30 custom emoji: a kind-9 whose `tags` name the already-uploaded
    /// `attachments` (`["emoji", shortcode, url]`).
    func sendTaggedMedia(accountRef: String, groupIdHex: String, attachments: [MediaAttachmentReferenceFfi],
                         caption: String?, tags: [[String]]) async throws -> SendSummaryFfi {
        try await marmot.sendTaggedMedia(accountRef: accountRef, groupIdHex: groupIdHex, attachments: attachments,
                                         caption: caption, tags: tags)
    }

    /// NIP-30 custom emoji reaction: a kind-7 whose `tags` name the
    /// already-uploaded `attachments`. Each reference keeps the
    /// `sourceEpochIdentity` its upload returned.
    func reactWithMedia(accountRef: String, groupIdHex: String, targetMessageId: String, emoji: String,
                        tags: [[String]], attachments: [MediaAttachmentReferenceFfi]) async throws -> SendSummaryFfi {
        try await marmot.reactWithMedia(accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: targetMessageId,
                                        emoji: emoji, tags: tags, attachments: attachments)
    }

    /// The artwork slot of one active custom-emoji reaction. A bounded local
    /// read that starts no download.
    func reactionAttachment(accountRef: String, groupIdHex: String, reactionMessageIdHex: String) async throws -> AttachmentEntryFfi? {
        try await marmot.reactionAttachment(accountRef: accountRef, groupIdHex: groupIdHex,
                                            reactionMessageIdHex: reactionMessageIdHex)
    }

    /// `messageTags` carries reply (`e`/`q`) tags on the poll event itself.
    func createPoll(accountRef: String, groupIdHex: String, question: String, options: [String],
                    pollType: PollTypeFfi, endsAt: UInt64?, messageTags: [[String]]) async throws -> SendSummaryFfi {
        try await marmot.createTaggedPoll(accountRef: accountRef, groupIdHex: groupIdHex, question: question,
                                          options: options, pollType: pollType, endsAt: endsAt,
                                          messageTags: messageTags)
    }

    func castPollVote(accountRef: String, groupIdHex: String, pollEventId: String,
                      optionIds: [String]) async throws -> SendSummaryFfi {
        try await marmot.castPollVote(accountRef: accountRef, groupIdHex: groupIdHex,
                                      pollEventId: pollEventId, optionIds: optionIds)
    }

    /// One page of per-voter poll results. `pollVotes` is a synchronous
    /// local query, so it runs off the MainActor.
    @concurrent
    func pollVotes(accountRef: String, groupIdHex: String, pollEventId: String,
                   afterVotedAt: UInt64?, afterVoterAccountIdHex: String?,
                   limit: UInt32) async throws -> PollVotePageFfi {
        try marmot.pollVotes(accountRef: accountRef, groupIdHex: groupIdHex, pollEventId: pollEventId,
                             afterVotedAt: afterVotedAt, afterVoterAccountIdHex: afterVoterAccountIdHex,
                             limit: limit)
    }

    /// Every effective reaction on one message, without the conversation
    /// preview cap. `messageReactions` is a synchronous local read, so it runs
    /// off the MainActor.
    @concurrent
    func messageReactions(accountRef: String, groupIdHex: String,
                          messageIdHex: String) async throws -> [TimelineUserReactionFfi] {
        try marmot.messageReactions(accountRef: accountRef, groupIdHex: groupIdHex, messageIdHex: messageIdHex)
    }

    func unreactFromMessage(accountRef: String, groupIdHex: String, targetMessageId: String) async throws -> SendSummaryFfi {
        try await marmot.unreactFromMessage(accountRef: accountRef, groupIdHex: groupIdHex, targetMessageId: targetMessageId)
    }

    // MARK: - Profile & key packages

    /// Profile and key-package wrappers. The generated bindings are already
    /// `async throws`, so these forward directly without `@concurrent`.
    func publishUserProfile(accountRef: String, profile: UserProfileMetadataFfi, defaultRelays: [String], bootstrapRelays: [String]) async throws -> UserProfileMetadataFfi {
        try await marmot.publishUserProfile(accountRef: accountRef, profile: profile, defaultRelays: defaultRelays, bootstrapRelays: bootstrapRelays)
    }

    func publishUserProfileUsingAccountRelays(
        accountRef: String,
        profile: UserProfileMetadataFfi
    ) async throws -> UserProfileMetadataFfi {
        try await marmot.publishUserProfileUsingAccountRelays(
            accountRef: accountRef,
            profile: profile
        )
    }

    func uploadProfileImage(
        accountRef: String,
        data: Data,
        mediaType: String,
        blossomServer: String?
    ) async throws -> String {
        try await marmot.uploadProfileImage(
            accountRef: accountRef,
            data: data,
            mediaType: mediaType,
            blossomServer: blossomServer
        )
    }

    func refreshProfile(accountIdHex: String, relays: [String]) async throws {
        try await marmot.refreshProfile(accountIdHex: accountIdHex, relays: relays)
    }

    @concurrent
    func userRelayLists(accountIdHex: String) async throws -> AccountRelayListsFfi {
        try marmot.userRelayLists(accountIdHex: accountIdHex)
    }

    func refreshUserRelayLists(
        accountIdHex: String,
        relays: [String]
    ) async throws -> AccountRelayListsFfi {
        try await marmot.refreshUserRelayLists(
            accountIdHex: accountIdHex,
            relays: relays
        )
    }

    func accountKeyPackages(accountRef: String, bootstrapRelays: [String]) async throws -> [AccountKeyPackageFfi] {
        try await marmot.accountKeyPackages(accountRef: accountRef, bootstrapRelays: bootstrapRelays)
    }

    func publishNewKeyPackage(accountRef: String) async throws -> UInt64 {
        try await marmot.publishNewKeyPackage(accountRef: accountRef)
    }

    func keyPackageMaintenanceStatus(
        accountRef: String
    ) async throws -> KeyPackageMaintenanceStatusFfi? {
        try await marmot.keyPackageMaintenanceStatus(accountRef: accountRef)
    }

    func deviceSecurityStatus(accountRef: String) async throws -> DeviceSecurityStatusFfi {
        try await marmot.deviceSecurityStatus(accountRef: accountRef)
    }

    func deleteAccountKeyPackage(accountRef: String, eventIdHex: String, relays: [String]) async throws -> UInt64 {
        try await marmot.deleteAccountKeyPackage(accountRef: accountRef, eventIdHex: eventIdHex, relays: relays)
    }

    /// Bech32-encodes an account id. `Marmot.npub` is a trivial synchronous
    /// encode (microseconds, no I/O), so this stays a plain forwarder per the
    /// thin-shell plan — making it `async` would push churn into sync call
    /// sites for no benefit.
    func npub(accountIdHex: String) -> String? {
        marmot.npub(accountIdHex: accountIdHex)
    }

    // MARK: - Subscriptions

    /// Subscription factories. Routing them through `MarmotClient` keeps the raw
    /// `Marmot` handle from escaping to feature code; the returned subscription
    /// handles are the live channel.
    func subscribeEvents() -> EventsSubscription {
        marmot.subscribeEvents()
    }

    func subscribeTimelineMessages(accountRef: String, groupIdHex: String?, limit: UInt32?) async throws -> TimelineMessagesSubscription {
        try await marmot.subscribeTimelineMessages(accountRef: accountRef, groupIdHex: groupIdHex, limit: limit)
    }

    func subscribeGroupState(accountRef: String, groupIdHex: String) async throws -> GroupStateSubscription {
        try await marmot.subscribeGroupState(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    func startRuntime() async throws {
        let attachmentPolicyBridge = attachmentPolicyBridge
        // Optional exporters cannot turn missing consent/configuration into a startup failure.
        try? await configureTelemetryRuntime()
        try? await configureProductAnalytics()
        try await attachmentPolicyBridge.synchronize(self, beforeStart: true)
        do {
            try await marmot.start()
        } catch {
            _ = await attachmentPolicyBridge.detach(client: self)
            throw error
        }
    }

    func recordHostPerformance(
        operation: HostPerformanceOperationFfi,
        durationMs: UInt64,
        outcome: HostPerformanceOutcomeFfi
    ) {
        marmot.recordHostPerformance(
            operation: operation,
            durationMs: durationMs,
            outcome: outcome
        )
    }

    func appPerformanceSnapshot() -> AppPerformanceSnapshotFfi {
        marmot.appPerformanceSnapshot()
    }

    func relayHealth() async -> RelayHealthFfi {
        await marmot.relayHealth()
    }

    func configureTelemetryRuntime() async throws {
        // MDK replaces this placeholder with its consent-scoped diagnostic ID.
        try await marmot.setRelayTelemetryRuntimeConfig(
            config: telemetryConfig.runtimeConfig(installId: "")
        )
    }

    @concurrent
    func configureProductAnalytics() async throws {
        try marmot.setProductAnalyticsRuntimeConfig(config: productConfig.runtimeConfig)
    }

    @concurrent
    func deviceDiagnosticsSnapshot() async throws -> DeviceDiagnosticsSnapshot {
        try DeviceDiagnosticsSnapshot(
            settings: marmot.usageDiagnosticsSettings(),
            status: marmot.usageDiagnosticsStatus(),
            auditEnabled: marmot.auditLogSettings().enabled
        )
    }

    @concurrent
    func setUsageDiagnosticsConsent(_ enabled: Bool) async throws -> UsageDiagnosticsSettingsFfi {
        try marmot.setUsageDiagnosticsConsent(enabled: enabled)
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now).components
        return Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
    }

}

protocol AccountRelayListManaging {
    func accountRelayLists(accountRef: String) throws -> AccountRelayListsFfi
    func setAccountInboxRelays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi
    func setAccountNip65Relays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi
}

extension Marmot: AccountRelayListManaging {}

/// Lets `RelaysViewModel` pass `manager: client` so the relay-save path never
/// touches the raw `Marmot` handle. The protocol's `accountRelayLists` is the
/// synchronous `throws` variant used inside `RelaySettings.saveAccountRelays`'
/// error-recovery reload; it is distinct from `MarmotClient`'s `async throws`
/// read wrapper. The two setters forward directly (already `async throws`).
extension MarmotClient: AccountRelayListManaging {
    func accountRelayLists(accountRef: String) throws -> AccountRelayListsFfi {
        try marmot.accountRelayLists(accountRef: accountRef)
    }

    func setAccountInboxRelays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi {
        try await marmot.setAccountInboxRelays(accountRef: accountRef, relays: relays, bootstrapRelays: bootstrapRelays)
    }

    func setAccountNip65Relays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi {
        try await marmot.setAccountNip65Relays(accountRef: accountRef, relays: relays, bootstrapRelays: bootstrapRelays)
    }
}

struct RelaySettingsSaveFailure: LocalizedError {
    let underlyingError: Error
    let reloadedLists: AccountRelayListsFfi?

    var errorDescription: String? {
        underlyingError.localizedDescription
    }
}

/// The account relay list a Relays settings edit publishes.
nonisolated enum RelayListTarget: String, Identifiable, Sendable {
    /// The NIP-65 (kind 10002) list other Nostr clients read and publish to.
    case nip65
    /// The inbox (kind 10050) list where invitations arrive.
    case inbox

    var id: String { rawValue }
}

enum RelaySettings {
    /// Shown for a published list whose relays are empty, or whose every entry
    /// sanitized entirely away (e.g. relays made only of control/bidi
    /// characters) — never a blank disclosure row.
    static let notPublishedMessage = L10n.string("Not published")

    /// Shown in place of an editable relay whose display sanitized entirely
    /// away, so a control/bidi-only entry stays visible and individually
    /// deletable rather than collapsing into a blank row.
    static let invalidRelayMessage = L10n.string("Invalid relay")

    static func editableRelays(from lists: AccountRelayListsFfi) -> [String] {
        normalizedRelayURLs(lists.defaultRelays.isEmpty ? lists.nip65.relays : lists.defaultRelays)
    }

    static func editableInboxRelays(from lists: AccountRelayListsFfi) -> [String] {
        normalizedRelayURLs(lists.inbox.relays)
    }

    /// Display string for one editable account-relay row. Same sanitizer as
    /// `publishedRelayRows` (#298 / #306 / #467), but strictly 1:1 with the
    /// input — never drops or collapses entries — so `RelaysView`'s
    /// delete-by-index stays aligned with `currentRelays`. Falls back to
    /// `invalidRelayMessage` when nothing renderable remains.
    static func editableRelayDisplay(_ raw: String) -> String {
        ContentSanitizer.relayDisplayLine(raw, maxLength: 120) ?? invalidRelayMessage
    }

    /// Published-list relay URLs (NIP-65 / kind:10050 inbox) come from
    /// `AccountRelayListsFfi`, parsed from relay-hosted events, and are
    /// therefore relay-influenced display strings. Render them through the
    /// relay/URL display boundary sanitizer so RTL-override / zero-width /
    /// invisible-format characters can't spoof the displayed host
    /// (Trojan-Source-style, #298 / #306 / #365), matching the defense
    /// `KeyPackagesView.sanitizedRelays` and `GroupRelaysPresentation.rows`
    /// already apply. Returns `[notPublishedMessage]` for the empty / fully
    /// sanitized-away case.
    static func publishedRelayRows(_ relays: [String]) -> [String] {
        guard !relays.isEmpty else { return [notPublishedMessage] }
        let sanitized = relays.compactMap { ContentSanitizer.relayDisplayLine($0, maxLength: 120) }
        return sanitized.isEmpty ? [notPublishedMessage] : sanitized
    }

    /// Stable display labels for relay-list kinds not yet published.
    static func missingRelayLabels(_ missing: [MissingRelayListKindFfi]) -> [String] {
        missing.map {
            switch $0 {
            case .nip65:
                L10n.string("NIP-65")
            case .inbox:
                L10n.string("Inbox")
            }
        }
    }

    static func bootstrapRelays(from lists: AccountRelayListsFfi) -> [String] {
        for relays in [lists.bootstrapRelays, lists.defaultRelays, lists.nip65.relays] {
            let normalized = normalizedRelayURLs(relays)
            if !normalized.isEmpty { return normalized }
        }
        return MarmotClient.seedRelays
    }

    static func normalizedRelayURL(_ raw: String) -> String? {
        RelayURL.normalized(raw)
    }

    static func normalizedRelayURLs(_ relays: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []
        for relay in relays {
            guard let url = normalizedRelayURL(relay), seen.insert(url).inserted else { continue }
            normalized.append(url)
        }
        return normalized
    }

    /// Publishes one edited relay list: the NIP-65 (kind 10002) list or the
    /// inbox (kind 10050) list. The other list is left as published.
    static func saveAccountRelays(
        accountRef: String,
        relays: [String],
        target: RelayListTarget,
        currentLists: AccountRelayListsFfi?,
        manager: AccountRelayListManaging
    ) async throws -> AccountRelayListsFfi {
        let normalized = normalizedRelayURLs(relays)
        let bootstrap = currentLists.map(bootstrapRelays(from:)) ?? MarmotClient.seedRelays

        do {
            switch target {
            case .nip65:
                return try await manager.setAccountNip65Relays(
                    accountRef: accountRef,
                    relays: normalized,
                    bootstrapRelays: bootstrap
                )
            case .inbox:
                return try await manager.setAccountInboxRelays(
                    accountRef: accountRef,
                    relays: normalized,
                    bootstrapRelays: bootstrap
                )
            }
        } catch {
            let reloadedLists = try? manager.accountRelayLists(accountRef: accountRef)
            throw RelaySettingsSaveFailure(
                underlyingError: error,
                reloadedLists: reloadedLists
            )
        }
    }
}
