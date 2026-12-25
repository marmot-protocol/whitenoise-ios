import Foundation
import MarmotKit
import SwiftUI
import Testing
@testable import whitenoise_ios

@MainActor
final class FakeVoiceNotePlayer: VoiceNoteAudioPlaying {
    var duration: TimeInterval
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var rate: Float = 1
    var onNaturalFinish: ((Bool) -> Void)?

    private(set) var playCalls = 0
    private(set) var pauseCalls = 0
    private(set) var stopCalls = 0
    var playResult = true

    init(duration: TimeInterval = 4.0) {
        self.duration = duration
    }

    func play() -> Bool {
        playCalls += 1
        guard playResult else { return false }
        isPlaying = true
        return true
    }

    func pause() {
        pauseCalls += 1
        isPlaying = false
    }

    func stop() {
        stopCalls += 1
        isPlaying = false
    }

    func simulateNaturalFinish(successfully: Bool = true) {
        isPlaying = false
        currentTime = successfully ? duration : currentTime
        onNaturalFinish?(successfully)
    }
}

@MainActor
struct ConversationVoicePlaybackCoordinatorTests {
    private func makeAudioItem(
        id: String,
        fileName: String = "voice.m4a",
        localData: Data? = Data([0x01, 0x02, 0x03])
    ) -> MessageMediaAttachment {
        MessageMediaAttachment(
            id: id,
            reference: nil,
            fileName: fileName,
            mediaType: "audio/mp4",
            dim: nil,
            localData: localData,
            durationSeconds: 4.0
        )
    }

