import Foundation
import MarmotKit
import Synchronization
import Testing
import UserNotifications
@testable import whitenoise_ios

/// MDK removes a profile's messages and keys. What the app stores for the
/// profile itself has to go with them, and nobody else's may.
@MainActor
struct RemovedProfileDataTests {
    private let removed = accountSummary("removed", byte: "a1")
    private let kept = accountSummary("kept", byte: "b2")
    private let chat = hex("c3")

    @Test func removingAProfileLeavesOnlyTheOtherProfilesData() async throws {
        let (both, keptOnly) = (Suite(), Suite())
        fill(both.defaults, for: removed)
        fill(both.defaults, for: kept)
        fill(keptOnly.defaults, for: kept)
        for account in [removed, kept] {
            #expect(both.defaults.string(
                forKey: MediaAutoDownloadStore.lockdownBaselineKey(accountIdHex: account.accountIdHex)) != nil)
        }
        let legacyDrafts = try legacyDraftFile()
        defer { try? FileManager.default.removeItem(at: legacyDrafts.deletingLastPathComponent()) }
        let drafts = ConversationDraftStore(legacyFileURL: legacyDrafts)
        let withdrawnPending = Mutex<Set<String>>([])
        let withdrawnShown = Mutex<Set<String>>([])
        let appState = AppState.test(
            notifications: .test(
                pendingNotificationDescriptorsProvider: { [notification("pending", removed), notification("pending", kept)] },
                deliveredNotificationDescriptorsProvider: { [notification("shown", removed), notification("shown", kept)] },
                pendingNotificationRequestsRemover: { ids in withdrawnPending.withLock { $0.formUnion(ids) } },
                deliveredNotificationIdentifiersRemover: { ids in withdrawnShown.withLock { $0.formUnion(ids) } }
            ),
            conversationDraftStore: drafts,
            accountDefaults: both.defaults,
            preferenceDefaults: both.defaults
        )
        appState.profileStore.contactNicknameDefaults = both.defaults
        for account in [removed, kept] {
            drafts.setDraft(
                ConversationDraftSnapshot(canonicalText: "draft", replyToMessageIdHex: nil, mediaAttachments: []),
                accountRef: account.label, groupIdHex: chat)
            _ = drafts.beginReply("reply", accountRef: account.label, groupIdHex: chat)
        }
        let replies = legacyDrafts.deletingPathExtension().appendingPathExtension("replies")
        #expect(try FileManager.default.contentsOfDirectory(atPath: replies.path).count == 2)

        #expect(await appState.clearLocalData(
            ofRemovedProfile: removed.label, accountIdHex: removed.accountIdHex, sharedDefaults: both.defaults))

        #expect(both.contents == keptOnly.contents)
        #expect(drafts.summary(accountRef: removed.label, groupIdHex: chat) == nil)
        #expect(drafts.summary(accountRef: kept.label, groupIdHex: chat) != nil)
        let legacyText = try String(decoding: Data(contentsOf: legacyDrafts), as: UTF8.self)
        #expect(!legacyText.contains(removed.label) && legacyText.contains(kept.label))
        #expect(try FileManager.default.contentsOfDirectory(atPath: replies.path).count == 1)
        #expect(withdrawnPending.withLock { $0 } == ["pending-removed", "shown-removed"])
        #expect(withdrawnShown.withLock { $0 } == ["pending-removed", "shown-removed"])
    }

    /// The report of a wipe has to say so, and nobody else's drafts may suffer.
    @Test func draftsThatCannotBeRemovedAreReported() async throws {
        let legacyDrafts = try legacyDraftFile()
        let directory = legacyDrafts.deletingLastPathComponent()
        let before = try Data(contentsOf: legacyDrafts)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let drafts = ConversationDraftStore(legacyFileURL: legacyDrafts)
        let suite = Suite()
        let appState = AppState.test(
            notifications: .test(
                pendingNotificationDescriptorsProvider: { [] }, deliveredNotificationDescriptorsProvider: { [] },
                pendingNotificationRequestsRemover: { _ in }, deliveredNotificationIdentifiersRemover: { _ in }),
            conversationDraftStore: drafts, accountDefaults: suite.defaults, preferenceDefaults: suite.defaults)
        appState.profileStore.contactNicknameDefaults = suite.defaults
        drafts.setDraft(
            ConversationDraftSnapshot(canonicalText: "draft", replyToMessageIdHex: nil, mediaAttachments: []),
            accountRef: removed.label, groupIdHex: chat)

        #expect(await !appState.clearLocalData(
            ofRemovedProfile: removed.label, accountIdHex: removed.accountIdHex, sharedDefaults: suite.defaults))

        #expect(drafts.summary(accountRef: removed.label, groupIdHex: chat) == nil)
        #expect(try Data(contentsOf: legacyDrafts) == before)
    }

    /// A folder that can't even be looked into may still hold some.
    @Test func repliesThatCannotBeRemovedAreReported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = ConversationDraftStore(legacyFileURL: directory.appendingPathComponent("drafts.json"))
        _ = drafts.beginReply("private", accountRef: removed.label, groupIdHex: chat)
        let replies = try #require(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: replies.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: replies.path)
            try? FileManager.default.removeItem(at: directory)
        }

        #expect(await !drafts.removeDrafts(accountRef: removed.label))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: replies.path)
        #expect(await drafts.removeDrafts(accountRef: removed.label))
        #expect(try FileManager.default.contentsOfDirectory(atPath: replies.path).isEmpty)
    }

    enum KnownAs: CaseIterable { case unlinkedBefore, labelOnly }

    /// A profile that another device unlinked was swept then. Its removal
    /// sweeps again, because adding the profile back cancels the first sweep.
    @Test(arguments: KnownAs.allCases)
    func removingAProfileAlwaysWithdrawsItsNotifications(knownAs: KnownAs) async {
        let firstSweep = AsyncTestCheckpoint()
        let sweeps = Mutex(0)
        let withdrawn = Mutex<Set<String>>([])
        // One that names a public key is only ever matched by it.
        let shown = [removed, kept].map {
            DeliveredNotificationDescriptor(
                identifier: $0.label, route: nil, isMessageNotification: true, isActionFailure: false,
                accountIdHex: knownAs == .labelOnly ? nil : $0.accountIdHex, accountRef: $0.label)
        }
        let notifications = AppNotifications.test(
            pendingNotificationDescriptorsProvider: {
                let isFirst = sweeps.withLock { $0 += 1; return $0 == 1 }
                if isFirst, knownAs == .unlinkedBefore { await firstSweep.pause() }
                return []
            },
            deliveredNotificationDescriptorsProvider: { shown },
            pendingNotificationRequestsRemover: { _ in },
            deliveredNotificationIdentifiersRemover: { ids in withdrawn.withLock { $0.formUnion(ids) } }
        )
        let suite = Suite()
        let appState = AppState.test(
            notifications: notifications, accountDefaults: suite.defaults, preferenceDefaults: suite.defaults)
        appState.profileStore.contactNicknameDefaults = suite.defaults
        var unlinkSweep: Task<Void, Never>?
        if knownAs == .unlinkedBefore {
            unlinkSweep = appState.markAccountUnlinkedAndSweepNotifications(
                accountIdHex: removed.accountIdHex, accountRef: removed.label)
            await firstSweep.waitUntilPaused()
        }

        await appState.clearLocalData(
            ofRemovedProfile: removed.label, accountIdHex: knownAs == .labelOnly ? nil : removed.accountIdHex,
            sharedDefaults: suite.defaults)
        // What adding the profile again does.
        appState.clearUnlinkedNotificationSuppression(forAccountIdHex: removed.accountIdHex)

        #expect(withdrawn.withLock { $0 } == [removed.label])
        await firstSweep.release()
        await unlinkSweep?.value
    }

    /// The system can accept a notification after the profile's others are gone.
    @Test func aNotificationBeingScheduledDuringTheRemovalIsWithdrawn() async throws {
        let scheduling = AsyncTestCheckpoint()
        let scheduled = Mutex<[String]>([])
        let withdrawn = Mutex<[String]>([])
        let notifications = AppNotifications.test(
            pendingNotificationDescriptorsProvider: { [] },
            deliveredNotificationDescriptorsProvider: { [] },
            pendingNotificationRequestsRemover: { _ in },
            deliveredNotificationIdentifiersRemover: { ids in withdrawn.withLock { $0 += ids } },
            notificationRequestScheduler: { request in
                scheduled.withLock { $0.append(request.identifier) }
                await scheduling.pause()
            }
        )
        let suite = Suite()
        let appState = AppState.test(
            notifications: notifications, accountDefaults: suite.defaults, preferenceDefaults: suite.defaults)
        appState.profileStore.contactNicknameDefaults = suite.defaults
        notifications.configure(appState: appState)
        let update = notificationUpdate(accountRef: removed.label, accountIdHex: removed.accountIdHex)
        let presenting = Task { @MainActor in await notifications.present(update: update) }
        await scheduling.waitUntilPaused()

        await appState.clearLocalData(
            ofRemovedProfile: removed.label, accountIdHex: removed.accountIdHex, sharedDefaults: suite.defaults)
        await scheduling.release()
        await presenting.value

        #expect(scheduled.withLock { $0 }.count == 1)
        #expect(withdrawn.withLock { $0 } == scheduled.withLock { $0 })
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func discardingAnUnfinishedSignUpClearsItsData() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Discarding a sign-up did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let suite = Suite()
            let stickerPacks = StickerDefaultPackLedger(defaults: suite.defaults)
            stickerPacks.record(["pack"], accountRef: account.label)
            let draftDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: draftDirectory) }
            let draftStore = SignUpDraftStore(directory: draftDirectory)
            let appState = AppState.test(
                client: client, signUpDraftStore: draftStore, accountDefaults: suite.defaults,
                preferenceDefaults: suite.defaults)
            appState.setPhase(.ready)
            var draft = SignUpDraft()
            draft.stage = .setup
            draft.accountID = account.accountIdHex
            draft.accountRef = account.label
            await appState.signUpModel.configurePersistence(store: draftStore, restored: draft)

            try await appState.removeUnfinishedSignUpAccount(account)

            #expect(try await client.listAccounts().isEmpty)
            #expect(stickerPacks.offered(accountRef: account.label).isEmpty)
        }
    }

    /// Drafts from before MDK stored them wait in a file until they are moved.
    private func legacyDraftFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = [removed, kept].map {
            #"{"key":{"accountRef":"\#($0.label)","groupIdHex":"\#(chat)"},"text":"old","mentions":[],"updatedAt":1}"#
        }
        let file = directory.appendingPathComponent("conversation-drafts.json")
        try Data(#"{"version":1,"entries":[\#(entries.joined(separator: ","))]}"#.utf8).write(to: file)
        return file
    }

    /// Writes to every store that keeps something per profile.
    private func fill(_ defaults: UserDefaults, for account: AccountSummaryFfi) {
        PendingNotificationDefaults(defaults: defaults).mark(account.label)
        NativePushRestoreIntents(defaults: defaults).mark(account.label)
        MessageHideStore.hideMessage(
            accountRef: account.label, groupIdHex: chat, messageIdHex: hex("d4"), defaults: defaults)
        StickerDefaultPackLedger(defaults: defaults).record(["30031:\(hex("e5")):pack"], accountRef: account.label)
        ChatMuteStore.setMuted(true, accountIdHex: account.accountIdHex, groupIdHex: chat, defaults: defaults)
        ChatMuteStore.setTimedMute(
            until: Date(timeIntervalSince1970: 4_000_000_000), accountIdHex: account.accountIdHex,
            groupIdHex: hex("c4"), defaults: defaults)
        ContactNicknameStore.setNickname(
            "Friend", ownerAccountIdHex: account.accountIdHex, contactAccountIdHex: hex("f6"), defaults: defaults)
        PostLinkChatsNoticeDismissal.dismiss(
            accountIdHex: account.accountIdHex, slotIdHex: hex("07"), defaults: defaults)
        AccountUnreadStore(defaults: defaults).update(
            accountIdHex: account.accountIdHex,
            chatListRows: [
                ChatListRowFfi(
                    groupIdHex: chat,
                    pinned: false,
                    pinnedPosition: nil,
                    archived: false,
                    pendingConfirmation: false,
                    title: "Chat",
                    groupName: "Chat",
                    avatarUrl: nil,
                    avatar: nil,
                    lastMessage: nil,
                    unreadCount: 3,
                    hasUnread: true,
                    manuallyMarkedUnread: false,
                    unreadMentionCount: 0,
                    unreadMention: false,
                    firstUnreadMessageIdHex: hex("d4"),
                    lastReadMessageIdHex: nil,
                    lastReadTimelineAt: nil,
                    conversationCreatedAt: 1,
                    activitySortAt: 1,
                    updatedAt: 1,
                    selfMembership: .member,
                    conversationKind: .group,
                    muted: false,
                    mutedUntilMs: nil,
                    leaveRequestPending: false,
                    leaveRequestedAtMs: nil
                ),
            ],
            accounts: [account]
        )
        let lockdown = LockdownModeStore(defaults: defaults, detect: { true }, onChange: {})
        lockdown.setAvatarScope(.contacts)
        let media = MediaAutoDownloadStore(
            defaults: defaults, lockdownMode: lockdown, externalContactsSyncNeeded: { false })
        media.setActiveAccount(account.accountIdHex)
        media.setLevel(.never, for: .image)
        // Lockdown Mode saves the policy to go back to.
        _ = media.automaticFetchPolicy(
            accountID: account.accountIdHex,
            existing: AutomaticFetchPolicyFfi(
                images: .always, videos: .always, audio: .always, files: .always, remoteAvatars: .always,
                senderAudience: .allMembers, hostPolicy: .trustedServersOnly))
    }

    /// A defaults suite of its own, removed afterwards.
    private final class Suite {
        private let name = "RemovedProfileDataTests.\(UUID())"
        let defaults: UserDefaults
        init() { defaults = UserDefaults(suiteName: name)! }
        deinit { defaults.removePersistentDomain(forName: name) }
        var contents: NSDictionary { (defaults.persistentDomain(forName: name) ?? [:]) as NSDictionary }
    }
}

private func notification(_ kind: String, _ account: AccountSummaryFfi) -> DeliveredNotificationDescriptor {
    DeliveredNotificationDescriptor(
        identifier: "\(kind)-\(account.label)", route: nil, isMessageNotification: true, isActionFailure: false,
        accountIdHex: account.accountIdHex)
}
