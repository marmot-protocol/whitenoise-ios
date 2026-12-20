import Foundation
import Observation
import Synchronization
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct ChatListPreviewCacheTests {

    @Test func pendingLeaveKeepsMembershipAndWithholdsDelete() throws {
        let model = ChatsListViewModel(appState: AppState.test())
        let activeRow = row()
        model.applyChatListSnapshot([activeRow])
        model.markGroupLeavePending(groupIdHex: activeRow.groupIdHex)

        let item = try #require(model.item(groupIdHex: activeRow.groupIdHex))
        #expect(item.selfMembership == .member)
        #expect(item.departureStatus == .leaving)
        #expect(item.departureAction == nil)
    }

    @Test func latePendingResultDoesNotOverwriteEndedMembership() throws {
        let model = ChatsListViewModel(appState: AppState.test())
        let removedRow = row(selfMembership: .removed)
        model.applyChatListSnapshot([removedRow])
        model.markGroupLeavePending(groupIdHex: removedRow.groupIdHex)

        let item = try #require(model.item(groupIdHex: removedRow.groupIdHex))
        #expect(item.selfMembership == .removed)
        #expect(item.departureAction == .deleteLocally)
    }

    @Test func rowMutePresentationUsesTheAppPreference() {
        var nativeRow = row()
        nativeRow.muted = true
        nativeRow.mutedUntilMs = 1_800_003_600_000
        #expect(!ChatsListViewModel.Item(row: nativeRow, avatarURL: nil, title: "Room").isMuted)
        #expect(ChatsListViewModel.Item(row: row(), avatarURL: nil, title: "Room", isMuted: true).isMuted)

        nativeRow.muted = false
        nativeRow.mutedUntilMs = nil
        #expect(!ChatsListViewModel.Item(row: nativeRow, avatarURL: nil, title: "Room").isMuted)
    }

    @Test func itemCachesSanitizedPreviewAndLowercaseSearchHaystackAtConstruction() {
        let bech32 = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
        let tokens = MarkdownDocumentFfi(blocks: [
            .paragraph(inlines: [
                .text(content: "Hello "),
                .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: bech32)),
            ]),
        ], truncated: false)
        var resolverCalls = 0

        let item = ChatsListViewModel.Item(
            row: row(
                title: " Team\nRoom ",
                lastMessage: preview(plaintext: "fallback", contentTokens: tokens)
            ),
            avatarURL: nil,
            title: "Team Room",
            mentionDisplayName: { entity in
                resolverCalls += 1
                return entity.bech32 == bech32 ? "ALICE" : nil
            }
        )

        #expect(item.title == "Team Room")
        #expect(item.previewText == "Hello @ALICE")
        #expect(item.searchHaystack.contains("team room"))
        #expect(item.searchHaystack.contains("hello @alice"))

        _ = item.previewText
        _ = item.searchHaystack
        #expect(resolverCalls == 1)
    }

    @Test func chatRowPreservesJoinedEmojiInSentMessagesAndPollQuestions() {
        let england = "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
        for (kind, text, expected) in [
            (MessageSemantics.kindChat, "🤷‍♂️", "🤷‍♂️"),
            (MessageSemantics.kindChat, "👩🏽‍💻\n\(england) a\u{200D}b\u{2060}", "👩🏽‍💻 \(england) ab"),
            (MessageSemantics.kindPoll, "Which 👨‍👩‍👧?", "📊 " + L10n.formatted("Poll: %@", "Which 👨‍👩‍👧?")),
        ] {
            let item = ChatsListViewModel.Item(
                row: row(lastMessage: preview(sender: "self", plaintext: text, kind: kind)),
                avatarURL: nil, title: "Room"
            )
            let subtitle = ChatRow.previewPresentation(for: item, activeAccountIdHex: "self", senderName: names)
            #expect(subtitle == ChatRowPreviewPresentation(prefix: L10n.string("You"), body: expected))
        }
    }

    @Test(arguments: [Character("😀"), Character("👩🏽‍❤️‍💋‍👨🏻")])
    func longChatPreviewEndsOnAWholeEmoji(emoji: Character) throws {
        let message = "x" + String(repeating: String(emoji), count: 140)
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: preview(plaintext: message)), avatarURL: nil, title: "Room"
        )
        let text = try #require(item.previewText)
        #expect(text.first == "x")
        #expect(text.last == emoji)
        #expect(text.dropFirst().allSatisfy { $0 == emoji })
        #expect(text.count <= 140)
        #expect(text.unicodeScalars.count <= 1_120)
    }

    @Test func chatRowSubtitleDecoratesCachedPreviewTextOnly() {
        let sentItem = ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(sender: "self", plaintext: " hello\nthere ")
            ),
            avatarURL: nil,
            title: "Room"
        )
        #expect(ChatRow.previewPresentation(
            for: sentItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: L10n.string("You"), body: "hello there"))

        let emptySentItem = ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(sender: "self", plaintext: "   ")
            ),
            avatarURL: nil,
            title: "Room"
        )
        #expect(ChatRow.previewPresentation(
            for: emptySentItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You sent a message")))

        let emptyItem = ChatsListViewModel.Item(row: row(lastMessage: nil), avatarURL: nil, title: "Room")
        #expect(ChatRow.previewPresentation(
            for: emptyItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("No messages yet")))
    }

    @Test func groupPreviewUsesProjectedSenderNameWhileDirectMessageDoesNot() {
        let groupItem = ChatsListViewModel.Item(
            row: row(lastMessage: preview(senderDisplayName: " Alice ")),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false
        )
        let directItem = ChatsListViewModel.Item(
            row: row(lastMessage: preview(senderDisplayName: "Alice")),
            avatarURL: nil,
            title: "Alice",
            isDirectMessage: true
        )

        #expect(ChatRow.previewPresentation(
            for: groupItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: "Alice", body: "hello"))
        #expect(ChatRow.previewPresentation(
            for: directItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: "hello"))
    }

    @Test func groupPreviewSkipsSenderNameFallbackWhenProjectedSenderDisplayNameIsPresent() {
        let withProjectedName = ChatsListViewModel.Item(
            row: row(lastMessage: preview(senderDisplayName: " Alice ")),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false
        )
        var senderNameCalls = 0

        let projected = ChatRow.previewPresentation(
            for: withProjectedName,
            activeAccountIdHex: "self",
            senderName: { _ in
                senderNameCalls += 1
                return "Fallback"
            }
        )

        #expect(projected == ChatRowPreviewPresentation(prefix: "Alice", body: "hello"))
        #expect(senderNameCalls == 0)

        let withBlankProjectedName = ChatsListViewModel.Item(
            row: row(lastMessage: preview(senderDisplayName: "   ")),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false
        )
        let fallback = ChatRow.previewPresentation(
            for: withBlankProjectedName,
            activeAccountIdHex: "self",
            senderName: { _ in
                senderNameCalls += 1
                return "Fallback"
            }
        )

        #expect(fallback == ChatRowPreviewPresentation(prefix: "Fallback", body: "hello"))
        #expect(senderNameCalls == 1)
    }

    @Test func unchangedPresentedSnapshotReusesItemsAndRebuildsOnChanges() throws {
        let appState = AppState.test()
        let owner = hex("01")
        let mentioned = hex("ab")
        let bech32 = try #require(NostrProfileReference.npub(fromAccountIdHex: mentioned))
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "owner", accountIdHex: owner, localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "owner"

        let suite = "ChatListPreviewCacheTests.Mute.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = ChatsListViewModel(
            appState: appState,
            muteSnapshot: { ChatMuteStore.notifyModeSnapshot(defaults: defaults) }
        )

        let tokens = MarkdownDocumentFfi(blocks: [
            .paragraph(inlines: [
                .text(content: "ping "),
                .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: bech32)),
            ]),
        ], truncated: false)
        let rowA = row(
            groupIdHex: hex("a1"),
            title: "Élodie Room",
            lastMessage: preview(messageIdHex: hex("b1"), plaintext: "fallback", contentTokens: tokens)
        )
        let rowB = row(
            groupIdHex: hex("a2"),
            title: "Second Room",
            lastMessage: preview(messageIdHex: hex("b2"), plaintext: "fallback", contentTokens: tokens)
        )

        func makePresented(_ row: ChatListRowFfi, avatarAsset: AvatarAssetFfi? = nil) -> PresentedChatRowFfi {
            PresentedChatRowFfi(
                row: row,
                presentation: ConversationPresentationFfi(
                    title: .literal(text: row.title),
                    avatar: .placeholder(stableSeed: row.groupIdHex, source: .groupFallback),
                    titleSource: .group,
                    avatarSource: .groupFallback,
                    peerId: nil,
                    resolution: .lastKnown
                ),
                avatarAsset: avatarAsset
            )
        }

        let version = PresentationVersionFfi(accountStoreEpoch: Data([1]), revision: 1)
        let initialSnapshot = PresentedChatListSnapshotFfi(
            rows: [makePresented(rowA), makePresented(rowB)],
            presentationVersion: version
        )
        model.applyPresentedSnapshot(initialSnapshot)
        let initialRevision = model.visibleRowsRevision
        let initialPreviewA = try #require(model.item(groupIdHex: rowA.groupIdHex)?.previewText)
        let initialHaystackA = try #require(model.item(groupIdHex: rowA.groupIdHex)?.searchHaystack)
        #expect(initialPreviewA.hasPrefix("ping @npub1"))
        #expect(ChatListSearch.matches(query: "elodie room", in: initialHaystackA))

        // No-op snapshot reuses items without firing observation changes on itemByGroupId.
        let observedChanges = Mutex(0)
        withObservationTracking {
            _ = model.item(groupIdHex: rowA.groupIdHex)
        } onChange: {
            observedChanges.withLock { $0 += 1 }
        }
        model.applyPresentedSnapshot(initialSnapshot)
        #expect(observedChanges.withLock { $0 } == 0)
        #expect(model.visibleRowsRevision == initialRevision)

        // Avatar-only backfill updates avatarAsset while preserving previewText and search haystack.
        let readyAsset = AvatarAssetFfi(
            target: "avatar-a",
            reference: "ref-a",
            availability: .ready,
            acquisition: nil,
            contentRevision: 1,
            byteCount: 64
        )
        let backfilledSnapshot = PresentedChatListSnapshotFfi(
            rows: [makePresented(rowA, avatarAsset: readyAsset), makePresented(rowB)],
            presentationVersion: version
        )
        model.applyPresentedSnapshot(backfilledSnapshot)
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.avatarAsset == readyAsset)
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.previewText == initialPreviewA)
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.searchHaystack == initialHaystackA)
        #expect(model.visibleRowsRevision != initialRevision)

        // Mute state changes invalidate reuse even when the presented snapshot is identical.
        ChatMuteStore.setMuted(true, accountIdHex: owner, groupIdHex: rowA.groupIdHex, defaults: defaults)
        model.applyPresentedSnapshot(backfilledSnapshot)
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.isMuted == true)
        #expect(model.item(groupIdHex: rowB.groupIdHex)?.isMuted == false)

        // Profile refresh invalidates reuse on the next snapshot.
        appState.seedDiscoveredProfile(profileMetadata(displayName: "Alice"), forAccountIdHex: mentioned)
        model.applyPresentedSnapshot(backfilledSnapshot)
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.previewText == "ping @Alice")
        #expect(model.item(groupIdHex: rowB.groupIdHex)?.previewText == "ping @Alice")

        // Model another chat's deadline crossing before the mute update refreshes the list.
        ChatMuteStore.setTimedMute(until: .now.addingTimeInterval(3600), accountIdHex: owner,
                                   groupIdHex: rowB.groupIdHex, defaults: defaults)
        model.applyPresentedSnapshot(backfilledSnapshot)
        #expect(model.item(groupIdHex: rowB.groupIdHex)?.isMuted == true)
        ChatMuteStore.setTimedMute(until: .now.addingTimeInterval(-1), accountIdHex: owner,
                                   groupIdHex: rowB.groupIdHex, defaults: defaults)
        ChatMuteStore.setMuted(false, accountIdHex: owner, groupIdHex: rowA.groupIdHex, defaults: defaults)
        model.refreshDisplayProjections()
        #expect(model.item(groupIdHex: rowA.groupIdHex)?.isMuted == false)
        #expect(model.item(groupIdHex: rowB.groupIdHex)?.isMuted == false)
    }

    @Test func mediaOnlyGroupPreviewShowsAttachmentLabelAndIcon() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: .photo, count: 1, senderDisplayName: "Alice")),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: "Alice", body: L10n.string("Image"), systemImageName: "photo"))
    }

    @Test(arguments: [
        (ChatListAttachmentKindFfi.photo, UInt32(1), L10n.string("Image"), "photo"),
        (.photo, 3, L10n.plural("%lld images", Int64(3)), "photo.on.rectangle"),
        (.video, 1, L10n.string("Video"), "video"),
        (.video, 2, L10n.plural("%lld videos", Int64(2)), "video"),
        (.audio, 1, L10n.string("Audio"), "waveform"),
        (.file, 1, L10n.string("Attachment"), "paperclip"),
        (.mixed, 4, L10n.plural("%lld media files", Int64(4)), "paperclip"),
    ])
    func mediaOnlyPreviewNamesTheAttachmentKindAndCount(
        kind: ChatListAttachmentKindFfi,
        count: UInt32,
        expectedBody: String,
        expectedSymbol: String
    ) {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: kind, count: count)),
            avatarURL: nil,
            title: "Alice",
            isDirectMessage: true
        )

        #expect(item.previewText == expectedBody)
        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: expectedBody, systemImageName: expectedSymbol))
    }

    @Test func ownMediaOnlyPreviewKeepsTheYouPrefix() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: .video, count: 1, sender: "self")),
            avatarURL: nil,
            title: "Room"
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: L10n.string("You"), body: L10n.string("Video"), systemImageName: "video"))
    }

    @Test func captionedMediaPreviewKeepsTheCaptionBesideTheIcon() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: .photo, count: 2, plaintext: "Beach day")),
            avatarURL: nil,
            title: "Alice",
            isDirectMessage: true
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: "Beach day", systemImageName: "photo.on.rectangle"))
    }

    @Test func deletedOrBlockedMediaPreviewShowsNoAttachmentIcon() {
        let deleted = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: .photo, count: 1, deleted: true)),
            avatarURL: nil,
            title: "Alice",
            isDirectMessage: true
        )
        let blocked = ChatsListViewModel.Item(
            row: row(lastMessage: mediaPreview(kind: .photo, count: 1)),
            avatarURL: nil,
            title: "Alice",
            isDirectMessage: true,
            isBlockedDirectPeer: true
        )

        #expect(ChatRow.previewPresentation(
            for: deleted,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ).systemImageName == nil)
        #expect(ChatRow.previewPresentation(
            for: blocked,
            activeAccountIdHex: "self",
            senderName: { _ in "Fallback" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You blocked this user")))
    }

    @Test func textOnlyPreviewShowsNoAttachmentIcon() {
        let item = ChatsListViewModel.Item(row: row(lastMessage: preview()), avatarURL: nil, title: "Room")

        #expect(item.previewSymbolName == nil)
    }

    @Test func groupSystemActivityDoesNotAddASenderPrefix() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: preview(
                sender: "",
                plaintext: #"{"v":1,"system_type":"member_added","text":"Member added"}"#,
                kind: MessageSemantics.kindGroupSystem,
                groupSystem: memberAdded(actor: nil, subject: nil)
            )),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: "Member added"))
    }

    @Test func groupSystemPreviewNamesActorAndSubjectFromTheProfileProjection() {
        let actor = hex("aa")
        let subject = hex("bb")
        withAppLanguage(.english) {
            let item = ChatsListViewModel.Item(
                row: row(lastMessage: preview(
                    sender: actor,
                    plaintext: """
                    {"v":1,"system_type":"member_added","text":"Member added",\
                    "data":{"actor":"\(actor)","subject":"\(subject)"}}
                    """,
                    kind: MessageSemantics.kindGroupSystem,
                    groupSystem: memberAdded(actor: actor, subject: subject)
                )),
                avatarURL: nil,
                title: "Room",
                isDirectMessage: false,
                systemEventNaming: GroupSystemEventNaming(
                    currentAccountIdHex: hex("cc"),
                    displayName: names
                )
            )

            #expect(item.previewText == "Alice added Bob")
            #expect(ChatRow.previewPresentation(
                for: item,
                activeAccountIdHex: hex("cc"),
                senderName: { _ in "Wrong sender" }
            ) == ChatRowPreviewPresentation(prefix: nil, body: "Alice added Bob"))
        }
    }

    @Test func groupSystemPreviewNamesTheLocalAccountAsYou() {
        let alice = hex("aa")
        let me = hex("cc")
        withAppLanguage(.english) {
            let iAdded = ChatsListViewModel.Item(
                row: row(lastMessage: preview(
                    sender: me,
                    plaintext: """
                    {"v":1,"system_type":"member_added","text":"Member added",\
                    "data":{"actor":"\(me)","subject":"\(alice)"}}
                    """,
                    kind: MessageSemantics.kindGroupSystem,
                    groupSystem: memberAdded(actor: me, subject: alice)
                )),
                avatarURL: nil,
                title: "Room",
                systemEventNaming: GroupSystemEventNaming(currentAccountIdHex: me, displayName: names)
            )
            let iWasAdded = ChatsListViewModel.Item(
                row: row(lastMessage: preview(
                    sender: alice,
                    plaintext: """
                    {"v":1,"system_type":"member_added","text":"Member added",\
                    "data":{"actor":"\(alice)","subject":"\(me)"}}
                    """,
                    kind: MessageSemantics.kindGroupSystem,
                    groupSystem: memberAdded(actor: alice, subject: me)
                )),
                avatarURL: nil,
                title: "Room",
                systemEventNaming: GroupSystemEventNaming(currentAccountIdHex: me, displayName: names)
            )

            #expect(iAdded.previewText == "You added Alice")
            #expect(iWasAdded.previewText == "Alice added you")
        }
    }

    @Test func groupSystemPreviewFallsBackToNpubsWithoutAProjection() {
        let actor = hex("aa")
        let subject = hex("bb")
        withAppLanguage(.english) {
            let item = ChatsListViewModel.Item(
                row: row(lastMessage: preview(
                    sender: actor,
                    plaintext: """
                    {"v":1,"system_type":"member_added","text":"Member added",\
                    "data":{"actor":"\(actor)","subject":"\(subject)"}}
                    """,
                    kind: MessageSemantics.kindGroupSystem,
                    groupSystem: memberAdded(actor: actor, subject: subject)
                )),
                avatarURL: nil,
                title: "Room"
            )

            #expect(item.previewText == "npub1424…amrcaj added npub1hwa…xw04hu")
        }
    }

    @Test func endedMembershipShowsTheSystemRowThatEndedIt() throws {
        let alice = hex("aa")
        let me = hex("cc")
        let naming = GroupSystemEventNaming(currentAccountIdHex: me, displayName: names)
        let cases: [(membership: SelfMembershipFfi, event: GroupSystemEventFfi)] = [
            (.removed, systemEvent("group_disbanded", actor: alice)),
            (.removed, systemEvent("member_removed", actor: alice, subject: me)),
            (.left, systemEvent("member_left", actor: me))
        ]
        for language in [AppLanguage.english, .spanish] {
            try withAppLanguage(language) {
                for testCase in cases {
                    let conversationText = try #require(GroupSystemEventPresentation.displayText(
                        projected: testCase.event, sender: alice, currentAccountIdHex: me, displayName: names
                    ))
                    let item = endedItem(testCase.event, membership: testCase.membership, naming: naming)

                    #expect(item.departureStatus == .membershipEnded(testCase.membership))
                    #expect(ChatRow.previewPresentation(
                        for: item, activeAccountIdHex: me, senderName: { _ in "Wrong sender" }
                    ) == ChatRowPreviewPresentation(prefix: nil, body: conversationText))
                }
            }
        }
    }

    @Test func endedMembershipKeepsTheDepartureTextWhenTheLatestSystemRowIsUnrelated() {
        let alice = hex("aa")
        let bob = hex("bb")
        let me = hex("cc")
        let naming = GroupSystemEventNaming(currentAccountIdHex: me, displayName: names)
        let cases: [(membership: SelfMembershipFfi, event: GroupSystemEventFfi, expected: String)] = [
            (.deviceRemoved, systemEvent("group_renamed", actor: alice, name: "Walks"),
             L10n.string("You were removed from this chat.")),
            (.removed, systemEvent("member_added", actor: alice, subject: bob),
             L10n.string("You were removed from this chat.")),
            (.removed, systemEvent("member_removed", actor: alice, subject: bob),
             L10n.string("You were removed from this chat.")),
            (.left, systemEvent("member_left", actor: bob),
             L10n.string("You left this chat."))
        ]
        for testCase in cases {
            let item = endedItem(testCase.event, membership: testCase.membership, naming: naming)

            #expect(ChatRow.previewPresentation(
                for: item, activeAccountIdHex: me, senderName: { _ in "Wrong sender" }
            ) == ChatRowPreviewPresentation(prefix: nil, body: testCase.expected))
        }
    }

    @Test func endedMembershipIgnoresAnUnprojectedSystemRow() {
        let alice = hex("aa")
        let me = hex("cc")
        let item = ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(
                    sender: alice,
                    plaintext: #"{"v":1,"system_type":"group_disbanded","data":{"actor":"\#(alice)"}}"#,
                    kind: MessageSemantics.kindGroupSystem
                ),
                selfMembership: .removed
            ),
            avatarURL: nil,
            title: "Room",
            systemEventNaming: GroupSystemEventNaming(currentAccountIdHex: me, displayName: names)
        )

        #expect(item.previewText?.isEmpty != false)
        #expect(ChatRow.previewPresentation(
            for: item, activeAccountIdHex: me, senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You were removed from this chat.")))
    }

    @Test func disbandedGroupPreviewNamesWhoEndedIt() {
        let actor = hex("aa")
        withAppLanguage(.spanish) {
            let item = ChatsListViewModel.Item(
                row: row(
                    lastMessage: preview(
                        sender: actor, plaintext: "",
                        kind: MessageSemantics.kindGroupSystem,
                        groupSystem: systemEvent("group_disbanded", actor: actor)
                    ),
                    selfMembership: .removed
                ),
                avatarURL: nil,
                title: "Room",
                systemEventNaming: GroupSystemEventNaming(currentAccountIdHex: hex("cc"), displayName: names)
            )

            #expect(ChatRow.previewPresentation(
                for: item, activeAccountIdHex: hex("cc"), senderName: { $0 }
            ).body == L10n.formatted("%@ ended the group", "Alice"))
        }
    }

    @Test func endedMembershipWithoutASystemRowKeepsTheDepartureText() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: preview(plaintext: "bye"), selfMembership: .removed),
            avatarURL: nil,
            title: "Room"
        )

        #expect(ChatRow.previewPresentation(
            for: item, activeAccountIdHex: nil, senderName: { $0 }
        ).body == L10n.string("You were removed from this chat."))
    }

    @Test func groupSystemPreviewUsesTheSenderWhenTheProjectionOmitsTheActor() {
        let subject = hex("bb")
        withAppLanguage(.english) {
            let item = ChatsListViewModel.Item(
                row: row(lastMessage: preview(
                    sender: hex("aa"),
                    plaintext: """
                    {"v":1,"system_type":"member_added","text":"Member added",\
                    "data":{"subject":"\(subject)"}}
                    """,
                    kind: MessageSemantics.kindGroupSystem,
                    groupSystem: memberAdded(actor: nil, subject: subject)
                )),
                avatarURL: nil,
                title: "Room",
                systemEventNaming: GroupSystemEventNaming(
                    currentAccountIdHex: hex("cc"),
                    displayName: names
                )
            )

            #expect(item.previewText == "Alice added Bob")
        }
    }

    @Test func terminalMembershipReplacesStaleMessagePreview() {
        let leftItem = ChatsListViewModel.Item(
            row: row(lastMessage: preview(), selfMembership: .left),
            avatarURL: nil,
            title: "Room"
        )
        let removedItem = ChatsListViewModel.Item(
            row: row(lastMessage: preview(), selfMembership: .removed),
            avatarURL: nil,
            title: "Room"
        )

        #expect(ChatRow.previewPresentation(
            for: leftItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You left this chat.")))
        #expect(ChatRow.previewPresentation(
            for: removedItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(
            prefix: nil,
            body: L10n.string("You were removed from this chat.")
        ))
    }

    /// A leave the group has not committed keeps `leaveRequestPending` true
    /// indefinitely, so only a row whose membership has *not* ended may report
    /// the leave as still in flight.
    @Test func onlyAnUnsettledLeavePreviewsAsProgress() {
        let leavingItem = ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(),
                selfMembership: .member,
                leaveRequestPending: true
            ),
            avatarURL: nil,
            title: "Room",
            leaveRequestPending: true
        )
        let departedItem = ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(),
                selfMembership: .left,
                leaveRequestPending: true
            ),
            avatarURL: nil,
            title: "Room",
            leaveRequestPending: true
        )

        #expect(ChatRow.previewPresentation(
            for: leavingItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("Leaving…")))
        #expect(ChatRow.previewPresentation(
            for: departedItem,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong sender" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("You left this chat.")))
        #expect(departedItem.departureAction == .deleteLocally)
        #expect(!departedItem.isActiveMember)
    }

    @Test func unansweredInvitePreviewNamesTheInviter() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: preview(), pendingConfirmation: true),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { $0 == self.inviterIdHex ? "Alice" : "Wrong account" }
        ) == ChatRowPreviewPresentation(
            prefix: nil,
            body: L10n.formatted("%@ has invited you to a secure chat", "Alice")
        ))
    }

    @Test func unansweredInvitePreviewFallsBackWhenTheInviterIsUnresolved() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: nil, pendingConfirmation: true),
            avatarURL: nil,
            title: "Room"
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Wrong account" }
        ) == ChatRowPreviewPresentation(
            prefix: nil,
            body: L10n.formatted(
                "%@ has invited you to a secure chat",
                L10n.string("Someone")
            )
        ))
    }

    @Test func answeredChatKeepsItsMessagePreview() {
        let item = ChatsListViewModel.Item(
            row: row(lastMessage: preview(), pendingConfirmation: false),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex
        )

        #expect(ChatRow.previewPresentation(
            for: item,
            activeAccountIdHex: "self",
            senderName: { _ in "Alice" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: "hello"))
    }

    @Test func terminalMembershipOutranksAPendingInvite() {
        let removed = ChatsListViewModel.Item(
            row: row(selfMembership: .removed, pendingConfirmation: true),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex
        )
        let left = ChatsListViewModel.Item(
            row: row(selfMembership: .left, pendingConfirmation: true),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex
        )
        let leaving = ChatsListViewModel.Item(
            row: row(leaveRequestPending: true, pendingConfirmation: true),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex,
            leaveRequestPending: true
        )

        #expect(ChatRow.previewPresentation(
            for: removed,
            activeAccountIdHex: "self",
            senderName: { _ in "Alice" }
        ) == ChatRowPreviewPresentation(
            prefix: nil,
            body: L10n.string("You were removed from this chat.")
        ))
        #expect(ChatRow.previewPresentation(
            for: left,
            activeAccountIdHex: "self",
            senderName: { _ in "Alice" }
        ) == ChatRowPreviewPresentation(
            prefix: nil,
            body: L10n.string("You left this chat.")
        ))
        #expect(ChatRow.previewPresentation(
            for: leaving,
            activeAccountIdHex: "self",
            senderName: { _ in "Alice" }
        ) == ChatRowPreviewPresentation(prefix: nil, body: L10n.string("Leaving…")))
    }

    @Test func inviterResolutionPrefersTheWelcomerAndOnlyAppliesWhilePending() {
        #expect(ChatsListViewModel.inviterAccountIdHex(
            pendingConfirmation: true,
            welcomerAccountIdHex: " ABCD ",
            directPeerAccountIdHex: "beef"
        ) == "abcd")
        #expect(ChatsListViewModel.inviterAccountIdHex(
            pendingConfirmation: true,
            welcomerAccountIdHex: "   ",
            directPeerAccountIdHex: "BEEF"
        ) == "beef")
        #expect(ChatsListViewModel.inviterAccountIdHex(
            pendingConfirmation: true,
            welcomerAccountIdHex: nil,
            directPeerAccountIdHex: nil
        ) == nil)
        #expect(ChatsListViewModel.inviterAccountIdHex(
            pendingConfirmation: false,
            welcomerAccountIdHex: "abcd",
            directPeerAccountIdHex: "beef"
        ) == nil)
    }

    @Test func directChatOpeningKeepsTheContactHeaderBeforeTheWindowArrives() throws {
        let state = AppState.test()
        let peer = String(repeating: "22", count: 32)
        var directRow = row(title: "Alice")
        directRow.groupName = ""
        directRow.conversationKind = .direct
        let item = ChatsListViewModel.Item(
            row: directRow, avatarURL: nil, title: "Alice",
            isDirectMessage: true, directPeerAccountIdHex: peer
        )
        let conversation = ConversationViewModel(
            appState: state, group: item.projectedGroup, initialTitle: item.title,
            initialOtherMember: item.directPeerAccountIdHex, initialMemberCount: 2
        )

        #expect(conversation.displayTitle == "Alice")
        #expect(conversation.displaySubtitle == nil)
        #expect(conversation.selectedAvatarSeed == peer)
    }

    @Test func projectedGroupCarriesTheInviterIntoTheConversation() {
        let item = ChatsListViewModel.Item(
            row: row(pendingConfirmation: true),
            avatarURL: nil,
            title: "Room",
            inviterAccountIdHex: inviterIdHex
        )

        #expect(item.projectedGroup.welcomerAccountIdHex == inviterIdHex)
        #expect(item.projectedGroup.pendingConfirmation)
    }

    private let inviterIdHex = String(repeating: "a4", count: 32)

    @Test func inviterReadPlanSkipsGroupsWhoseLookupAlreadyCompleted() {
        let groupIds = [hex("aa"), hex("bb")]
        let pendingInviteGroupIds = Set(groupIds)

        let firstPass = ChatsListViewModel.inviterReadPlan(
            groupIds: groupIds,
            pendingInviteGroupIds: pendingInviteGroupIds,
            resolvedInviterGroupIds: [],
            completedLookupGroupIds: [],
            knownPeerGroupIds: [],
            limit: 8
        )

        #expect(firstPass.read == groupIds)
        #expect(firstPass.deferred.isEmpty)

        let secondPass = ChatsListViewModel.inviterReadPlan(
            groupIds: groupIds,
            pendingInviteGroupIds: pendingInviteGroupIds,
            resolvedInviterGroupIds: [],
            completedLookupGroupIds: Set(groupIds),
            knownPeerGroupIds: [],
            limit: 8
        )

        #expect(secondPass.read.isEmpty)
        #expect(secondPass.deferred.isEmpty)
    }

    @Test func inviterReadPlanDefersInvitesPastTheBatchLimitAndDrainsThem() {
        let groupIds = (0 ..< 20).map { String(format: "%064x", $0) }
        let pendingInviteGroupIds = Set(groupIds)
        var completedLookupGroupIds: Set<String> = []
        var readCounts: [Int] = []
        var deferredCounts: [Int] = []

        while true {
            let plan = ChatsListViewModel.inviterReadPlan(
                groupIds: groupIds,
                pendingInviteGroupIds: pendingInviteGroupIds,
                resolvedInviterGroupIds: [],
                completedLookupGroupIds: completedLookupGroupIds,
                knownPeerGroupIds: [],
                limit: 8
            )
            if plan.read.isEmpty {
                #expect(plan.deferred.isEmpty)
                break
            }
            readCounts.append(plan.read.count)
            deferredCounts.append(plan.deferred.count)
            completedLookupGroupIds.formUnion(plan.read)
        }

        #expect(readCounts == [8, 8, 4])
        #expect(deferredCounts == [12, 4, 0])
        #expect(completedLookupGroupIds == pendingInviteGroupIds)
    }

    @Test func inviterLookupStopsRetryingAfterRepeatedFailures() {
        #expect(ChatsListViewModel.shouldRetryInviterLookup(failureCount: 1))
        #expect(ChatsListViewModel.shouldRetryInviterLookup(failureCount: 2))
        #expect(!ChatsListViewModel.shouldRetryInviterLookup(failureCount: 3))
        #expect(!ChatsListViewModel.shouldRetryInviterLookup(failureCount: 4))
    }

    @Test func inviterReadPlanSkipsAnsweredResolvedAndAlreadyPeeredInvites() {
        let peerKnown = hex("aa")
        let needsRead = hex("bb")
        let answered = hex("cc")
        let alreadyResolved = hex("dd")

        let plan = ChatsListViewModel.inviterReadPlan(
            groupIds: [peerKnown, needsRead, answered, alreadyResolved],
            pendingInviteGroupIds: [peerKnown, needsRead, alreadyResolved],
            resolvedInviterGroupIds: [alreadyResolved],
            completedLookupGroupIds: [],
            knownPeerGroupIds: [peerKnown],
            limit: 8
        )

        #expect(plan.read == [needsRead])
        #expect(plan.deferred.isEmpty)
    }

    private func row(
        groupIdHex: String = "0123456789abcdef",
        title: String = "Room",
        lastMessage: ChatListMessagePreviewFfi? = nil,
        selfMembership: SelfMembershipFfi = .member,
        leaveRequestPending: Bool = false,
        pendingConfirmation: Bool = false
    ) -> ChatListRowFfi {
        ChatListRowFfi(
            groupIdHex: groupIdHex,
            pinned: false,
            pinnedPosition: nil,
            archived: false,
            pendingConfirmation: pendingConfirmation,
            title: title,
            groupName: title,
            avatarUrl: nil,
            avatar: nil,
            lastMessage: lastMessage,
            unreadCount: 0,
            hasUnread: false,
            manuallyMarkedUnread: false,
            unreadMentionCount: 0,
            unreadMention: false,
            firstUnreadMessageIdHex: nil,
            lastReadMessageIdHex: nil,
            lastReadTimelineAt: nil,
            conversationCreatedAt: 1,
            activitySortAt: 1,
            updatedAt: 1,
            selfMembership: selfMembership,
            conversationKind: .group,
            muted: false,
            mutedUntilMs: nil,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestPending ? 1_000 : nil
        )
    }

    private func endedItem(
        _ event: GroupSystemEventFfi,
        membership: SelfMembershipFfi,
        naming: GroupSystemEventNaming
    ) -> ChatsListViewModel.Item {
        ChatsListViewModel.Item(
            row: row(
                lastMessage: preview(
                    sender: hex("aa"), plaintext: "",
                    kind: MessageSemantics.kindGroupSystem, groupSystem: event
                ),
                selfMembership: membership
            ),
            avatarURL: nil,
            title: "Room",
            isDirectMessage: false,
            systemEventNaming: naming
        )
    }

    private func memberAdded(actor: String?, subject: String?) -> GroupSystemEventFfi {
        GroupSystemEventFfi(
            provenance: .authenticatedGroupState, actorDisplayName: nil, subjectDisplayName: nil,
            systemType: "member_added", text: "Member added", actorAccountIdHex: actor,
            subjectAccountIdHex: subject, name: nil, oldName: nil,
            oldRetentionSeconds: nil, newRetentionSeconds: nil
        )
    }

    private func systemEvent(
        _ systemType: String, actor: String?, subject: String? = nil, name: String? = nil
    ) -> GroupSystemEventFfi {
        GroupSystemEventFfi(
            provenance: .authenticatedGroupState, actorDisplayName: nil, subjectDisplayName: nil,
            systemType: systemType, text: "", actorAccountIdHex: actor,
            subjectAccountIdHex: subject, name: name, oldName: nil,
            oldRetentionSeconds: nil, newRetentionSeconds: nil
        )
    }

    private func preview(
        messageIdHex: String = "01",
        sender: String = "sender",
        senderDisplayName: String? = nil,
        plaintext: String = "hello",
        contentTokens: MarkdownDocumentFfi = MarkdownDocumentFfi(blocks: [], truncated: false),
        kind: UInt64 = MessageSemantics.kindChat,
        groupSystem: GroupSystemEventFfi? = nil,
        timelineAt: UInt64 = 1,
        deleted: Bool = false
    ) -> ChatListMessagePreviewFfi {
        ChatListMessagePreviewFfi(
            groupSystem: groupSystem,
            messageIdHex: messageIdHex,
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: kind,
            timelineAt: timelineAt,
            deleted: deleted
        )
    }

    private func mediaPreview(
        kind: ChatListAttachmentKindFfi,
        count: UInt32,
        sender: String = "sender",
        senderDisplayName: String? = nil,
        plaintext: String = "",
        deleted: Bool = false
    ) -> ChatListMessagePreviewFfi {
        var message = preview(
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            deleted: deleted
        )
        message.attachmentKind = kind
        message.attachmentCount = count
        return message
    }

    private func names(_ accountIdHex: String) -> String {
        switch accountIdHex.prefix(2) {
        case "aa": "Alice"
        case "bb": "Bob"
        default: IdentityFormatter.short(accountIdHex)
        }
    }
}