    private func makeRecord(
        id: String,
        kind: UInt64 = MessageSemantics.kindChat,
        tags: [MessageTagFfi] = []
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: id,
            direction: "received",
            groupIdHex: String(repeating: "aa", count: 32),
            sender: String(repeating: "11", count: 32),
            plaintext: "",
            kind: kind,
            tags: tags,
            recordedAt: 1,
            receivedAt: 1
        )
    }

    @Test func autoplayPolicyAdvancesAcrossSkippableRowsAndStopsOnContentOrMissingRow() {
        let rows: [VoiceAutoplayRow] = [
            .init(messageIdHex: "m1", kind: .content(audioAttachmentIDs: ["a1"])),
            .init(messageIdHex: "sys", kind: .skippable),
            .init(messageIdHex: "m2", kind: .content(audioAttachmentIDs: ["a2", "a2b"])),
            .init(messageIdHex: "m3-text", kind: .content(audioAttachmentIDs: [])),
            .init(messageIdHex: "m4", kind: .content(audioAttachmentIDs: ["a4"])),
        ]

        // Skips system event to advance from m1 -> m2.
        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1"),
                in: rows
            ) == VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        )
        // Advances within the same message to the second audio slot.
        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2"),
                in: rows
            ) == VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2b")
        )
        // Stops at ordinary text message m3-text instead of jumping over it to m4.
        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2b"),
                in: rows
            ) == nil
        )
        // Missing completed row (left window / deleted) stops the sequence.
        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "removed", attachmentID: "a0"),
                in: rows
            ) == nil
        )
        // Nothing follows a voice draft.
        #expect(VoiceNoteAutoplayPolicy.nextTarget(after: .draft("a1"), in: rows) == nil)
    }

    @Test func aVoiceDraftTakesTurnsWithMessagesAndStaysWhenTheTimelineChanges() async throws {
        var players: [FakeVoiceNotePlayer] = []
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                players.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )
        let item = makeAudioItem(id: "a1")
        let loader = ConversationMediaLoader { _ in Data([0x01]) }
        let message = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let draft = VoicePlaybackItemKey.draft("a1")

        coordinator.cycleSpeed()
        coordinator.togglePlayback(key: message, item: item, loader: loader)
        try await eventually { coordinator.isPlaying(message) }
        #expect(players[0].rate == 1.5)

        // The draft has no speed control.
        coordinator.togglePlayback(key: draft, item: item, loader: loader)
        try await eventually { coordinator.isPlaying(draft) }
        #expect(!players[0].isPlaying && players[1].rate == 1)
        coordinator.cycleSpeed()
        #expect(players[1].rate == 1)

        coordinator.reconcilePresentMessages([])
        #expect(coordinator.isPlaying(draft))

        coordinator.togglePlayback(key: message, item: item, loader: loader)
        try await eventually { coordinator.isPlaying(message) }
        #expect(!players[1].isPlaying)

        // Only what is playing can be stopped by removing it.
        coordinator.stop(draft)
        #expect(coordinator.isPlaying(message))
        coordinator.stop(message)
        #expect(coordinator.activeKey == nil && !players[2].isPlaying)
    }

    @Test func theComposersDraftPlaysInTheCoordinatorUntilItIsRemoved() async throws {
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in FakeVoiceNotePlayer() }, acquireSession: { nil }, releaseSession: { _ in })
        let attachment = try #require(MediaDraftAttachment(retrying: makeAudioItem(id: "d1")))
        let host = UIHostingController(rootView: AnyView(
            ComposerAudioDraftInput(attachment: attachment, onRemove: {})
                .environment(\.voicePlaybackCoordinator, coordinator)))
        try await withHostedWindow(host) { window in
            let play = try #require(accessibilityElement(labeled: L10n.string("Play audio message"), in: host.view as Any))
            #expect(play.accessibilityActivate())
            try await eventually { coordinator.isPlaying(.draft("d1")) }

            host.rootView = AnyView(EmptyView())
            try await eventually {
                window.layoutIfNeeded()
                return coordinator.activeKey == nil
            }
        }
    }

    @Test func naturalCompletionAdvancesOnceToNextAdjacentVoiceNote() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1")
        let item2 = makeAudioItem(id: "a2")
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let loader = ConversationMediaLoader { _ in Data([0xAA]) }

        coordinator.configure(
            scope: scope,
            currentScope: { scope },
            nextTarget: { completed in
                completed == key1 ? VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: loader) : nil
            }
        )

        coordinator.cycleSpeed() // 1.5x
        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        try await eventually { coordinator.isPlaying(key1) }
        #expect(createdPlayers.count == 1)
        #expect(createdPlayers[0].rate == 1.5)

        // Natural completion advances to key2 exactly once.
        let finish1 = try #require(createdPlayers[0].onNaturalFinish)
        createdPlayers[0].simulateNaturalFinish(successfully: true)
        try await eventually { coordinator.isPlaying(key2) }
        #expect(createdPlayers.count == 2)
        #expect(createdPlayers[1].playCalls == 1)
        #expect(createdPlayers[1].rate == 1.5)

        // A duplicate/late callback from player 1 is ignored.
        finish1(true)
        await Task.yield()
        #expect(createdPlayers.count == 2)
        #expect(coordinator.isPlaying(key2))

        // Natural completion of key2 with no further voice note stops cleanly.
        createdPlayers[1].simulateNaturalFinish(successfully: true)
        #expect(!coordinator.isPlaying)
        #expect(coordinator.activeKey == nil)
    }

    @Test func manualPauseStopReplacementAndUnavailableSourceStopSequence() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1")
        let item2 = makeAudioItem(id: "a2")
        let item3 = makeAudioItem(id: "a3")
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let key3 = VoicePlaybackItemKey(messageIdHex: "m3", attachmentID: "a3")

        struct UnavailableError: Error {}
        let okLoader = ConversationMediaLoader { _ in Data([0x01]) }
        let failingLoader = ConversationMediaLoader { _ in throw UnavailableError() }

        var nextMap: [VoicePlaybackItemKey: VoicePlaybackAutoplayTarget] = [
            key1: VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: okLoader),
            key2: VoicePlaybackAutoplayTarget(key: key3, item: item3, loader: okLoader),
        ]
        coordinator.configure(scope: scope, currentScope: { scope }, nextTarget: { nextMap[$0] })

        // 1. Manual pause stops continuation even if a late completion fires.
        coordinator.togglePlayback(key: key1, item: item1, loader: okLoader)
        try await eventually { coordinator.isPlaying(key1) }
        let staleFinish1 = createdPlayers[0].onNaturalFinish
        coordinator.togglePlayback(key: key1, item: item1, loader: okLoader) // pause
        #expect(!coordinator.isPlaying)
        staleFinish1?(true)
        await Task.yield()
        #expect(createdPlayers.count == 1)
        #expect(coordinator.activeKey == key1)

        // 2. Replacing with key3 stops player 1 and never lets player 1 trigger autoplay.
        coordinator.togglePlayback(key: key3, item: item3, loader: okLoader)
        try await eventually { coordinator.isPlaying(key3) }
        #expect(createdPlayers[0].stopCalls == 1)
        staleFinish1?(true)
        await Task.yield()
        #expect(coordinator.activeKey == key3)

        // 3. Removing the active message stops playback immediately.
        coordinator.reconcilePresentMessages(["m1", "m2"])
        #expect(!coordinator.isPlaying)
        #expect(coordinator.activeKey == nil)

        // 4. Unavailable source on automatic handoff stops cleanly without marking
        // the next item failed (no Retry escalation) and without skipping to key3.
        nextMap[key1] = VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: failingLoader)
        coordinator.togglePlayback(key: key1, item: item1, loader: okLoader)
        try await eventually { coordinator.isPlaying(key1) }
        let playerForUnavailableTest = try #require(createdPlayers.last)
        playerForUnavailableTest.simulateNaturalFinish(successfully: true)
        try await eventually { !coordinator.isPlaying && !coordinator.isLoading && coordinator.activeKey == nil }
        #expect(!coordinator.didFail(key2))
        #expect(!coordinator.isPlaying(key3))
    }

    @Test func productionRowProjectionChainsConsecutiveKind9VoiceNotesAndStopsAtText() {
        let voice1Record = makeRecord(id: "v1", kind: MessageSemantics.kindChat)
        let systemRecord = makeRecord(id: "sys", kind: MessageSemantics.kindGroupSystem)
        let voice2Record = makeRecord(id: "v2", kind: MessageSemantics.kindChat)
        let textRecord = makeRecord(id: "txt", kind: MessageSemantics.kindChat)
        let voice3Record = makeRecord(id: "v3", kind: MessageSemantics.kindChat)

        let rows: [VoiceAutoplayRow] = [
            VoiceNoteAutoplayPolicy.row(
                for: voice1Record,
                status: .sent,
                isDeleted: false,
                isHidden: false,
                isBlockedAuthor: false,
                mediaItems: [makeAudioItem(id: "a1")]
            ).row,
            VoiceNoteAutoplayPolicy.row(
                for: systemRecord,
                status: .sent,
                isDeleted: false,
                isHidden: false,
                isBlockedAuthor: false,
                mediaItems: []
            ).row,
            VoiceNoteAutoplayPolicy.row(
                for: voice2Record,
                status: .sent,
                isDeleted: false,
                isHidden: false,
                isBlockedAuthor: false,
                mediaItems: [makeAudioItem(id: "a2")]
            ).row,
            VoiceNoteAutoplayPolicy.row(
                for: textRecord,
                status: .sent,
                isDeleted: false,
                isHidden: false,
                isBlockedAuthor: false,
                mediaItems: []
            ).row,
            VoiceNoteAutoplayPolicy.row(
                for: voice3Record,
                status: .sent,
                isDeleted: false,
                isHidden: false,
                isBlockedAuthor: false,
                mediaItems: [makeAudioItem(id: "a3")]
            ).row,
        ]

        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "v1", attachmentID: "a1"),
                in: rows
            ) == VoicePlaybackItemKey(messageIdHex: "v2", attachmentID: "a2")
        )
        #expect(
            VoiceNoteAutoplayPolicy.nextTarget(
                after: VoicePlaybackItemKey(messageIdHex: "v2", attachmentID: "a2"),
                in: rows
            ) == nil
        )
    }

    @Test func autoplayHandoffUsesAutomaticDemandToHonorAudioDownloadPolicy() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        var recordedDemands: [AttachmentDemand] = []
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1")
        let item2 = makeAudioItem(id: "a2")
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let loader = ConversationMediaLoader { media in
            recordedDemands.append(media.demand)
            return Data([0x01])
        }
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        coordinator.configure(
            scope: scope,
            currentScope: { scope },
            nextTarget: { completed in
                completed == key1 ? VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: loader) : nil
            }
        )

        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        try await eventually { coordinator.isPlaying(key1) }
        createdPlayers[0].simulateNaturalFinish(successfully: true)
        try await eventually { coordinator.isPlaying(key2) }

        #expect(recordedDemands == [.explicit, .automatic])
    }

    @Test func audioInterruptionPreservesPlayerPositionWithoutTriggeringAutoplay() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer(duration: 10.0)
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1")
        let item2 = makeAudioItem(id: "a2")
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let loader = ConversationMediaLoader { _ in Data([0x01]) }
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        coordinator.configure(
            scope: scope,
            currentScope: { scope },
            nextTarget: { completed in
                completed == key1 ? VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: loader) : nil
            }
        )

        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        try await eventually { coordinator.isPlaying(key1) }

        // Simulate audio-session interruption near the end (99.8%) without natural finish.
        createdPlayers[0].currentTime = 9.98
        createdPlayers[0].isPlaying = false
        try await eventually { !coordinator.isPlaying }

        // Player and active key stay preserved for resume; autoplay does NOT trigger.
        #expect(coordinator.activeKey == key1)
        #expect(createdPlayers.count == 1)
        #expect(!coordinator.isPlaying(key2))

        // Tapping Play resumes the exact same player instead of creating a new one from 0.
        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        #expect(coordinator.isPlaying(key1))
        #expect(createdPlayers.count == 1)
        #expect(createdPlayers[0].playCalls == 2)
    }

    @Test func teardownReleasesViewCallbacksAndRemovedDownloadStopsPlayback() async throws {
        final class Anchor {}

        var createdPlayers: [FakeVoiceNotePlayer] = []
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        weak var weakAnchor: Anchor?
        do {
            let anchor = Anchor()
            weakAnchor = anchor
            let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
            coordinator.configure(
                scope: scope,
                currentScope: { _ = anchor; return scope },
                nextTarget: { _ in _ = anchor; return nil }
            )
        }
        #expect(weakAnchor != nil)

        // Start playback of a remote-backed attachment (localData == nil).
        let remoteItem = makeAudioItem(id: "remote-a1", localData: nil)
        let key = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "remote-a1")
        let loader = ConversationMediaLoader { _ in Data([0x01]) }
        coordinator.togglePlayback(key: key, item: remoteItem, loader: loader)
        try await eventually { coordinator.isPlaying(key) }

        // Still retained -> keeps playing.
        await coordinator.reconcileActiveAttachmentAvailability { _ in true }
        #expect(coordinator.isPlaying(key))

        // Removed download -> stops playback immediately.
        await coordinator.reconcileActiveAttachmentAvailability { _ in false }
        #expect(!coordinator.isPlaying)
        #expect(coordinator.activeKey == nil)

        // Teardown releases view-bound callback closures.
        coordinator.teardown()
        #expect(weakAnchor == nil)
    }

    @Test func switchingAccountOrChatCancelsPlaybackAndIgnoresLateCallback() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        var liveScope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer()
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1")
        let item2 = makeAudioItem(id: "a2")
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let loader = ConversationMediaLoader { _ in Data([0x01]) }

        coordinator.configure(
            scope: liveScope,
            currentScope: { liveScope },
            nextTarget: { completed in
                completed == key1 ? VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: loader) : nil
            }
        )

        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        try await eventually { coordinator.isPlaying(key1) }
        let capturedFinish = createdPlayers[0].onNaturalFinish

        // Switch account while playing: stops player 1 and ignores any late finish callback.
        liveScope = VoicePlaybackScope(accountRef: "bob", groupIdHex: "g1", runtimeGeneration: 1)
        coordinator.reconcileScope(liveScope)
        #expect(!coordinator.isPlaying)
        #expect(createdPlayers[0].stopCalls == 1)

        capturedFinish?(true)
        await Task.yield()
        #expect(createdPlayers.count == 1)
        #expect(!coordinator.isPlaying)
        #expect(coordinator.activeKey == nil)
    }

    @Test func naturalFinishStillChainsAfterProgressLoopObservesStopAndRemovedDownloadSurvivesPause() async throws {
        var createdPlayers: [FakeVoiceNotePlayer] = []
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in
                let player = FakeVoiceNotePlayer(duration: 4.0)
                createdPlayers.append(player)
                return player
            },
            acquireSession: { nil },
            releaseSession: { _ in }
        )

        let item1 = makeAudioItem(id: "a1", localData: nil)
        let item2 = makeAudioItem(id: "a2", localData: nil)
        let key1 = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let key2 = VoicePlaybackItemKey(messageIdHex: "m2", attachmentID: "a2")
        let loader = ConversationMediaLoader { _ in Data([0x01]) }
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        coordinator.configure(
            scope: scope,
            currentScope: { scope },
            nextTarget: { completed in
                completed == key1 ? VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: loader) : nil
            }
        )

        // 1. Progress loop sees !player.isPlaying before onNaturalFinish arrives; finish still chains to key2.
        coordinator.togglePlayback(key: key1, item: item1, loader: loader)
        try await eventually { coordinator.isPlaying(key1) }
        createdPlayers[0].currentTime = 4.0
        createdPlayers[0].isPlaying = false
        try await eventually { !coordinator.isPlaying }
        #expect(coordinator.activeKey == key1)

        createdPlayers[0].simulateNaturalFinish(successfully: true)
        try await eventually { coordinator.isPlaying(key2) }
        #expect(createdPlayers.count == 2)

        // 2. Pausing while a download-removal lookup is in flight still stops and clears the removed player.
        let entered = TestLatch()
        let release = TestLatch()
        let checkTask = Task {
            await coordinator.reconcileActiveAttachmentAvailability { _ in
                entered.signal()
                try? await release.wait()
                return false
            }
        }
        try await entered.wait()
        coordinator.pause()
        #expect(coordinator.activeKey == key2)
        release.signal()
        await checkTask.value

        #expect(!coordinator.isPlaying)
        #expect(coordinator.activeKey == nil)
    }

    @Test func attachmentScopeBlocksVoiceAutoplayEvenForLocallyRetainedAttachments() {
        #expect(!VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: true,
            hasLocalData: true,
            allowsAttachmentScope: false
        ))
        #expect(!VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: true,
            hasLocalData: false,
            allowsAttachmentScope: false
        ))
        #expect(VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: true,
            hasLocalData: false,
            allowsAttachmentScope: true
        ))
        #expect(VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: false,
            hasLocalData: true,
            allowsAttachmentScope: true
        ))
        #expect(!VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: false,
            hasLocalData: false,
            allowsAttachmentScope: true
        ))
    }

    @Test func availabilityRevalidationDoesNotCancelInFlightDownload() async throws {
        let loadEntered = TestLatch()
        let releaseLoad = TestLatch()
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in FakeVoiceNotePlayer() },
            acquireSession: { nil },
            releaseSession: { _ in }
        )
        let scope = VoicePlaybackScope(accountRef: "alice", groupIdHex: "g1", runtimeGeneration: 1)
        coordinator.configure(scope: scope, currentScope: { scope }, nextTarget: { _ in nil })

        let item = makeAudioItem(id: "downloading", localData: nil)
        let key = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "downloading")
        let loader = ConversationMediaLoader { _ in
            loadEntered.signal()
            try await releaseLoad.wait()
            return Data([0x01])
        }

        coordinator.togglePlayback(key: key, item: item, loader: loader)
        try await loadEntered.wait()
        #expect(coordinator.isLoading(key))

        var lookupCalls = 0
        await coordinator.reconcileActiveAttachmentAvailability { _ in
            lookupCalls += 1
            return false
        }
        #expect(lookupCalls == 0)
        #expect(coordinator.isLoading(key))

        releaseLoad.signal()
        try await eventually { coordinator.isPlaying(key) }
    }
}
