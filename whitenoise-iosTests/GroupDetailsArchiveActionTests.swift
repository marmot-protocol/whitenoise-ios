import Foundation
import Synchronization
import Testing
import UserNotifications
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct GroupDetailsArchiveActionTests {

    /// #446 — the Archive/Unarchive row already disables itself from
    /// `membershipActionInFlight`; `setArchived` must take that gate before the
    /// awaited publish so a fast double-tap cannot start a second archive publish.
    @Test func setArchivedRejectsConcurrentPublishUntilFirstCompletes() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        let publisher = GroupArchivePublishProbe()
        var changedRecords: [AppGroupRecordFfi] = []

        model.conversation = conversation
        model.onGroupChanged = { changedRecords.append($0) }
        marmot.setGroupArchived = { accountRef, groupIdHex, archived in
            try await publisher.publish(accountRef: accountRef, groupIdHex: groupIdHex, archived: archived)
        }

        let first = Task { @MainActor in
            await model.setArchived(true, using: appState)
        }
        await publisher.waitUntilStarted()

        #expect(model.membershipActionInFlight)

        let second = Task { @MainActor in
            await model.setArchived(true, using: appState)
        }
        await second.value

        #expect(publisher.requests == [
            GroupArchivePublishProbe.Request(
                accountRef: "account-1",
                groupIdHex: groupIdHex,
                archived: true
            ),
        ])
        #expect(changedRecords.isEmpty)

        publisher.completeFirst(with: archiveTestGroup(groupIdHex: groupIdHex, archived: true))
        await first.value

        #expect(!model.membershipActionInFlight)
        #expect(conversation.group.archived)
        #expect(changedRecords.map(\.archived) == [true])
    }

    /// Archiving runs while `membershipActionInFlight` is true; refreshing
    /// visible debug state during/after that edit must not blank cached
    /// `mlsState` (which drives the chat encryption status section).
    @Test func setArchivedPreservesMlsStateAcrossInFlightMutation() async {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        let cachedMlsState = AppGroupMlsStateFfi(
            groupIdHex: groupIdHex,
            protocolProfile: .current,
            lifecycleState: .stable,
            epoch: 3,
            memberCount: 2,
            unrecoverable: false,
            requiredAppComponents: [0x8010, 0x8011],
            disbandingEnabled: false,
            disbanding: false,
            hasDisbandingBlockers: false,
            ownAccountBlocksDisbanding: false,
            disbandingBlockers: [],
            disbandRequest: nil,
            convergenceParked: false,
            encryptionStatus: .postQuantum
        )
        model.conversation = conversation
        model.mlsState = cachedMlsState
        marmot.setGroupArchived = { _, _, archived in
            archiveTestGroup(groupIdHex: groupIdHex, archived: archived)
        }

        await model.setArchived(true, using: appState)

        #expect(model.mlsState == cachedMlsState)
        #expect(!model.membershipActionInFlight)
    }

    @Test(.marmotRuntimeConcurrencyLimit) func refreshVisibleDebugStateKeepsCachedMlsStateOnReadErrorAndAppliesWhenAllowedInFlight() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "cd", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let model = groupDetailsModel(marmot: GroupDetailsMarmotDouble())
            let cachedMlsState = AppGroupMlsStateFfi(
                groupIdHex: groupIdHex,
                protocolProfile: .current,
                lifecycleState: .stable,
                epoch: 5,
                memberCount: 2,
                unrecoverable: false,
                requiredAppComponents: [0x8010],
                disbandingEnabled: false,
                disbanding: false,
                hasDisbandingBlockers: false,
                ownAccountBlocksDisbanding: false,
                disbandingBlockers: [],
                disbandRequest: nil,
                convergenceParked: false,
                encryptionStatus: .postQuantum
            )
            model.conversation = conversation
            model.mlsState = cachedMlsState
            model.membershipActionInFlight = true

            // A live client whose groupMlsState call fails (missing account/group)
            // must preserve cached mlsState for the same group rather than blanking it.
            await model.refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            #expect(model.mlsState == cachedMlsState)

            // Switching to a different group clears stale mlsState on read error.
            let otherGroupIdHex = String(repeating: "ef", count: 32)
            model.conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: otherGroupIdHex, archived: false)
            )
            await model.refreshVisibleDebugState(using: appState, allowDuringInFlightMutation: true)
            #expect(model.mlsState == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func profileUpdateRejectsConcurrentPublishUntilFirstCompletes() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let publisher = GroupProfilePublishProbe()

            model.conversation = conversation
            model.renameDraft = "Renamed group"
            model.descriptionDraft = "A shared description"
            marmot.updateGroupProfile = { accountRef, groupIdHex, name, description in
                try await publisher.publish(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    name: name,
                    description: description
                )
            }

            let first = Task { @MainActor in
                await model.updateProfile(using: appState)
            }
            await publisher.waitUntilStarted()

            #expect(model.membershipActionInFlight)

            let second = Task { @MainActor in
                await model.updateProfile(using: appState)
            }
            _ = await second.value

            #expect(publisher.requests == [
                GroupProfilePublishProbe.Request(
                    accountRef: "account-1",
                    groupIdHex: groupIdHex,
                    name: "Renamed group",
                    description: "A shared description"
                ),
            ])

            publisher.completeFirst()
            _ = await first.value

            #expect(!model.membershipActionInFlight)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func updateGroupImageRejectsConcurrentPublishUntilFirstCompletes() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let publisher = GroupAvatarPublishProbe()
            var progressPhases: [GroupImageProgressPhase?] = []
            let draft = GroupImageUploadDraft(
                data: Data([1, 2, 3]),
                mediaType: "image/jpeg",
                sourceURL: nil,
                dim: nil,
                thumbhash: nil
            )

            model.conversation = conversation
            marmot.updateGroupImage = { accountRef, groupIdHex, data, mediaType in
                try await publisher.publish(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    data: data,
                    mediaType: mediaType
                )
            }

            let first = Task { @MainActor in
                try await model.updateGroupImage(
                    draft: draft,
                    using: appState,
                    onProgress: { progressPhases.append($0) }
                )
            }
            await publisher.waitUntilStarted()

            #expect(model.membershipActionInFlight)
            #expect(progressPhases == [.updating])
            #expect(appState.activeToast == nil)

            let second = Task { @MainActor in
                try await model.updateGroupImage(draft: draft, using: appState)
            }
            await #expect(throws: GroupDetailsActionError.operationInFlight) {
                try await second.value
            }

            #expect(publisher.requests == [
                GroupAvatarPublishProbe.Request(
                    accountRef: "account-1",
                    groupIdHex: groupIdHex,
                    data: draft.data,
                    mediaType: draft.mediaType
                ),
            ])

            publisher.completeFirst()
            try await first.value

            #expect(!model.membershipActionInFlight)
            #expect(progressPhases == [.updating, .finishing, nil])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func encryptedImageUploadClearsLegacyURLOnlyAfterUploadSucceeds() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(
                    groupIdHex: groupIdHex,
                    archived: false,
                    avatarUrl: "https://legacy.example/group.jpg"
                )
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let draft = GroupImageUploadDraft(
                data: Data([7, 8, 9]),
                mediaType: "image/jpeg",
                sourceURL: nil,
                dim: nil,
                thumbhash: nil
            )
            var operations: [String] = []
            model.conversation = conversation
            marmot.updateGroupImage = { _, _, _, _ in
                operations.append("upload")
                return SendSummaryFfi(published: 1, messageIds: ["upload"])
            }
            marmot.updateGroupAvatarUrl = { _, _, url in
                #expect(url == nil)
                operations.append("clear-url")
                return SendSummaryFfi(published: 1, messageIds: ["clear"])
            }

            try await model.updateGroupImage(draft: draft, using: appState)

            #expect(operations == ["upload", "clear-url"])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func legacyURLClearRetryDoesNotUploadEncryptedImageAgain() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(
                    groupIdHex: groupIdHex,
                    archived: false,
                    avatarUrl: "https://legacy.example/group.jpg"
                )
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let draft = GroupImageUploadDraft(
                data: Data([1]),
                mediaType: "image/jpeg",
                sourceURL: nil,
                dim: nil,
                thumbhash: nil
            )
            var uploadCount = 0
            var clearCount = 0
            model.conversation = conversation
            marmot.updateGroupImage = { _, _, _, _ in
                uploadCount += 1
                return SendSummaryFfi(published: 1, messageIds: ["upload"])
            }
            marmot.updateGroupAvatarUrl = { _, _, _ in
                clearCount += 1
                if clearCount == 1 {
                    throw GroupImageTestError.clearFailed
                }
                return SendSummaryFfi(published: 1, messageIds: ["clear"])
            }

            await #expect(throws: GroupImageTestError.self) {
                try await model.updateGroupImage(draft: draft, using: appState)
            }
            try await model.updateGroupImage(draft: draft, using: appState)

            #expect(uploadCount == 1)
            #expect(clearCount == 2)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func clearingDescriptionPublishesTheExplicitEmptyStringSentinel() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(
                    groupIdHex: groupIdHex,
                    archived: false,
                    description: "Existing description"
                )
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var requests: [(accountRef: String, groupIdHex: String, description: String)] = []

            model.conversation = conversation
            model.renameDraft = conversation.group.name
            model.descriptionDraft = " \n\t "
            marmot.updateGroupProfile = { accountRef, groupIdHex, _, description in
                requests.append((accountRef, groupIdHex, description))
                return SendSummaryFfi(published: 1, messageIds: ["description-update"])
            }

            let succeeded = await model.updateProfile(using: appState)

            #expect(succeeded)
            #expect(requests.count == 1)
            #expect(requests.first?.accountRef == "account-1")
            #expect(requests.first?.groupIdHex == groupIdHex)
            #expect(requests.first?.description == "")
            #expect(!model.membershipActionInFlight)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func groupInfoSavePublishesTextThenImageAndClearsTheImageEdit() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let draft = GroupImageUploadDraft(
                data: Data([4, 5, 6]),
                mediaType: "image/jpeg",
                sourceURL: nil,
                dim: nil,
                thumbhash: nil
            )
            var operations: [String] = []

            model.conversation = conversation
            model.prepareProfileDrafts()
            model.renameDraft = "Renamed group"
            model.imageEdit = .replaced(draft)
            marmot.updateGroupProfile = { _, _, name, _ in
                operations.append("profile:\(name)")
                return SendSummaryFfi(published: 1, messageIds: ["profile"])
            }
            marmot.updateGroupImage = { _, _, data, _ in
                operations.append("image:\(data.count)")
                return SendSummaryFfi(published: 1, messageIds: ["image"])
            }

            #expect(model.canSaveGroupInfo)
            let succeeded = await model.saveGroupInfo(using: appState)

            #expect(succeeded)
            #expect(operations == ["profile:Renamed group", "image:3"])
            #expect(model.imageEdit == .unchanged)
            #expect(!model.membershipActionInFlight)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func groupInfoSaveKeepsTheImageEditWhenTheTextPublishFails() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(
                    groupIdHex: groupIdHex,
                    archived: false,
                    description: "Existing description",
                    imageHashHex: String(repeating: "ef", count: 32)
                )
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var imageRequests = 0

            model.conversation = conversation
            model.prepareProfileDrafts()
            model.descriptionDraft = "Changed"
            model.imageEdit = .removed
            marmot.updateGroupProfile = { _, _, _, _ in
                throw GroupDetailsActionError.noActiveAccount
            }
            marmot.clearGroupImage = { _, _ in
                imageRequests += 1
                return SendSummaryFfi(published: 1, messageIds: ["clear"])
            }

            let succeeded = await model.saveGroupInfo(using: appState)

            #expect(!succeeded)
            #expect(imageRequests == 0)
            #expect(model.imageEdit == .removed)
            #expect(model.actionError != nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func groupInfoSaveSaysTheTextWasSavedWhenOnlyTheImageFails() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(
                    groupIdHex: String(repeating: "ab", count: 32),
                    archived: false,
                    avatarUrl: "https://example.com/group.jpg"
                )
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var avatarUrlRequests = 0

            model.conversation = conversation
            model.prepareProfileDrafts()
            model.renameDraft = "Renamed group"
            model.imageEdit = .removed
            marmot.updateGroupProfile = { _, _, _, _ in
                SendSummaryFfi(published: 1, messageIds: ["profile"])
            }
            marmot.updateGroupAvatarUrl = { _, _, _ in
                avatarUrlRequests += 1
                throw GroupDetailsActionError.noActiveAccount
            }

            let succeeded = await model.saveGroupInfo(using: appState)

            #expect(!succeeded)
            #expect(avatarUrlRequests == 1)
            #expect(model.imageEdit == .removed)
            #expect(model.actionError?.hasPrefix("Name and description saved.") == true)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func groupInfoSaveSetsAnUnnamedGroupImageWithoutPublishingText() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: String(repeating: "ab", count: 32), archived: false, name: "")
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var operations: [String] = []

            model.conversation = conversation
            model.prepareProfileDrafts()
            model.imageEdit = .replaced(GroupImageUploadDraft(
                data: Data([7, 8]),
                mediaType: "image/jpeg",
                sourceURL: nil,
                dim: nil,
                thumbhash: nil
            ))
            marmot.updateGroupProfile = { _, _, name, _ in
                operations.append("profile:\(name)")
                return SendSummaryFfi(published: 1, messageIds: ["profile"])
            }
            marmot.updateGroupImage = { _, _, data, _ in
                operations.append("image:\(data.count)")
                return SendSummaryFfi(published: 1, messageIds: ["image"])
            }

            #expect(model.canSaveGroupInfo)
            let succeeded = await model.saveGroupInfo(using: appState)

            #expect(succeeded)
            #expect(operations == ["image:2"])
        }
    }

    @Test func groupInfoTextEditsOnAnUnnamedGroupStillNeedAName() async throws {
        let appState = AppState.test()
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: String(repeating: "ab", count: 32), archived: false, name: "")
        )
        let model = GroupDetailsViewModel()
        model.conversation = conversation
        model.prepareProfileDrafts()

        model.descriptionDraft = "About us"
        #expect(!model.canSaveGroupInfo)

        model.renameDraft = "Named now"
        #expect(model.canSaveGroupInfo)
    }

    @Test func groupInfoCanSaveOnlyAValidChangedDraft() async throws {
        let appState = AppState.test()
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: String(repeating: "ab", count: 32), archived: false)
        )
        let model = GroupDetailsViewModel()
        model.conversation = conversation
        model.prepareProfileDrafts()

        #expect(!model.canSaveGroupInfo)

        model.imageEdit = .removed
        #expect(model.canSaveGroupInfo)

        model.renameDraft = "   "
        #expect(!model.canSaveGroupInfo)
    }

    @Test(.marmotRuntimeConcurrencyLimit) func sharedMediaProjectionLoadsOnceUnlessExplicitlyRefreshed() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var requestCount = 0

            model.conversation = conversation
            marmot.sharedMedia = { _, _ in
                requestCount += 1
                return []
            }

            await model.loadSharedMedia(using: appState)
            await model.loadSharedMedia(using: appState)
            #expect(requestCount == 1)

            await model.loadSharedMedia(using: appState, force: true)
            #expect(requestCount == 2)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func sharedMediaLoadTracksPaginationLinkCountAndFailureState() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            model.conversation = conversation

            enum StubError: Error { case failed }

            #expect(!model.didLoadSharedMedia)

            // A failed initial load must not mark shared media as loaded (and thus never hides the section).
            marmot.sharedMediaPreview = { _, _ in throw StubError.failed }
            await model.loadSharedMedia(using: appState)
            #expect(!model.didLoadSharedMedia)
            #expect(model.sharedMediaError != nil)

            // Partial attachment history or truncated link scan preserves metadata cleanly.
            marmot.sharedMediaPreview = { _, _ in
                GroupSharedMediaPreview(
                    items: [],
                    version: nil,
                    hasMoreAttachments: true,
                    authoritativeLinkCount: nil
                )
            }
            await model.loadSharedMedia(using: appState, force: true)
            #expect(model.didLoadSharedMedia)
            #expect(model.sharedMediaError == nil)
            #expect(model.sharedMediaHasMoreAttachments)
            #expect(model.sharedMediaAuthoritativeLinkCount == nil)

            // Complete empty preview yields authoritative empty state.
            marmot.sharedMediaPreview = { _, _ in
                GroupSharedMediaPreview(
                    items: [],
                    version: nil,
                    hasMoreAttachments: false,
                    authoritativeLinkCount: 0
                )
            }
            await model.loadSharedMedia(using: appState, force: true)
            #expect(model.didLoadSharedMedia)
            #expect(!model.sharedMediaHasMoreAttachments)
            #expect(model.sharedMediaAuthoritativeLinkCount == 0)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func linkSummaryInvalidatesOnNewLinksDeletionExpirationAndDiscardsStaleResults() async throws {
        try await withTestClient { client in
            try await withTestClient { replacementClient in
                let appState = AppState.test(
                    client: client,
                    runtimeClientFactory: { _, _, _, _ in replacementClient },
                    runtimeStarter: { _ in },
                    runtimeCloser: { _ in }
                )
                // Onboarding keeps runtime lifecycle transitions deterministic without launching chat maintenance.
                appState.setPhase(.onboarding)
                appState.activeAccountRef = "account-1"
                let groupIdHex = String(repeating: "ab", count: 32)
                let conversation = ConversationViewModel(
                    appState: appState,
                    group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
                )
                let marmot = GroupDetailsMarmotDouble()
                let model = groupDetailsModel(marmot: marmot)
                model.conversation = conversation

                // Start with an empty attachment-free group (hidden section).
                @MainActor
                final class LinkScanProbe {
                    var nextCount: Int? = 0
                    var scanCount = 0
                }
                let probe = LinkScanProbe()
                marmot.sharedMediaPreview = { _, _ in
                    probe.scanCount += 1
                    return GroupSharedMediaPreview(
                        items: [],
                        version: nil,
                        hasMoreAttachments: false,
                        authoritativeLinkCount: probe.nextCount
                    )
                }
                await model.loadSharedMedia(using: appState)
                #expect(probe.scanCount == 1)
                #expect(GroupSharedMediaPresentation.sectionContent(
                    items: model.sharedMediaItems,
                    hasMoreAttachments: model.sharedMediaHasMoreAttachments,
                    authoritativeLinkCount: model.sharedMediaAuthoritativeLinkCount
                ) == .hidden)

                // Receiving the first text-only link reveals Shared Media with 1 link.
                probe.nextCount = 1
                let firstLink = timelineRecord(
                    messageIdHex: "m-1", groupIdHex: groupIdHex, plaintext: "https://one.example", timelineAt: 10
                )
                let firstUpdate = RuntimeProjectionUpdateFfi(
                    accountIdHex: String(repeating: "aa", count: 32),
                    accountLabel: "account-1",
                    update: TimelineProjectionUpdateFfi(
                        groupIdHex: groupIdHex,
                        messages: [],
                        changes: [.upsert(trigger: .newMessage, message: firstLink)],
                        chatListRow: nil,
                        chatListTrigger: .newLastMessage
                    )
                )
                model.observeProjectionUpdate(firstUpdate, using: appState)
                try await eventually { model.sharedMediaAuthoritativeLinkCount == 1 }
                #expect(probe.scanCount == 2)
                #expect(GroupSharedMediaPresentation.sectionContent(
                    items: model.sharedMediaItems,
                    hasMoreAttachments: model.sharedMediaHasMoreAttachments,
                    authoritativeLinkCount: model.sharedMediaAuthoritativeLinkCount
                ) == .fallback(.links(count: 1)))

                // Additional link updates the displayed count to 2.
                probe.nextCount = 2
                let secondLink = timelineRecord(
                    messageIdHex: "m-2", groupIdHex: groupIdHex, plaintext: "https://two.example", timelineAt: 20
                )
                let secondUpdate = RuntimeProjectionUpdateFfi(
                    accountIdHex: String(repeating: "aa", count: 32),
                    accountLabel: "account-1",
                    update: TimelineProjectionUpdateFfi(
                        groupIdHex: groupIdHex,
                        messages: [],
                        changes: [.upsert(trigger: .newMessage, message: secondLink)],
                        chatListRow: nil,
                        chatListTrigger: .newLastMessage
                    )
                )
                model.observeProjectionUpdate(secondUpdate, using: appState)
                try await eventually { model.sharedMediaAuthoritativeLinkCount == 2 }
                #expect(probe.scanCount == 3)

                // Deletion updates the count down to 1.
                probe.nextCount = 1
                let deletedUpdate = RuntimeProjectionUpdateFfi(
                    accountIdHex: String(repeating: "aa", count: 32),
                    accountLabel: "account-1",
                    update: TimelineProjectionUpdateFfi(
                        groupIdHex: groupIdHex,
                        messages: [],
                        changes: [.upsert(trigger: .messageDeleted, message: timelineRecord(
                            messageIdHex: "m-2", groupIdHex: groupIdHex, plaintext: "", timelineAt: 20, deleted: true
                        ))],
                        chatListRow: nil,
                        chatListTrigger: .lastMessageDeleted
                    )
                )
                model.observeProjectionUpdate(deletedUpdate, using: appState)
                try await eventually { model.sharedMediaAuthoritativeLinkCount == 1 }

                // Expiration sweep hides the section again when 0 links remain.
                probe.nextCount = 0
                model.invalidateLinkSummary(using: appState)
                try await eventually { model.sharedMediaAuthoritativeLinkCount == 0 }
                #expect(GroupSharedMediaPresentation.sectionContent(
                    items: model.sharedMediaItems,
                    hasMoreAttachments: model.sharedMediaHasMoreAttachments,
                    authoritativeLinkCount: model.sharedMediaAuthoritativeLinkCount
                ) == .hidden)

                // Truncated/incomplete scan yields nil -> generic fallback (never hidden or partial count).
                probe.nextCount = nil
                model.invalidateLinkSummary(using: appState)
                try await eventually { model.sharedMediaAuthoritativeLinkCount == nil }
                #expect(GroupSharedMediaPresentation.sectionContent(
                    items: model.sharedMediaItems,
                    hasMoreAttachments: model.sharedMediaHasMoreAttachments,
                    authoritativeLinkCount: model.sharedMediaAuthoritativeLinkCount
                ) == .fallback(.generic))

                // Account switch while a reload is in flight discards the stale result.
                probe.nextCount = 1
                await model.loadSharedMedia(using: appState, force: true)
                #expect(model.sharedMediaAuthoritativeLinkCount == 1)

                let startedSwitch = TestLatch()
                let releaseSwitch = TestLatch()
                marmot.sharedMediaPreview = { _, _ in
                    startedSwitch.signal()
                    try await releaseSwitch.wait()
                    return GroupSharedMediaPreview(
                        items: [], version: nil, hasMoreAttachments: false, authoritativeLinkCount: 99
                    )
                }
                let staleAccountTask = Task { await model.loadSharedMedia(using: appState, force: true) }
                try await startedSwitch.wait()
                appState.activeAccountRef = "account-2"
                releaseSwitch.signal()
                await staleAccountTask.value
                #expect(model.sharedMediaAuthoritativeLinkCount == 1)

                // Runtime replacement while a reload is in flight also discards the stale result.
                appState.activeAccountRef = "account-1"
                let startedRuntime = TestLatch()
                let releaseRuntime = TestLatch()
                marmot.sharedMediaPreview = { _, _ in
                    startedRuntime.signal()
                    try await releaseRuntime.wait()
                    return GroupSharedMediaPreview(
                        items: [], version: nil, hasMoreAttachments: false, authoritativeLinkCount: 88
                    )
                }
                let staleRuntimeTask = Task { await model.loadSharedMedia(using: appState, force: true) }
                try await startedRuntime.wait()
                await appState.runtimeLifecycle.startRuntimeSuspension().value
                await appState.runtimeLifecycle.startForegroundActivation().value
                #expect(appState.client === replacementClient)
                appState.activeAccountRef = "account-1"
                releaseRuntime.signal()
                await staleRuntimeTask.value
                #expect(model.sharedMediaAuthoritativeLinkCount == 1)
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func leaveMarksConversationInactiveAndNotifiesParent() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var changedRecords: [AppGroupRecordFfi] = []
            var leftGroupIds: [String] = []
            var dismissed = false
            var leaveRequests: [(String, String)] = []

            model.conversation = conversation
            model.onGroupChanged = { changedRecords.append($0) }
            model.onGroupLeft = { leftGroupIds.append($0) }
            marmot.leaveGroup = { accountRef, groupIdHex in
                leaveRequests.append((accountRef, groupIdHex))
                return SendSummaryFfi(published: 1, messageIds: ["leave-message"])
            }

            await model.leave(using: appState, dismiss: { dismissed = true })

            #expect(leaveRequests.count == 1)
            #expect(leaveRequests.first?.0 == "account-1")
            #expect(leaveRequests.first?.1 == groupIdHex)
            #expect(conversation.group.selfMembership == .left)
            #expect(conversation.group.leaveRequestPending)
            #expect(changedRecords.map(\.selfMembership) == [.left])
            #expect(changedRecords.map(\.leaveRequestPending) == [true])
            #expect(leftGroupIds == [groupIdHex])
            #expect(dismissed)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func endGroupRecordsDurableIntentAndDisablesMessagingImmediately() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = try await conversationWithManagementState(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false),
                managementState: disbandManagementState(disbandingEnabled: true, canDisband: true)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var disbandRequests: [(String, String)] = []
            var changedRecords: [AppGroupRecordFfi] = []

            model.conversation = conversation
            model.onGroupChanged = { changedRecords.append($0) }
            marmot.disbandGroup = { accountRef, groupIdHex in
                disbandRequests.append((accountRef, groupIdHex))
                return .pending(requestedAtMs: 1_000)
            }

            await model.endGroup(using: appState)

            #expect(disbandRequests.count == 1)
            #expect(disbandRequests.first?.0 == "account-1")
            #expect(disbandRequests.first?.1 == groupIdHex)
            #expect(conversation.group.disbanding)
            #expect(conversation.group.disbandRequest == .pending(requestedAtMs: 1_000))
            #expect(
                conversation.inactiveGroupMessage
                    == GroupManagementPresentation.disbandingComposerMessage
            )
            #expect(changedRecords.map(\.disbanding) == [true])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func endGroupEnablesLifecycleAndDisbandsFromOneConfirmation() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let group = archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            let conversation = try await conversationWithManagementState(
                appState: appState,
                group: group,
                managementState: disbandManagementState(canEnableDisbanding: true)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var enableCount = 0
            var disbandCount = 0

            model.conversation = conversation
            marmot.enableGroupDisbanding = { accountRef, enabledGroupIdHex in
                #expect(accountRef == "account-1" && enabledGroupIdHex == groupIdHex)
                enableCount += 1
                return GroupMutationResultFfi(
                    summary: SendSummaryFfi(published: 1, messageIds: ["enable"]),
                    details: GroupDetailsFfi(group: group, members: []),
                    managementState: disbandManagementState(
                        disbandingEnabled: true,
                        canDisband: true
                    )
                )
            }
            marmot.disbandGroup = { _, _ in
                disbandCount += 1
                return .pending(requestedAtMs: 2_000)
            }

            await model.endGroup(using: appState)

            #expect(enableCount == 1)
            #expect(disbandCount == 1)
            #expect(conversation.group.disbanding)
            #expect(conversation.group.disbandRequest == .pending(requestedAtMs: 2_000))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func alreadyRequestedLeaveIsPresentedAsDurableProgress() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-1"
            let groupIdHex = String(repeating: "ab", count: 32)
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            var changedRecords: [AppGroupRecordFfi] = []
            var leftGroupIds: [String] = []
            var dismissed = false

            model.conversation = conversation
            model.onGroupChanged = { changedRecords.append($0) }
            model.onGroupLeft = { leftGroupIds.append($0) }
            marmot.leaveGroup = { _, _ in
                throw MarmotKitError.LeaveAlreadyRequested(groupIdHex: groupIdHex)
            }

            await model.leave(using: appState, dismiss: { dismissed = true })

            #expect(conversation.group.selfMembership == .member)
            #expect(conversation.group.leaveRequestPending)
            #expect(changedRecords.map(\.leaveRequestPending) == [true])
            #expect(leftGroupIds == [groupIdHex])
            #expect(dismissed)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func developerResetAllowsAnActiveGroupAndRemovesItOnlyAfterSuccess() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.setPhase(.ready)
            appState.isAppSceneActive = true
            appState.activeAccountRef = "account-1"
            let previousMode = appState.developerMode
            appState.developerMode = true
            defer { appState.developerMode = previousMode }
            let conversation = ConversationViewModel(appState: appState, group: archiveTestGroup(groupIdHex: "group", archived: false))
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            model.conversation = conversation
            var deleted: [String] = []
            var calls = 0
            var operations: [String] = []
            model.onGroupDeleted = { deleted.append($0) }
            marmot.clearResetMedia = {
                operations.append("clear media")
                return true
            }
            marmot.forgetGroupLocal = { account, group in
                #expect(account == "account-1" && group == "group")
                #expect(conversation.isLocallyReset)
                operations.append("forget")
                calls += 1
                return false // Already awaiting a fresh invitation is also a successful local reset.
            }
            await model.resetLocal(using: appState, dismiss: {})
            #expect(calls == 1)
            #expect(deleted == ["group"])
            #expect(operations == ["forget", "clear media"])
            #expect(conversation.isLocallyReset)
            #expect(!model.membershipActionInFlight)
            await model.resetLocal(using: appState, dismiss: {})
            #expect(calls == 1)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func resetFailureKeepsTheGroupAndDeveloperModeIsRequired() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.setPhase(.ready)
            appState.isAppSceneActive = true
            appState.activeAccountRef = "account-1"
            let previousMode = appState.developerMode
            defer { appState.developerMode = previousMode }
            let conversation = ConversationViewModel(appState: appState, group: archiveTestGroup(groupIdHex: "group", archived: false))
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            model.conversation = conversation
            var calls = 0
            model.onGroupDeleted = { _ in Issue.record("Failed reset must not remove the group") }
            marmot.forgetGroupLocal = { _, _ in
                calls += 1
                throw MarmotKitError.Runtime(details: "reset failed")
            }
            appState.developerMode = false
            await model.resetLocal(using: appState, dismiss: {})
            #expect(calls == 0)
            appState.developerMode = true
            await model.resetLocal(using: appState, dismiss: {})
            #expect(calls == 1)
            #expect(model.actionError == "Reset failed")
            #expect(!conversation.isLocallyReset)
            #expect(!model.membershipActionInFlight)
            appState.isAppSceneActive = false
            await conversation.start()
        }
    }

    @Test func deleteLocalIsGatedUntilMembershipIsInactive() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: groupIdHex, archived: false)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        var deleteRequests: [(String, String)] = []

        model.conversation = conversation
        marmot.deleteGroupLocal = { accountRef, groupIdHex in
            deleteRequests.append((accountRef, groupIdHex))
            return true
        }

        await model.deleteLocal(using: appState, dismiss: {})

        #expect(deleteRequests.isEmpty)
        #expect(model.actionError == L10n.string("Leave this group before deleting the local copy."))
    }

    @Test func deleteLocalRemovesInactiveGroupFromParent() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: groupIdHex, archived: false, selfMembership: .left)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        var deleteRequests: [(String, String)] = []
        var deletedGroupIds: [String] = []
        var dismissed = false

        model.conversation = conversation
        model.onGroupDeleted = { deletedGroupIds.append($0) }
        marmot.deleteGroupLocal = { accountRef, groupIdHex in
            deleteRequests.append((accountRef, groupIdHex))
            return true
        }

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(deleteRequests.count == 1)
        #expect(deleteRequests.first?.0 == "account-1")
        #expect(deleteRequests.first?.1 == groupIdHex)
        #expect(deletedGroupIds == [groupIdHex])
        #expect(dismissed)
    }

    @Test func deleteLocalClearsNotificationsForDeletedChatOnly() async throws {
        let deletedGroup = String(repeating: "ab", count: 32)
        let siblingGroup = String(repeating: "cd", count: 32)
        let profileA = AccountSummaryFfi(
            label: "account-1",
            accountIdHex: String(repeating: "11", count: 32),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let profileB = AccountSummaryFfi(
            label: "account-2",
            accountIdHex: String(repeating: "22", count: 32),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let pendingSeed: [DeliveredNotificationDescriptor] = [
            DeliveredNotificationDescriptor(
                identifier: "pending-msg-a",
                route: LocalNotificationRoute(
                    accountRef: profileA.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "pending-msg-a",
                    messageIdHex: "m1"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: profileA.accountIdHex
            ),
            DeliveredNotificationDescriptor(
                identifier: "pending-other-profile-same-group",
                route: LocalNotificationRoute(
                    accountRef: profileB.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "pending-other-profile-same-group",
                    messageIdHex: "m2"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: profileB.accountIdHex
            ),
        ]
        let deliveredSeed: [DeliveredNotificationDescriptor] = [
            DeliveredNotificationDescriptor(
                identifier: "delivered-msg-a",
                route: LocalNotificationRoute(
                    accountRef: profileA.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "delivered-msg-a",
                    messageIdHex: "m3"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: profileA.accountIdHex
            ),
            DeliveredNotificationDescriptor(
                identifier: "delivered-invite-a",
                route: LocalNotificationRoute(
                    accountRef: profileA.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "delivered-invite-a",
                    messageIdHex: nil
                ),
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: profileA.accountIdHex
            ),
            DeliveredNotificationDescriptor(
                identifier: "delivered-removed-notice-a",
                route: LocalNotificationRoute(
                    accountRef: profileA.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "delivered-removed-notice-a",
                    messageIdHex: nil
                ),
                isMessageNotification: false,
                isActionFailure: false,
                accountIdHex: profileA.accountIdHex
            ),
            DeliveredNotificationDescriptor(
                identifier: "delivered-sibling-chat-a",
                route: LocalNotificationRoute(
                    accountRef: profileA.label,
                    groupIdHex: siblingGroup,
                    notificationKey: "delivered-sibling-chat-a",
                    messageIdHex: "m4"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: profileA.accountIdHex
            ),
            DeliveredNotificationDescriptor(
                identifier: "delivered-other-profile-same-group",
                route: LocalNotificationRoute(
                    accountRef: profileB.label,
                    groupIdHex: deletedGroup,
                    notificationKey: "delivered-other-profile-same-group",
                    messageIdHex: "m5"
                ),
                isMessageNotification: true,
                isActionFailure: false,
                accountIdHex: profileB.accountIdHex
            ),
        ]
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: { pendingSeed },
            deliveredNotificationDescriptorsProvider: { deliveredSeed },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        appState.accountStore.accounts = [profileA, profileB]
        appState.activeAccountRef = profileA.label

        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: deletedGroup, archived: false, selfMembership: .left)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation
        marmot.deleteGroupLocal = { _, _ in true }

        await model.deleteLocal(using: appState, dismiss: {})

        #expect(Set(removedPending.withLock { $0 }) == Set(["pending-msg-a"]))
        let expectedDelivered = Set(["pending-msg-a", "delivered-msg-a", "delivered-invite-a", "delivered-removed-notice-a"])
        #expect(Set(removedDelivered.withLock { $0 }) == expectedDelivered)
    }

    @Test func deleteLocalFailurePreservesChatNotifications() async throws {
        let groupIdHex = String(repeating: "ab", count: 32)
        let profileA = AccountSummaryFfi(
            label: "account-1",
            accountIdHex: String(repeating: "11", count: 32),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let removedPending = Mutex<[String]>([])
        let removedDelivered = Mutex<[String]>([])
        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                [
                    DeliveredNotificationDescriptor(
                        identifier: "pending-a",
                        route: LocalNotificationRoute(
                            accountRef: profileA.label,
                            groupIdHex: groupIdHex,
                            notificationKey: "pending-a",
                            messageIdHex: "m1"
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: profileA.accountIdHex
                    ),
                ]
            },
            deliveredNotificationDescriptorsProvider: {
                [
                    DeliveredNotificationDescriptor(
                        identifier: "delivered-a",
                        route: LocalNotificationRoute(
                            accountRef: profileA.label,
                            groupIdHex: groupIdHex,
                            notificationKey: "delivered-a",
                            messageIdHex: "m2"
                        ),
                        isMessageNotification: true,
                        isActionFailure: false,
                        accountIdHex: profileA.accountIdHex
                    ),
                ]
            },
            pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
            deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
        )
        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        appState.accountStore.accounts = [profileA]
        appState.activeAccountRef = profileA.label

        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(groupIdHex: groupIdHex, archived: false, selfMembership: .left)
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation
        marmot.deleteGroupLocal = { _, _ in
            throw MarmotKitError.Runtime(details: "delete failed")
        }

        await model.deleteLocal(using: appState, dismiss: {})

        #expect(removedPending.withLock { $0 }.isEmpty)
        #expect(removedDelivered.withLock { $0 }.isEmpty)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func resetLocalClearsNotificationsForResetChatOnlyAndPreservesOnFailure() async throws {
        try await withTestClient { client in
            let resetGroup = String(repeating: "ef", count: 32)
            let siblingGroup = String(repeating: "fe", count: 32)
            let profileA = AccountSummaryFfi(
                label: "account-1",
                accountIdHex: String(repeating: "11", count: 32),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )
            let profileB = AccountSummaryFfi(
                label: "account-2",
                accountIdHex: String(repeating: "22", count: 32),
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            )
            let descriptors: [DeliveredNotificationDescriptor] = [
                DeliveredNotificationDescriptor(
                    identifier: "reset-msg-a",
                    route: LocalNotificationRoute(
                        accountRef: profileA.label,
                        groupIdHex: resetGroup,
                        notificationKey: "reset-msg-a",
                        messageIdHex: "m1"
                    ),
                    isMessageNotification: true,
                    isActionFailure: false,
                    accountIdHex: profileA.accountIdHex
                ),
                DeliveredNotificationDescriptor(
                    identifier: "sibling-msg-a",
                    route: LocalNotificationRoute(
                        accountRef: profileA.label,
                        groupIdHex: siblingGroup,
                        notificationKey: "sibling-msg-a",
                        messageIdHex: "m2"
                    ),
                    isMessageNotification: true,
                    isActionFailure: false,
                    accountIdHex: profileA.accountIdHex
                ),
                DeliveredNotificationDescriptor(
                    identifier: "other-profile-same-group",
                    route: LocalNotificationRoute(
                        accountRef: profileB.label,
                        groupIdHex: resetGroup,
                        notificationKey: "other-profile-same-group",
                        messageIdHex: "m3"
                    ),
                    isMessageNotification: true,
                    isActionFailure: false,
                    accountIdHex: profileB.accountIdHex
                ),
            ]
            let removedPending = Mutex<[String]>([])
            let removedDelivered = Mutex<[String]>([])
            let notifications = AppNotifications(
                pendingNotificationDescriptorsProvider: { descriptors },
                deliveredNotificationDescriptorsProvider: { descriptors },
                pendingNotificationRequestsRemover: { ids in removedPending.withLock { $0.append(contentsOf: ids) } },
                deliveredNotificationIdentifiersRemover: { ids in removedDelivered.withLock { $0.append(contentsOf: ids) } }
            )
            let appState = AppState.test(client: client, notifications: notifications)
            notifications.configure(appState: appState)
            appState.setPhase(.ready)
            appState.isAppSceneActive = true
            appState.accountStore.accounts = [profileA, profileB]
            appState.activeAccountRef = profileA.label
            let previousMode = appState.developerMode
            appState.developerMode = true
            defer { appState.developerMode = previousMode }

            // 1. Failed reset leaves notifications untouched.
            let failingConversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: resetGroup, archived: false)
            )
            let failingMarmot = GroupDetailsMarmotDouble()
            let failingModel = groupDetailsModel(marmot: failingMarmot)
            failingModel.conversation = failingConversation
            failingMarmot.forgetGroupLocal = { _, _ in throw MarmotKitError.Runtime(details: "reset failed") }
            await failingModel.resetLocal(using: appState, dismiss: {})
            #expect(removedPending.withLock { $0 }.isEmpty)
            #expect(removedDelivered.withLock { $0 }.isEmpty)

            // 2. Successful reset removes only profile A's resetGroup notifications.
            let conversation = ConversationViewModel(
                appState: appState,
                group: archiveTestGroup(groupIdHex: resetGroup, archived: false)
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            model.conversation = conversation
            marmot.forgetGroupLocal = { _, _ in true }
            marmot.clearResetMedia = { true }
            await model.resetLocal(using: appState, dismiss: {})
            #expect(removedPending.withLock { $0 } == ["reset-msg-a"])
            #expect(removedDelivered.withLock { $0 } == ["reset-msg-a"])
        }
    }

    @Test func deleteLocalIsUnavailableWhileStillAMemberWithALeaveInFlight() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(
                groupIdHex: groupIdHex,
                archived: false,
                selfMembership: .member,
                leaveRequestPending: true
            )
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        var deleteRequested = false

        model.conversation = conversation
        marmot.deleteGroupLocal = { _, _ in
            deleteRequested = true
            return true
        }

        await model.deleteLocal(using: appState, dismiss: {})

        #expect(!deleteRequested)
        #expect(model.actionError == GroupManagementPresentation.leavingGroupComposerMessage)
    }

    /// A departed chat keeps `leaveRequestPending` until some remaining member
    /// commits the removal, which may never happen. Withholding the local delete
    /// there left the chat with no action that could clear its "Leaving" state.
    @Test func deleteLocalStaysAvailableAfterDepartureWithAnUncommittedLeave() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let groupIdHex = String(repeating: "ab", count: 32)
        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(
                groupIdHex: groupIdHex,
                archived: false,
                selfMembership: .left,
                leaveRequestPending: true
            )
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        var deleteRequested = false
        var dismissed = false

        model.conversation = conversation
        marmot.deleteGroupLocal = { _, _ in
            deleteRequested = true
            return true
        }

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(deleteRequested)
        #expect(dismissed)
        #expect(model.actionError == nil)
    }

    @Test func deleteLocalEstablishesCleanupOwnershipBeforeMediaPurgeFinishes() async throws {
        let accountIdHex = "1111111111111111111111111111111111111111111111111111111111111111"
        let groupIdHex = "group-recreate-during-purge"
        var now: TimeInterval = 10
        let pendingStore = Mutex<[String: UNNotificationRequest]>([:])
        let deliveredStore = Mutex<[String: UNNotificationRequest]>([:])
        let enteredPurge = TestLatch()
        let releasePurge = TestLatch()

        let notifications = AppNotifications(
            pendingNotificationDescriptorsProvider: {
                pendingStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            deliveredNotificationDescriptorsProvider: {
                deliveredStore.withLock { $0.values.map(DeliveredNotificationDescriptor.init(request:)) }
            },
            pendingNotificationRequestsRemover: { ids in
                pendingStore.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            deliveredNotificationIdentifiersRemover: { ids in
                deliveredStore.withLock { store in
                    for id in ids { store.removeValue(forKey: id) }
                }
            },
            notificationRequestScheduler: { request in
                pendingStore.withLock { $0[request.identifier] = request }
                deliveredStore.withLock { $0[request.identifier] = request }
            },
            notificationClock: { now }
        )

        let appState = AppState.test(notifications: notifications)
        notifications.configure(appState: appState)
        appState.accountStore.accounts = [
            AccountSummaryFfi(
                label: "account-a",
                accountIdHex: accountIdHex,
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            ),
        ]
        appState.activeAccountRef = "account-a"

        func makeUpdate(_ id: String) -> NotificationUpdateFfi {
            NotificationUpdateFfi(
                notificationKey: id,
                conversationKey: "chat",
                trigger: .newMessage,
                accountRef: "account-a",
                accountIdHex: accountIdHex,
                groupIdHex: groupIdHex,
                groupName: "Team",
                isDm: false,
                isMention: false,
                messageIdHex: id,
                sender: NotificationUserFfi(accountIdHex: "sender", displayName: "Alice", pictureUrl: nil),
                receiver: NotificationUserFfi(accountIdHex: accountIdHex, displayName: "Me", pictureUrl: nil),
                previewText: "Hi",
                reactionEmoji: nil,
                reactedToPreview: nil,
                timestampMs: 1,
                isFromSelf: false
            )
        }

        await notifications.present(update: makeUpdate("msg-old"))
        let oldID = try #require(deliveredStore.withLock { Array($0.keys).first })

        let conversation = ConversationViewModel(
            appState: appState,
            group: archiveTestGroup(
                groupIdHex: groupIdHex,
                archived: false,
                selfMembership: .left,
                leaveRequestPending: false
            )
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation
        marmot.deleteGroupLocalWithCallback = { _, _, onDeleted in
            onDeleted()
            enteredPurge.signal()
            try await releasePurge.wait()
            return true
        }

        var dismissed = false
        let deleteTask = Task { @MainActor in
            await model.deleteLocal(using: appState, dismiss: { dismissed = true })
        }
        try await enteredPurge.wait()

        // While decrypted-media purge is still paused, the recreated chat receives
        // a fresh notification; it gets a new cleanup-stamped identifier and survives.
        now = 25
        await notifications.present(update: makeUpdate("msg-fresh"))
        let freshID = try #require(pendingStore.withLock { Array($0.keys).first { $0 != oldID } })
        #expect(freshID != oldID)

        releasePurge.signal()
        await deleteTask.value

        #expect(dismissed)
        #expect(deliveredStore.withLock { Set($0.keys) } == [freshID])
        #expect(pendingStore.withLock { Set($0.keys) } == [freshID])
    }
}

private enum GroupImageTestError: Error {
    case clearFailed
}

@MainActor
private final class GroupArchivePublishProbe {
    struct Request: Equatable {
        let accountRef: String
        let groupIdHex: String
        let archived: Bool
    }

    private(set) var requests: [Request] = []
    private let started = TestLatch()
    private var firstCompletion: CheckedContinuation<AppGroupRecordFfi, Error>?

    func publish(accountRef: String, groupIdHex: String, archived: Bool) async throws -> AppGroupRecordFfi {
        let request = Request(accountRef: accountRef, groupIdHex: groupIdHex, archived: archived)
        requests.append(request)
        started.signal()

        // If the production guard regresses, do not hang the test on a second
        // blocked continuation; return a record and let the request-count
        // assertion fail clearly.
        guard requests.count == 1 else {
            return archiveTestGroup(groupIdHex: groupIdHex, archived: archived)
        }

        return try await withCheckedThrowingContinuation { continuation in
            firstCompletion = continuation
        }
    }

    /// Records a test issue instead of hanging when the publish never starts.
    func waitUntilStarted(sourceLocation: SourceLocation = #_sourceLocation) async {
        await started.hold(sourceLocation: sourceLocation)
    }

    func completeFirst(with record: AppGroupRecordFfi) {
        firstCompletion?.resume(returning: record)
        firstCompletion = nil
    }
}

@MainActor
private final class GroupProfilePublishProbe {
    struct Request: Equatable {
        let accountRef: String
        let groupIdHex: String
        let name: String
        let description: String
    }

    private(set) var requests: [Request] = []
    private let started = TestLatch()
    private var firstCompletion: CheckedContinuation<SendSummaryFfi, Error>?

    func publish(
        accountRef: String,
        groupIdHex: String,
        name: String,
        description: String
    ) async throws -> SendSummaryFfi {
        let request = Request(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            name: name,
            description: description
        )
        requests.append(request)
        started.signal()

        guard requests.count == 1 else {
            return SendSummaryFfi(published: 0, messageIds: [])
        }

        return try await withCheckedThrowingContinuation { continuation in
            firstCompletion = continuation
        }
    }

    /// Records a test issue instead of hanging when the publish never starts.
    func waitUntilStarted(sourceLocation: SourceLocation = #_sourceLocation) async {
        await started.hold(sourceLocation: sourceLocation)
    }

    func completeFirst() {
        firstCompletion?.resume(returning: SendSummaryFfi(published: 1, messageIds: ["message-1"]))
        firstCompletion = nil
    }
}

@MainActor
private final class GroupAvatarPublishProbe {
    struct Request: Equatable {
        let accountRef: String
        let groupIdHex: String
        let data: Data
        let mediaType: String
    }

    private(set) var requests: [Request] = []
    private let started = TestLatch()
    private var firstCompletion: CheckedContinuation<SendSummaryFfi, Error>?

    func publish(
        accountRef: String,
        groupIdHex: String,
        data: Data,
        mediaType: String
    ) async throws -> SendSummaryFfi {
        let request = Request(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            data: data,
            mediaType: mediaType
        )
        requests.append(request)
        started.signal()

        guard requests.count == 1 else {
            return SendSummaryFfi(published: 0, messageIds: [])
        }

        return try await withCheckedThrowingContinuation { continuation in
            firstCompletion = continuation
        }
    }

    /// Records a test issue instead of hanging when the publish never starts.
    func waitUntilStarted(sourceLocation: SourceLocation = #_sourceLocation) async {
        await started.hold(sourceLocation: sourceLocation)
    }

    func completeFirst() {
        firstCompletion?.resume(returning: SendSummaryFfi(published: 1, messageIds: ["message-1"]))
        firstCompletion = nil
    }
}

private func archiveTestGroup(
    groupIdHex: String,
    archived: Bool,
    name: String = "Archive Test Group",
    selfMembership: SelfMembershipFfi = .member,
    leaveRequestPending: Bool = false,
    description: String = "",
    avatarUrl: String? = nil,
    imageHashHex: String? = nil
) -> AppGroupRecordFfi {
    AppGroupRecordFfi(
        groupIdHex: groupIdHex,
        endpoint: "",
        name: name,
        description: description,
        admins: [],
        relays: [],
        nostrGroupIdHex: String(repeating: "cd", count: 32),
        avatarUrl: avatarUrl,
        avatarDim: nil,
        avatarThumbhash: nil,
        imageHashHex: imageHashHex,
        encryptedMedia: AppGroupEncryptedMediaComponentFfi(
            componentId: 0x8008,
            component: "marmot.group.encrypted-media.v1",
            required: true,
            mediaFormat: EncryptedMediaVersionFfi.v1.wireValue,
            allowedLocatorKinds: ["blossom-v1"],
            defaultBlobEndpoints: [
                AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net"),
            ]
        ),
        archived: archived,
        pendingConfirmation: false,
        selfMembership: selfMembership,
        leaveRequestPending: leaveRequestPending,
        leaveRequestedAtMs: leaveRequestPending ? 1_000 : nil,
        welcomerAccountIdHex: nil,
        viaWelcomeMessageIdHex: nil
    )
}

/// A conversation whose management state came from its group snapshot, loaded
/// the way the conversation loads it: through `refreshGroupManagement()`.
@MainActor
private func conversationWithManagementState(
    appState: AppState,
    group: AppGroupRecordFfi,
    managementState: GroupManagementStateFfi
) async throws -> ConversationViewModel {
    let conversation = ConversationViewModel(
        appState: appState,
        group: group,
        groupCalls: ConversationGroupCalls(
            acceptInvite: { _, _, _ in
                Issue.record("Unexpected invite acceptance")
                return group
            },
            conversationSnapshot: { _, _, _ in
                GroupConversationSnapshotFfi(
                    details: GroupDetailsFfi(group: group, members: []),
                    managementState: managementState
                )
            }
        )
    )
    try #require(await conversation.refreshGroupManagement())
    return conversation
}

private func disbandManagementState(
    disbandingEnabled: Bool = false,
    canEnableDisbanding: Bool = false,
    canDisband: Bool = false
) -> GroupManagementStateFfi {
    GroupManagementStateFfi(
        myAccountIdHex: String(repeating: "11", count: 32),
        isSelfAdmin: true,
        isLastAdmin: true,
        canInvite: true,
        canLeave: false,
        requiresSelfDemoteBeforeLeave: false,
        leaveRequestPending: false,
        leaveRequestedAtMs: nil,
        leaveBlocked: false,
        canCancelLeave: false,
        lifecycleState: .stable,
        disbandingEnabled: disbandingEnabled,
        disbanding: false,
        canEnableDisbanding: canEnableDisbanding,
        canDisband: canDisband,
        disbandingBlockers: [],
        disbandRequest: nil,
        memberActions: []
    )
}
