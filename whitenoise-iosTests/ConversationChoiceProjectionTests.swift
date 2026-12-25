import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct ConversationChoiceProjectionTests {
    private let me = String(repeating: "aa", count: 32)
    private let alice = String(repeating: "bb", count: 32)
    private let bob = String(repeating: "cc", count: 32)

    @Test func includesNamedUnnamedAndArchivedTwoPersonConversationsByRecency() {
        let unnamed = snapshot(
            groupIdHex: "unnamed",
            name: nil,
            members: [me, alice],
            lastActivityAt: 20
        )
        let named = snapshot(
            groupIdHex: "named",
            name: "Trip planning",
            members: [alice, me],
            lastActivityAt: 30
        )
        let archived = snapshot(
            groupIdHex: "archived",
            name: nil,
            members: [me, alice],
            isArchived: true,
            lastActivityAt: 10
        )

        let choices = ConversationChoiceProjection.choices(
            in: [unnamed, archived, named],
            targetAccountIdHex: alice,
            myAccountIdHex: me
        )

        #expect(choices.map(\.groupIdHex) == ["named", "unnamed", "archived"])
        #expect(choices.first?.name == "Trip planning")
        #expect(choices.last?.isArchived == true)
    }

    @Test func ignoresConversationKindButRequiresAnExactActiveTwoPersonRoster() {
        let namedGroup = snapshot(
            groupIdHex: "named-group",
            name: "Pair",
            members: [me, alice],
            conversationKind: .group,
            lastActivityAt: 30
        )
        let larger = snapshot(
            groupIdHex: "larger",
            name: nil,
            members: [me, alice, bob],
            lastActivityAt: 40
        )
        let left = snapshot(
            groupIdHex: "left",
            name: nil,
            members: [me, alice],
            isSelfMember: false,
            lastActivityAt: 50
        )
        let wrongPeer = snapshot(
            groupIdHex: "wrong-peer",
            name: nil,
            members: [me, bob],
            lastActivityAt: 60
        )

        let choices = ConversationChoiceProjection.choices(
            in: [larger, left, wrongPeer, namedGroup],
            targetAccountIdHex: alice,
            myAccountIdHex: me
        )

        #expect(choices.map(\.groupIdHex) == ["named-group"])
    }

    @Test func matchingIsCaseInsensitiveAndTieOrderingIsStable() {
        let second = snapshot(
            groupIdHex: "b",
            name: nil,
            members: [me.uppercased(), alice],
            lastActivityAt: 10
        )
        let first = snapshot(
            groupIdHex: "a",
            name: nil,
            members: [alice.uppercased(), me],
            lastActivityAt: 10
        )

        let choices = ConversationChoiceProjection.choices(
            in: [second, first],
            targetAccountIdHex: alice,
            myAccountIdHex: me
        )

        #expect(choices.map(\.groupIdHex) == ["a", "b"])
    }

    /// An invitation's picture stays unloaded until the user accepts it, also
    /// when they had asked for held pictures.
    @Test func onlyAnAcceptedChatOffersItsPicture() throws {
        let groupImage = ChatListAvatarFfi(
            imageHashHex: hex("dd"), imageKeyHex: hex("11"), imageNonceHex: String(repeating: "22", count: 12),
            imageUploadKeyHex: hex("33"), mediaType: "image/jpeg")
        func choice(pending: Bool, _ picture: SelectedAvatarFfi) throws -> ConversationChoice {
            let row = chatListRow(
                groupIdHex: "chat", pendingConfirmation: pending, title: "Alice", conversationKind: .direct)
            return try #require(ConversationChoiceProjection.choices(
                in: [RecipientGroupSnapshot(
                    presentedRow(row, avatar: picture, avatarAsset: storedAvatarAsset("alice")),
                    memberIdsHex: [me, alice])],
                targetAccountIdHex: alice,
                myAccountIdHex: me
            ).first)
        }

        for picture in [
            SelectedAvatarFfi.remoteImage(url: "https://cdn.example/avatar.png", cacheKey: "key"),
            .encryptedGroupImage(image: groupImage, cacheKey: "key"),
        ] {
            let accepted = try choice(pending: false, picture).avatar
            #expect(accepted.asset == storedAvatarAsset("alice"))
            #expect(accepted.remoteURL != nil || accepted.imageHashHex != nil)

            let invitation = try choice(pending: true, picture)
            #expect(invitation.pendingConfirmation)
            #expect(invitation.avatar.asset == nil)
            #expect(invitation.avatar.remoteURL == nil && invitation.avatar.imageHashHex == nil)
        }
    }

    /// MDK names the other person of a two-person group even when the picture is
    /// the group's. Asking for that person's picture must not load the group's.
    @Test func onlyAPersonsOwnPictureBelongsToThem() {
        func owner(_ source: PresentationSourceFfi) -> String? {
            let picture = SelectedAvatarFfi.remoteImage(url: "https://cdn.example/avatar.png", cacheKey: "key")
            var prepared = presentedRow(chatListRow(groupIdHex: "chat", title: "Us two"), avatar: picture, peerId: alice)
            prepared.presentation.avatarSource = source
            return ChatAvatar(prepared).ownerAccountIdHex
        }

        #expect(owner(.peerProfile) == alice)
        #expect(owner(.group) == nil)
    }

    @Test func startNewConversationCreatesEvenWhenExistingChoicesArePresent() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account"
        var createdMemberRef: String?
        let model = NewChatFlowViewModel(starter: directChatStarter(create: { _, memberRef in
            createdMemberRef = memberRef
            return "new-conversation"
        }))
        model.conversationChooser = chooser()
        var openedGroupIdHex: String?

        await model.startNewConversation(using: appState) {
            openedGroupIdHex = $0
        }

        #expect(createdMemberRef == alice)
        #expect(openedGroupIdHex == "new-conversation")
        #expect(model.conversationChooser == nil)
    }

    @Test func openingAChoiceNeverCreatesAnotherGroup() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account"
        let model = NewChatFlowViewModel(starter: directChatStarter(create: { _, _ in
            Issue.record("opening an existing choice must not create")
            throw TestFailure.unexpectedCreate
        }))
        let chooser = chooser()
        model.conversationChooser = chooser
        var openedGroupIdHex: String?

        await model.openConversation(
            chooser.choices[0],
            using: appState
        ) {
            openedGroupIdHex = $0
        }

        #expect(openedGroupIdHex == "existing")
        #expect(model.conversationChooser == nil)
    }

    @Test func retryAfterStartNewFailureRetriesTheExactCreateIntent() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account"
        var createCount = 0
        let marmot = NewChatFlowMarmotDouble()
        let model = newChatFlow(starter: directChatStarter(create: { _, _ in
            createCount += 1
            if createCount == 1 {
                throw TestFailure.createFailed
            }
            return "new-after-retry"
        }), marmot: marmot)
        model.conversationChooser = chooser()
        var lookupCount = 0
        marmot.existingDirectChat = { _, _ in
            lookupCount += 1
            return "existing"
        }
        var openedGroupIdHex: String?

        await model.startNewConversation(using: appState) { _ in }
        #expect(model.startPrompt != nil)

        await model.retryStart(using: appState) {
            openedGroupIdHex = $0
        }

        #expect(lookupCount == 0)
        #expect(createCount == 2)
        #expect(openedGroupIdHex == "new-after-retry")
    }

    @Test func profileRetryAfterStartNewFailureRetriesTheSeparateCreate() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account"
        var createCount = 0
        let model = ProfileViewModel(starter: directChatStarter(create: { _, _ in
            createCount += 1
            if createCount == 1 {
                throw TestFailure.createFailed
            }
            return "new-after-retry"
        }))
        model.conversationChooser = chooser()
        var openedGroupIdHex: String?

        await model.startNewConversation(using: appState) { _ in }
        #expect(model.startPrompt?.startsSeparateChat == true)

        await model.retryStart(using: appState) {
            openedGroupIdHex = $0
        }

        // The default startDirect spy records an issue if the canonical route runs.
        #expect(createCount == 2)
        #expect(openedGroupIdHex == "new-after-retry")
    }

    private func snapshot(
        groupIdHex: String,
        name: String?,
        members: [String],
        isArchived: Bool = false,
        isSelfMember: Bool = true,
        conversationKind: ChatConversationKindFfi = .direct,
        lastActivityAt: UInt64
    ) -> RecipientGroupSnapshot {
        RecipientGroupSnapshot(
            groupIdHex: groupIdHex,
            sanitizedName: name,
            title: name ?? "Alice",
            isArchived: isArchived,
            isSelfMember: isSelfMember,
            conversationKind: conversationKind,
            lastActivityAt: lastActivityAt,
            memberIdsHex: members,
            lastSenderIdHex: nil,
            welcomerIdHex: nil
        )
    }

    private func chooser() -> ConversationChooserPresentation {
        ConversationChooserPresentation(
            targetAccountIdHex: alice,
            memberRef: alice,
            recipientName: "Alice",
            choices: [
                ConversationChoice(
                    groupIdHex: "existing",
                    name: nil,
                    avatar: ChatAvatar(groupIdHex: "existing", seed: alice),
                    isArchived: false,
                    lastActivityAt: 10
                )
            ]
        )
    }

    private enum TestFailure: Error {
        case unexpectedCreate
        case createFailed
    }
}
