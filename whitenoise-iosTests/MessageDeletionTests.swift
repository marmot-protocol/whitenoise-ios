import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit
import SwiftUI

@MainActor
struct MessageDeletionTests {
    @Test func capabilityCoversOwnershipRoleAndConversationType() {
        struct Row {
            let name: String
            let isDirect: Bool
            let isMine: Bool
            let isAdmin: Bool
            let expectedForMe: Bool
            let expectedForEveryone: Bool
        }

        let rows = [
            Row(name: "own direct", isDirect: true, isMine: true, isAdmin: false, expectedForMe: true, expectedForEveryone: true),
            Row(name: "other direct", isDirect: true, isMine: false, isAdmin: false, expectedForMe: true, expectedForEveryone: false),
            Row(name: "other direct admin", isDirect: true, isMine: false, isAdmin: true, expectedForMe: true, expectedForEveryone: false),
            Row(name: "own group", isDirect: false, isMine: true, isAdmin: false, expectedForMe: true, expectedForEveryone: true),
            Row(name: "other group admin", isDirect: false, isMine: false, isAdmin: true, expectedForMe: true, expectedForEveryone: true),
            Row(name: "other group member", isDirect: false, isMine: false, isAdmin: false, expectedForMe: true, expectedForEveryone: false),
        ]

        for row in rows {
            let capability = MessageDeletePolicy.capability(
                isDirectMessage: row.isDirect,
                isMine: row.isMine,
                isSelfAdmin: row.isAdmin,
                localDeleteSupported: true,
                remoteDeleteSupported: true,
                isDeleted: false,
                isHidden: false
            )
            #expect(capability.canDeleteForMe == row.expectedForMe, "\(row.name): local scope")
            #expect(capability.canDeleteForEveryone == row.expectedForEveryone, "\(row.name): remote scope")
            #expect(capability.canDelete == (row.expectedForMe || row.expectedForEveryone))
        }
    }

    @Test func capabilityRejectsUnavailableOrAlreadyRemovedMessages() {
        let base = MessageDeletePolicy.capability(
            isDirectMessage: false,
            isMine: true,
            isSelfAdmin: false,
            localDeleteSupported: false,
            remoteDeleteSupported: false,
            isDeleted: false,
            isHidden: false
        )
        let deleted = MessageDeletePolicy.capability(
            isDirectMessage: false,
            isMine: true,
            isSelfAdmin: true,
            localDeleteSupported: true,
            remoteDeleteSupported: true,
            isDeleted: true,
            isHidden: false
        )
        let hidden = MessageDeletePolicy.capability(
            isDirectMessage: false,
            isMine: true,
            isSelfAdmin: true,
            localDeleteSupported: true,
            remoteDeleteSupported: true,
            isDeleted: false,
            isHidden: true
        )

        #expect(base == .unavailable)
        #expect(deleted == .unavailable)
        #expect(hidden == .unavailable)
    }

    @Test func presentationChoosesScopeLocalAndModerationCopy() {
        let both = MessageDeleteCapability(canDeleteForMe: true, canDeleteForEveryone: true)
        let local = MessageDeleteCapability(canDeleteForMe: true, canDeleteForEveryone: false)

        #expect(MessageDeletePresentation.supportingCopy(capability: both, isMine: true) == .chooseScope)
        #expect(MessageDeletePresentation.supportingCopy(capability: local, isMine: false) == .localOnly)
        #expect(MessageDeletePresentation.supportingCopy(capability: both, isMine: false) == .moderation)
    }

    @Test func tombstoneKeepsTimestampButDropsDeliveryStatus() {
        #expect(!MessageTombstonePresentation.showsDeliveryStatus(isDeleted: true))
        #expect(MessageTombstonePresentation.showsDeliveryStatus(isDeleted: false))
    }

    @Test func viewModelCapabilityIsAvailableForIngestedMessages() async throws {
        // Positive regression coverage for delete availability through the
        // full view-model wiring: an ingested message must surface delete
        // scopes. The pure-policy positives alone let a wiring break hide.
        let accountRef = "delete-available-\(UUID().uuidString)"
        let me = hex("11")
        let other = hex("22")
        // Engine-shaped 16-byte group id (the real engine's MLS group id
        // length, verified against a live-created group). Fixtures previously
        // used 64-char ids by construction, which let a 32-byte length gate
        // on group ids pass every test while making every REAL conversation's
        // delete capability unavailable. This deterministic fixture is the
        // permanent guard — it needs no account transport.
        let group = groupRecord(id: String(repeating: "ab", count: 16), name: "Availability", admins: [me])
        let appState = try appState(accountRef: accountRef, accountIdHex: me)
        let viewModel = ConversationViewModel(appState: appState, group: group)

        let mine = appRecord(id: hex("44"), groupId: group.groupIdHex, sender: me, direction: "sent")
        let theirs = appRecord(id: hex("55"), groupId: group.groupIdHex, sender: other, direction: "received")
        let page = TimelinePageFfi(
            messages: [
                timelineRecord(id: mine.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1),
                timelineRecord(id: theirs.messageIdHex, groupId: group.groupIdHex, sender: other, at: 2),
            ],
            hasMoreBefore: false,
            hasMoreAfter: false
        )
        viewModel.show(page)

        // Own message in a named group: both scopes.
        let mineCapability = viewModel.moderation.deleteCapability(for: mine)
        #expect(mineCapability.canDeleteForMe)
        #expect(mineCapability.canDeleteForEveryone)

        // Another member's message, while self is admin: moderation scope.
        let theirsCapability = viewModel.moderation.deleteCapability(for: theirs)
        #expect(theirsCapability.canDeleteForMe)
        #expect(theirsCapability.canDeleteForEveryone)
        #expect(viewModel.moderation.canModerateReports)
        #expect(viewModel.moderation.canReport(theirs))
        // A batch goes on after the user switched to another profile.
        appState.activeAccountRef = "replacement-account"
        #expect(!viewModel.moderation.canModerateReports)
        #expect(!viewModel.moderation.canReport(theirs))
        #expect(viewModel.moderation.deleteCapability(for: mine) == .unavailable)
        #expect(!(await viewModel.moderation.deleteForMe(mine)))
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func deviceLocalMembershipEventsRefreshOnlyTheOpenConversation() async throws {
        try await withTestClient { client in
            let state = try appState(accountRef: "members", accountIdHex: hex("11"), client: client)
            state.setPhase(.ready)
            let generation = try #require(state.runtimeEventsGeneration)
            let route = try #require(state.beginViewingChat(groupIdHex: "group"))
            defer { state.endViewingChat(route) }
            func event(_ group: String, _ kind: GroupEventKindFfi) -> MarmotEventFfi {
                .groupEvent(accountIdHex: hex("11"), accountLabel: "members", groupIdHex: group, event: kind)
            }

            state.handleRuntimeEvent(event("other", .localGroupCopyRestored), generation: generation)
            #expect(state.groupMembershipUpdate == nil)
            state.handleRuntimeEvent(event("group", .messageReceived(senderIdHex: hex("22"), epoch: 1)), generation: generation)
            #expect(state.groupMembershipUpdate == nil)

            state.handleRuntimeEvent(event("group", .localGroupCopyTerminated(voluntary: false)), generation: generation)
            let first = try #require(state.groupMembershipUpdate)
            #expect(first.groupID == "group" && first.accountID == hex("11"))
            state.handleRuntimeEvent(event("group", .groupMemberLeavesRemoved(epoch: 3)), generation: generation)
            #expect(state.groupMembershipUpdate?.id != first.id)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func moderationRefreshSurvivesNavigationAwayFromTheVisibleTimeline() async throws {
        try await withTestClient { client in
            let state = try appState(accountRef: "reports", accountIdHex: hex("11"), client: client)
            state.setPhase(.ready)
            #expect(state.visibleChat == nil)
            state.moderationProjectionRoute = AppState.GroupRecoveryUpdate(accountID: hex("11"), groupID: "group")
            let generation = try #require(state.runtimeEventsGeneration)
            let update = RuntimeProjectionUpdateFfi(accountIdHex: hex("11"), accountLabel: "reports",
                update: TimelineProjectionUpdateFfi(groupIdHex: "group", messages: [], changes: [],
                    chatListRow: nil, chatListTrigger: .snapshotRefresh))
            state.handleRuntimeEvent(.projectionUpdated(update: update), generation: generation)
            #expect(state.groupProjectionUpdate?.groupID == "group")
            let token = state.groupProjectionUpdate?.id
            var unrelated = update
            unrelated.update.groupIdHex = "other-group"
            state.handleRuntimeEvent(.projectionUpdated(update: unrelated), generation: generation)
            #expect(state.groupProjectionUpdate?.id == token)
            state.handleRuntimeEvent(.projectionUpdated(update: update), generation: generation - 1)
            #expect(state.groupProjectionUpdate?.id == token)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func deletingAChatRemovesTheDecryptedMedia() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Deleting did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let chat = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label, name: "Chat", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated().groupIdHex
            let hash = await MediaPlaintextHash.digest(Data("photo".utf8))
            let photo = MediaAttachmentReferenceFfi(
                locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/\(hash)")],
                ciphertextSha256: hash, plaintextSha256: hash, nonceHex: String(repeating: "2", count: 24),
                fileName: "photo.jpg", mediaType: "image/jpeg", version: .v2, sourceEpoch: 0, dim: nil, thumbhash: nil)
            await MessageMediaCache.store(Data("photo".utf8), for: photo)

            #expect(try await client.deleteGroupLocal(accountRef: account.label, groupIdHex: chat))
            #expect(await MessageMediaCache.cachedData(for: photo) == nil)

            // There is no such chat any more, so other chats keep their files.
            await MessageMediaCache.store(Data("photo".utf8), for: photo)
            #expect(try await !client.deleteGroupLocal(accountRef: account.label, groupIdHex: chat))
            #expect(await MessageMediaCache.cachedData(for: photo) != nil)
            await MessageMediaCache.removeCachedData(forPlaintextHashes: [hash])
        }
    }

    @Test func reportingDoesNotRequireAdminOrMessageOwnership() throws {
        let me = hex("11")
        let other = hex("22")
        let group = groupRecord(id: String(repeating: "ab", count: 16), name: "Reports", admins: [other])
        let state = try appState(accountRef: "reports-\(UUID())", accountIdHex: me, reportingAvailable: { _ in true })
        let model = ConversationViewModel(appState: state, group: group)
        let mine = appRecord(id: hex("44"), groupId: group.groupIdHex, sender: me, direction: "sent")
        let theirs = appRecord(id: hex("55"), groupId: group.groupIdHex, sender: other, direction: "received")
        model.show(TimelinePageFfi(messages: [
            timelineRecord(id: mine.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1),
            timelineRecord(id: theirs.messageIdHex, groupId: group.groupIdHex, sender: other, at: 2)
        ], hasMoreBefore: false, hasMoreAfter: false))
        #expect(model.moderation.canReport(mine))
        #expect(model.moderation.canReport(theirs))
        #expect(!model.moderation.canModerateReports)
        #expect(!model.moderation.deleteCapability(for: theirs).canDeleteForEveryone)
        #expect(!model.moderation.canReport(appRecord(id: "", groupId: group.groupIdHex, sender: me, direction: "sent")))
        // Only someone else's message can also go to the White Noise team.
        #expect(!model.moderation.canReportToDeveloper(mine))
        #expect(model.moderation.canReportToDeveloper(theirs))
        #expect(!model.moderation.canBlockAuthor(of: mine))
        #expect(model.moderation.canBlockAuthor(of: theirs))
    }

    @Test func directChatReportsGoOnlyToTheWhiteNoiseTeam() throws {
        let me = hex("11")
        let other = hex("22")
        let group = groupRecord(id: String(repeating: "cd", count: 16), name: "")
        var reportingAvailable = true
        let state = try appState(
            accountRef: "reports-\(UUID())", accountIdHex: me, reportingAvailable: { _ in reportingAvailable }
        )
        let model = ConversationViewModel(appState: state, group: group, initialOtherMember: other, initialMemberCount: 2)
        let mine = appRecord(id: hex("44"), groupId: group.groupIdHex, sender: me, direction: "sent")
        let theirs = appRecord(id: hex("55"), groupId: group.groupIdHex, sender: other, direction: "received")
        model.show(TimelinePageFfi(messages: [
            timelineRecord(id: mine.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1),
            timelineRecord(id: theirs.messageIdHex, groupId: group.groupIdHex, sender: other, at: 2)
        ], hasMoreBefore: false, hasMoreAfter: false))
        try #require(model.groupDisplay.isDirectMessage)
        #expect(!model.moderation.canReportToGroup(theirs))
        #expect(model.moderation.canReportToDeveloper(theirs))
        #expect(model.moderation.canReport(theirs))
        #expect(!model.moderation.canReport(mine))
        // MarmotKit 0.13 accepts polls in direct conversations too.
        #expect(model.canCreatePolls == model.canSendMessages)
        // Unconfigured builds offer no report in a direct chat, but Block stays.
        reportingAvailable = false
        #expect(!model.moderation.canReport(theirs))
        #expect(model.moderation.canBlockAuthor(of: theirs))
        #expect(!model.moderation.canBlockAndReport)
        reportingAvailable = true
        state.activeAccountRef = "replacement-account"
        #expect(!model.moderation.canReport(theirs))
        #expect(!model.moderation.canBlockAuthor(of: theirs))
    }

    @Test func reportIndicatorFollowsNativeUpdatesAndRemoval() throws {
        let group = groupRecord(id: hex("ab"), name: "Reports")
        let state = try appState(accountRef: "reports-\(UUID())", accountIdHex: hex("11"))
        let conversation = ConversationViewModel(appState: state, group: group)
        var message = timelineRecord(id: hex("55"), groupId: group.groupIdHex, at: 1)
        func install(_ messages: [TimelineMessageRecordFfi]) {
            conversation.show(TimelinePageFfi(messages: messages, hasMoreBefore: false, hasMoreAfter: false))
        }
        install([message])
        #expect(!conversation.hasReports(message.messageIdHex))
        message.hasReports = true
        install([message])
        #expect(conversation.hasReports(message.messageIdHex))
        message.hasReports = false
        install([message])
        #expect(!conversation.hasReports(message.messageIdHex))
        message.hasReports = true
        install([message])
        install([])
        #expect(!conversation.hasReports(message.messageIdHex))
    }

    @Test func membersCanReadMessageReportsIncludingDismissedAndAccountSwitchClearsThem() async throws {
        let group = groupRecord(id: hex("ab"), name: "Reports", admins: [])
        let state = try appState(accountRef: "reports-\(UUID())", accountIdHex: hex("11"))
        let conversation = ConversationViewModel(appState: state, group: group)
        conversation.show()
        let message = timelineRecord(id: hex("55"), groupId: group.groupIdHex, at: 1)
        let client = ModerationFixture(message: message)
        _ = try await client.dismissReport(accountRef: "fixture", groupID: group.groupIdHex, reportID: "one")
        let model = MessageReportsModel(client: client)
        #expect(!conversation.moderation.canModerateReports)
        await model.load(messageID: message.messageIdHex, conversation: conversation, appState: state)
        #expect(model.reports.count == 2)
        #expect(model.reports.first?.dismissed == true)
        #expect(await client.requestedMessageID == message.messageIdHex)
        state.activeAccountRef = "another-account"
        await model.load(messageID: message.messageIdHex, conversation: conversation, appState: state)
        #expect(model.reports.isEmpty)
    }

    @Test func moderationPanelSeparatesDismissalFromDeletionAndHonorsPending() async throws {
        let me = hex("11")
        let group = groupRecord(id: String(repeating: "ab", count: 16), name: "Moderation", admins: [me])
        let state = try appState(accountRef: "moderation-\(UUID())", accountIdHex: me)
        let conversation = ConversationViewModel(appState: state, group: group)
        conversation.show()
        let message = timelineRecord(id: hex("55"), groupId: group.groupIdHex, at: 1)
        let client = ModerationFixture(message: message)
        let model = GroupModerationModel(client: client)
        await model.load(conversation: conversation, appState: state)
        #expect(model.entries.count == 2)
        let first = try #require(model.entries.first)
        await model.act(on: first, deleting: false, conversation: conversation, appState: state)
        #expect(await client.dismissCalls == 1)
        #expect(await client.deleteCalls == 0)
        #expect(model.entries.count == 1)
        #expect(model.entries.first?.message?.plaintext == message.plaintext)
        let second = try #require(model.entries.first)
        await client.setPending()
        await model.act(on: second, deleting: true, conversation: conversation, appState: state)
        #expect(model.pendingActions[second.id] == true)
        #expect(model.entries.first?.message?.deleted == false)
        await model.act(on: second, deleting: true, conversation: conversation, appState: state)
        #expect(await client.deleteCalls == 1)
        await client.finishDeletion()
        await model.load(conversation: conversation, appState: state)
        #expect(model.pendingActions.isEmpty)
        #expect(model.entries.first?.message?.deleted == true)
        #expect(model.entries.first?.message?.plaintext == "")
    }

    @Test func aReviewedVoiceMessageStopsWithItsReportOrTheScreen() async throws {
        let me = hex("11")
        let group = groupRecord(id: String(repeating: "ab", count: 16), name: "Moderation", admins: [me])
        let state = try appState(accountRef: "moderation-\(UUID())", accountIdHex: me)
        let conversation = ConversationViewModel(appState: state, group: group)
        conversation.show()
        var message = timelineRecord(id: hex("55"), groupId: group.groupIdHex, at: 1)
        message.media = [.accepted(attachmentIndex: 0, reference: MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/voice.m4a")],
            ciphertextSha256: hex("aa"), plaintextSha256: hex("bb"), nonceHex: String(repeating: "2", count: 24),
            fileName: "voice.m4a", mediaType: "audio/mp4", version: .v1, sourceEpoch: 1, dim: nil, thumbhash: nil))]
        let model = GroupModerationModel(client: ModerationFixture(message: message))
        let playback = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in FakeVoiceNotePlayer() }, acquireSession: { nil }, releaseSession: { _ in })
        func key(_ entry: GroupModerationModel.Entry) throws -> VoicePlaybackItemKey {
            VoicePlaybackItemKey(messageIdHex: message.messageIdHex, attachmentID: try #require(entry.mediaItems.first).id)
        }
        func play(_ entry: GroupModerationModel.Entry) async throws {
            let key = try key(entry)
            playback.togglePlayback(key: key, item: try #require(entry.mediaItems.first),
                                    loader: ConversationMediaLoader { _ in Data([1]) })
            try await eventually { playback.isPlaying(key) }
        }
        let host = UIHostingController(rootView: AnyView(GroupModerationView(
            conversation: conversation, model: model, voicePlayback: playback).environment(state)))
        try await withHostedWindow(host) { window in
            @MainActor func stops() async throws {
                try await eventually {
                    window.layoutIfNeeded()
                    return playback.activeKey == nil
                }
            }
            var button: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                button = accessibilityElement(labeled: L10n.string("Play audio message"), in: host.view as Any)
                return button != nil
            }
            // Without a runtime there is nothing to play, but the press arrives.
            #expect(try #require(button).accessibilityActivate())
            let first = try key(model.entries[0])
            try await eventually { playback.didFail(first) }

            // The other report of the same message stays.
            try await play(model.entries[0])
            await model.act(on: model.entries[0], deleting: false, conversation: conversation, appState: state)
            #expect(model.entries.count == 1)
            try await stops()

            try await play(model.entries[0])
            host.rootView = AnyView(EmptyView())
            try await stops()
        }
    }

    @Test func theReviewScreenStopsPlaybackWhenTheAccountChanges() async throws {
        let state = try appState(accountRef: "moderation-\(UUID())", accountIdHex: hex("11"))
        // Without admin rights the list is empty, so nothing else can stop it.
        let group = groupRecord(id: String(repeating: "ab", count: 16), name: "Moderation", admins: [])
        let playback = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in FakeVoiceNotePlayer() }, acquireSession: { nil }, releaseSession: { _ in })
        let host = UIHostingController(rootView: GroupModerationView(
            conversation: ConversationViewModel(appState: state, group: group), voicePlayback: playback).environment(state))
        try await withHostedWindow(host) { window in
            let key = VoicePlaybackItemKey(messageIdHex: hex("55"), attachmentID: "voice")
            let item = MessageMediaAttachment(
                id: "voice", reference: nil, fileName: "voice.m4a", mediaType: "audio/mp4", dim: nil, localData: Data([1]))
            playback.togglePlayback(key: key, item: item, loader: ConversationMediaLoader { _ in Data([1]) })
            try await eventually { playback.isPlaying(key) }

            state.activeAccountRef = "other"
            try await eventually {
                window.layoutIfNeeded()
                return playback.activeKey == nil
            }
        }
    }

    @Test func moderationPanelRejectsNonAdminsAndKeepsFailedActionsReviewable() async throws {
        let me = hex("11")
        var group = groupRecord(id: String(repeating: "ab", count: 16), name: "Moderation", admins: [])
        let state = try appState(accountRef: "moderation-\(UUID())", accountIdHex: me)
        let client = ModerationFixture(message: timelineRecord(id: hex("55"), groupId: group.groupIdHex, at: 1))
        let model = GroupModerationModel(client: client)
        let asMember = ConversationViewModel(appState: state, group: group)
        asMember.show()
        await model.load(conversation: asMember, appState: state)
        #expect(await client.readCalls == 0)
        group.admins = [me]
        let conversation = ConversationViewModel(appState: state, group: group)
        conversation.show()
        await model.load(conversation: conversation, appState: state)
        let entry = try #require(model.entries.first)
        await client.setFailing()
        await model.act(on: entry, deleting: false, conversation: conversation, appState: state)
        #expect(model.error != nil)
        #expect(model.entries.count == 2)
        #expect(model.pendingActions.isEmpty)
    }

    @Test func viewModelCapabilityRejectsMissingAccountAndMalformedMessageIds() async throws {
        let accountRef = "delete-capability-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "Capability test")
        let appState = try appState(accountRef: accountRef, accountIdHex: me)
        defer { appState.activeAccountRef = accountRef }
        let viewModel = ConversationViewModel(appState: appState, group: group)
        let valid = appRecord(id: hex("44"), groupId: group.groupIdHex, sender: me, direction: "sent")
        let malformed = appRecord(id: "not-hex", groupId: group.groupIdHex, sender: me, direction: "sent")

        #expect(viewModel.moderation.deleteCapability(for: malformed) == .unavailable)
        #expect(viewModel.moderation.deleteCapability(for: valid) == .unavailable)
        appState.activeAccountRef = nil
        #expect(viewModel.moderation.deleteCapability(for: valid) == .unavailable)
        #expect(!(await viewModel.moderation.deleteForMe(valid)))
    }

    @Test func hideStoreAcceptsEngineShapedGroupIds() {
        // The for-me path persists through MessageHideStore; a 16-byte group
        // id must produce a valid conversation key.
        let key = MessageHideStore.conversationKey(
            accountRef: "account-a",
            groupIdHex: String(repeating: "AB", count: 16)
        )
        #expect(key != nil)
        #expect(key?.hasSuffix(String(repeating: "ab", count: 16)) == true)
    }

    @Test func localHideIsScopedIdempotentAndClearedPerAccount() throws {
        let suiteName = "MessageDeletionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let messageId = hex("11")

        let first = MessageHideStore.hideMessage(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            messageIdHex: messageId.uppercased(),
            defaults: defaults
        )
        let second = MessageHideStore.hideMessage(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            messageIdHex: messageId,
            defaults: defaults
        )
        MessageHideStore.hideMessage(
            accountRef: "account:b",
            groupIdHex: hex("aa"),
            messageIdHex: hex("22"),
            defaults: defaults
        )

        #expect(first == [messageId])
        #expect(second == [messageId])
        #expect(MessageHideStore.hiddenMessageIds(
            accountRef: "account:a",
            groupIdHex: hex("bb"),
            defaults: defaults
        ).isEmpty)
        #expect(MessageHideStore.conversationKey(accountRef: "ab:c", groupIdHex: hex("aa"))
                != MessageHideStore.conversationKey(accountRef: "ab", groupIdHex: hex("aa")))
        #expect(MessageHideStore.conversationKey(accountRef: "account:a", groupIdHex: "not-hex") == nil)
        #expect(MessageHideStore.hideMessage(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            messageIdHex: "not-hex",
            defaults: defaults
        ).isEmpty)

        MessageHideStore.clearAll(accountRef: "account:a", defaults: defaults)

        #expect(MessageHideStore.hiddenMessageIds(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            defaults: defaults
        ).isEmpty)
        #expect(MessageHideStore.hiddenMessageIds(
            accountRef: "account:b",
            groupIdHex: hex("aa"),
            defaults: defaults
        ) == [hex("22")])
    }

    @Test func localHideWithoutSharedSuiteStoresNothingAndReportsFailure() {
        #expect(MessageHideStore.hideMessage(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            messageIdHex: hex("11"),
            defaults: nil
        ).isEmpty)
        #expect(MessageHideStore.hiddenMessageIds(
            accountRef: "account:a",
            groupIdHex: hex("aa"),
            defaults: nil
        ).isEmpty)
        MessageHideStore.clearAll(accountRef: "account:a", defaults: nil)
    }

    @Test func concurrentLocalHidesDoNotLoseUpdates() async throws {
        let suiteName = "MessageDeletionConcurrencyTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let accountRef = "account:concurrent"
        let groupId = hex("aa")
        let messageIds = (1...32).map { String(format: "%064x", $0) }

        await withTaskGroup(of: Void.self) { tasks in
            for messageId in messageIds {
                tasks.addTask {
                    _ = MessageHideStore.hideMessage(
                        accountRef: accountRef,
                        groupIdHex: groupId,
                        messageIdHex: messageId,
                        defaults: defaults
                    )
                }
            }
        }

        #expect(MessageHideStore.hiddenMessageIds(
            accountRef: accountRef,
            groupIdHex: groupId,
            defaults: defaults
        ) == Set(messageIds))
    }

    @Test func timelineFiltersPersistedHiddenRowsWithoutDroppingProjectionRecords() throws {
        let hiddenId = hex("11")
        let visibleId = hex("22")
        let replyId = hex("33")
        let store = TimelineStore(appState: nil, groupIdHex: hex("aa"), hiddenMessageIds: [hiddenId])
        let page = TimelinePageFfi(
            messages: [
                timelineRecord(id: hiddenId, at: 1),
                timelineRecord(id: visibleId, at: 2),
                timelineRecord(id: replyId, at: 3, replyToMessageIdHex: hiddenId),
            ],
            hasMoreBefore: false,
            hasMoreAfter: false
        )

        store.applyConversationWindowPage(page)

        #expect(renderedMessageIds(in: store) == [visibleId, replyId])
        #expect(store.record(for: hiddenId) != nil)
        #expect(store.replyPreview(for: try #require(store.record(for: replyId))) != nil)

        store.setHiddenMessageIds([hiddenId, visibleId])
        #expect(renderedMessageIds(in: store) == [replyId])

        store.setHiddenMessageIds([hiddenId])
        #expect(renderedMessageIds(in: store) == [visibleId, replyId])
    }

    @Test func loadedReplyTargetFallbackDoesNotResurfaceDeletedPlaintext() throws {
        let parentId = hex("71")
        let replyId = hex("72")
        let store = TimelineStore(appState: nil, groupIdHex: hex("aa"))
        let parent = timelineRecord(id: parentId, at: 1, deleted: true)
        let reply = timelineRecord(
            id: replyId,
            at: 2,
            replyToMessageIdHex: parentId,
            includeReplyPreview: false
        )

        store.applyConversationWindowPage(TimelinePageFfi(messages: [parent, reply], hasMoreBefore: false, hasMoreAfter: false))

        let replyRecord = try #require(store.record(for: replyId))
        #expect(store.replyPreview(for: replyRecord)?.text == "This message was deleted")
    }

    @Test func deleteForMePublishesNothingAndSurvivesReopening() async throws {
        let accountRef = "delete-local-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "Local delete test")
        let appState = try appState(accountRef: accountRef, accountIdHex: me)
        var remoteDeleteCalls = 0
        let message = appRecord(id: hex("44"), groupId: group.groupIdHex, sender: hex("22"), direction: "received")
        let rows = [timelineRecord(id: message.messageIdHex, groupId: group.groupIdHex, sender: message.sender, at: 1)]
        defer { MessageHideStore.clearAll(accountRef: accountRef) }

        let (store, moderation) = moderatedChat(appState, group, rows: rows) { _, _, _, _ in
            remoteDeleteCalls += 1
            return SendSummaryFfi(published: 1, messageIds: [])
        }
        #expect(await moderation.deleteForMe(message))
        #expect(store.timeline.isEmpty)
        #expect(remoteDeleteCalls == 0)

        let reopened = ConversationViewModel(appState: appState, group: group)
        reopened.show(TimelinePageFfi(messages: rows, hasMoreBefore: false, hasMoreAfter: false))
        #expect(reopened.timeline.isEmpty)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func directMessageAdminCannotDeleteAnotherSendersMessageForEveryone() async throws {
        let accountRef = "delete-dm-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "", admins: [me])
        try await withTestClient { client in
            let appState = try appState(accountRef: accountRef, accountIdHex: me, client: client)
            var remoteDeleteCalls = 0
            let message = appRecord(id: hex("55"), groupId: group.groupIdHex, sender: hex("22"), direction: "received")
            let (_, moderation) = moderatedChat(
                appState, group, rows: [timelineRecord(id: message.messageIdHex, groupId: group.groupIdHex, sender: message.sender, at: 1)],
                isDirectMessage: true, isSelfAdmin: true
            ) { _, _, _, _ in
                remoteDeleteCalls += 1
                return SendSummaryFfi(published: 1, messageIds: [])
            }

            #expect(moderation.deleteCapability(for: message).canDeleteForMe)
            #expect(!moderation.deleteCapability(for: message).canDeleteForEveryone)
            let deleted = await moderation.deleteForEveryone(message)
            #expect(!deleted)
            #expect(remoteDeleteCalls == 0)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func canonicalTimelineRecordPreventsSpoofedSenderAuthorization() async throws {
        let accountRef = "delete-spoof-\(UUID().uuidString)"
        let me = hex("11")
        let other = hex("22")
        let messageId = hex("56")
        let group = groupRecord(id: hex("aa"), name: "Authorization test")
        try await withTestClient { client in
            let appState = try appState(accountRef: accountRef, accountIdHex: me, client: client)
            var remoteDeleteCalls = 0
            let (_, moderation) = moderatedChat(
                appState, group, rows: [timelineRecord(id: messageId, groupId: group.groupIdHex, sender: other, at: 1)]
            ) { _, _, _, _ in
                remoteDeleteCalls += 1
                return SendSummaryFfi(published: 1, messageIds: [])
            }
            let spoofed = appRecord(id: messageId, groupId: group.groupIdHex, sender: me, direction: "sent")

            let capability = moderation.deleteCapability(for: spoofed)
            #expect(capability.canDeleteForMe)
            #expect(!capability.canDeleteForEveryone)
            let deleted = await moderation.deleteForEveryone(spoofed)
            #expect(!deleted)
            #expect(remoteDeleteCalls == 0)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func failedRemoteDeleteRollsBackAndCanBeRetried() async throws {
        let accountRef = "delete-failure-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "Failure test")
        try await withTestClient { client in
            let appState = try appState(accountRef: accountRef, accountIdHex: me, client: client)
            var remoteDeleteCalls = 0
            let message = appRecord(id: hex("66"), groupId: group.groupIdHex, sender: me, direction: "sent")
            let (store, moderation) = moderatedChat(
                appState, group, rows: [timelineRecord(id: message.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1)]
            ) { _, _, _, _ in
                remoteDeleteCalls += 1
                throw DeleteTestError.failed
            }

            let deleted = await moderation.deleteForEveryone(message)
            #expect(!deleted)
            #expect(remoteDeleteCalls == 1)
            #expect(!store.isDeleted(message.messageIdHex))
            #expect(store.timeline.count == 1)
            #expect(moderation.deleteCapability(for: message).canDeleteForEveryone)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func deletingAMessageRemovesItsDecryptedMediaUnlessItFails() async throws {
        let accountRef = "delete-media-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "Media test")
        let bytes = Data("photo in a message".utf8)
        let encrypted = await MediaPlaintextHash.digest(Data("the same photo, encrypted".utf8))
        let photo = MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://blossom.example/\(encrypted)")],
            ciphertextSha256: encrypted, plaintextSha256: await MediaPlaintextHash.digest(bytes),
            nonceHex: String(repeating: "2", count: 24),
            fileName: "photo.jpg", mediaType: "image/jpeg", version: .v2, sourceEpoch: 0, dim: nil, thumbhash: nil)
        let message = appRecord(id: hex("88"), groupId: group.groupIdHex, sender: me, direction: "sent")
        var row = timelineRecord(id: message.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1)
        row.media = [.accepted(attachmentIndex: 0, reference: photo)]
        defer { MessageHideStore.clearAll(accountRef: accountRef) }

        try await withTestClient { client in
            let appState = try appState(accountRef: accountRef, accountIdHex: me, client: client)
            @MainActor func deletes(forEveryone: Bool, succeeding: Bool) async -> Bool {
                let (_, moderation) = moderatedChat(appState, group, rows: [row]) { _, _, _, _ in
                    if !succeeding { throw DeleteTestError.failed }
                    return SendSummaryFfi(published: 1, messageIds: [])
                }
                await MessageMediaCache.store(bytes, for: photo)
                return forEveryone ? await moderation.deleteForEveryone(message) : await moderation.deleteForMe(message)
            }

            #expect(await !deletes(forEveryone: true, succeeding: false))
            #expect(await MessageMediaCache.cachedData(for: photo) != nil)
            #expect(await deletes(forEveryone: true, succeeding: true))
            #expect(await MessageMediaCache.cachedData(for: photo) == nil)
            #expect(await deletes(forEveryone: false, succeeding: true))
            #expect(await MessageMediaCache.cachedData(for: photo) == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func repeatedRemoteDeleteStartsOnlyOneMutation() async throws {
        let accountRef = "delete-repeat-\(UUID().uuidString)"
        let me = hex("11")
        let group = groupRecord(id: hex("aa"), name: "Repeat test")
        try await withTestClient { client in
            let appState = try appState(accountRef: accountRef, accountIdHex: me, client: client)
            let barrier = (entered: TestLatch(), released: TestLatch())
            var remoteDeleteCalls = 0
            let message = appRecord(id: hex("77"), groupId: group.groupIdHex, sender: me, direction: "sent")
            let (store, moderation) = moderatedChat(
                appState, group, rows: [timelineRecord(id: message.messageIdHex, groupId: group.groupIdHex, sender: me, at: 1)]
            ) { _, _, _, _ in
                remoteDeleteCalls += 1
                if remoteDeleteCalls == 1 {
                    barrier.entered.signal()
                    try? await barrier.released.wait()
                }
                return SendSummaryFfi(published: 1, messageIds: [])
            }

            let first = Task { await moderation.deleteForEveryone(message) }
            try await barrier.entered.wait()
            let repeated = await moderation.deleteForEveryone(message)
            barrier.released.signal()
            let firstResult = await first.value

            #expect(firstResult)
            #expect(!repeated)
            #expect(remoteDeleteCalls == 1)
            #expect(store.isDeleted(message.messageIdHex))
        }
    }

    /// What the active account may do in a chat that exists only as `rows`.
    private func moderatedChat(
        _ appState: AppState,
        _ group: AppGroupRecordFfi,
        rows: [TimelineMessageRecordFfi],
        isDirectMessage: Bool = false,
        isSelfAdmin: Bool = false,
        deleteMessage: @escaping ConversationModeration.DeleteMessageOperation
    ) -> (store: TimelineStore, moderation: ConversationModeration) {
        let store = TimelineStore(appState: appState, groupIdHex: group.groupIdHex)
        store.show(rows)
        let moderation = ConversationModeration(
            appState: appState,
            timelineStore: store,
            openedAccountRef: appState.activeAccountRef,
            chat: .init(
                groupIdHex: { group.groupIdHex }, isDirectMessage: { isDirectMessage },
                isSelfAdmin: { isSelfAdmin }, canSendMessages: { true }
            ),
            deleteMessage: deleteMessage
        )
        return (store, moderation)
    }

    private func appState(
        accountRef: String,
        accountIdHex: String,
        client: MarmotClient? = nil,
        reportingAvailable: @escaping @MainActor (MarmotClient?) -> Bool = AppState.moderationReportingAvailable(on:)
    ) throws -> AppState {
        let state = AppState.test(client: client, moderationReportingAvailability: reportingAvailable)
        state.accountStore.accounts = [
            AccountSummaryFfi(
                label: accountRef,
                accountIdHex: accountIdHex,
                localSigning: true,
                signedOut: false,
                running: true
            ),
        ]
        state.activeAccountRef = accountRef
        return state
    }

    private func groupRecord(
        id: String,
        name: String,
        admins: [String] = []
    ) -> AppGroupRecordFfi {
        AppGroupRecordFfi(
            groupIdHex: id,
            endpoint: "",
            name: name,
            description: "",
            admins: admins,
            relays: [],
            nostrGroupIdHex: "",
            avatarUrl: nil,
            avatarDim: nil,
            avatarThumbhash: nil,
            encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                componentId: 0,
                component: "",
                required: false,
                mediaFormat: "",
                allowedLocatorKinds: [],
                defaultBlobEndpoints: []
            ),
            archived: false,
            pendingConfirmation: false,
            selfMembership: .member,
            welcomerAccountIdHex: nil,
            viaWelcomeMessageIdHex: nil
        )
    }

    private func appRecord(
        id: String,
        groupId: String,
        sender: String,
        direction: String
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: id,
            direction: direction,
            groupIdHex: groupId,
            sender: sender,
            plaintext: "message",
            contentTokens: .emptyDocument,
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 1,
            receivedAt: 1
        )
    }

    private func timelineRecord(
        id: String,
        groupId: String = String(repeating: "aa", count: 32),
        sender: String = String(repeating: "22", count: 32),
        at: UInt64,
        replyToMessageIdHex: String? = nil,
        includeReplyPreview: Bool = true,
        deleted: Bool = false
    ) -> TimelineMessageRecordFfi {
        TimelineMessageRecordFfi(
            messageIdHex: id,
            sourceMessageIdHex: id,
            direction: "received",
            groupIdHex: groupId,
            sender: sender,
            plaintext: "message \(at)",
            contentTokens: .emptyDocument,
            kind: MessageSemantics.kindChat,
            tags: replyToMessageIdHex.map {
                [MessageTagFfi(values: [MessageSemantics.eventRefTag, $0])]
            } ?? [],
            timelineAt: at,
            receivedAt: at,
            replyToMessageIdHex: replyToMessageIdHex,
            replyPreview: includeReplyPreview ? replyToMessageIdHex.map {
                TimelineReplyPreviewFfi(
                    messageIdHex: $0,
                    sender: hex("22"),
                    plaintext: "hidden target",
                    kind: MessageSemantics.kindChat,
                    mediaJson: nil,
                    media: [],
                    deleted: false
                )
            } : nil,
            mediaJson: nil,
            media: [],
            groupSystem: nil,
            reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []),
            edit: nil,
            deleted: deleted,
            deletedByMessageIdHex: nil,
            invalidationStatus: nil
        )
    }

    private func renderedMessageIds(in store: TimelineStore) -> [String] {
        store.timeline.compactMap { item in
            guard case .message(let record, _) = item.kind else { return nil }
            return record.messageIdHex
        }
    }
}

private enum DeleteTestError: Error {
    case failed
}

private actor ModerationFixture: GroupModerationClient, MessageReportsClient {
    private(set) var requestedMessageID: String?
    func messageReports(accountRef: String, groupID: String, messageID: String, after: String?) async throws -> ContentReportPageFfi {
        requestedMessageID = messageID
        return try await contentReports(accountRef: accountRef, groupID: groupID, after: after)
    }
    var message: TimelineMessageRecordFfi
    var dismissed = Set<String>()
    var pending = false
    var failing = false
    private(set) var dismissCalls = 0
    private(set) var deleteCalls = 0
    private(set) var readCalls = 0

    init(message: TimelineMessageRecordFfi) { self.message = message }
    func setPending() { pending = true }
    func setFailing() { failing = true }
    func finishDeletion() {
        message.deleted = true
        message.plaintext = ""
        pending = false
    }
    func contentReports(accountRef: String, groupID: String, after: String?) async throws -> ContentReportPageFfi {
        readCalls += 1
        return ContentReportPageFfi(reports: ["one", "two"].map {
            ContentReportFfi(reportIdHex: $0, messageIdHex: message.messageIdHex,
                messageAuthor: message.sender, reporter: message.sender, reason: .spam,
                explanation: "", reportedAt: 1, dismissed: dismissed.contains($0))
        }, nextCursor: nil)
    }
    func reportedMessage(accountRef: String, groupID: String, messageID: String) async throws -> TimelineMessageRecordFfi? { message }
    func dismissReport(accountRef: String, groupID: String, reportID: String) async throws -> SendSummaryFfi {
        dismissCalls += 1
        if failing { throw URLError(.notConnectedToInternet) }
        if !pending { dismissed.insert(reportID) }
        return summary()
    }
    func deleteMessage(accountRef: String, groupIdHex: String, targetMessageId: String) async throws -> SendSummaryFfi {
        deleteCalls += 1
        if failing { throw URLError(.notConnectedToInternet) }
        if !pending { finishDeletion() }
        return summary()
    }
    private func summary() -> SendSummaryFfi {
        SendSummaryFfi(published: pending ? 0 : 1, messageIds: ["operation"],
            acceptDisposition: pending ? .acceptedPending : .published, maintenanceDisposition: .ready)
    }
}
