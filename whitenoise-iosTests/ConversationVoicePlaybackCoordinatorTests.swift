import Foundation
import Testing
@testable import whitenoise_ios

@MainActor
private final class FakeVoiceNotePlayer: VoiceNoteAudioPlaying {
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
    private func makeAudioItem(id: String, fileName: String = "voice.m4a") -> MessageMediaAttachment {
        MessageMediaAttachment(
            id: id,
            reference: nil,
            fileName: fileName,
            mediaType: "audio/mp4",
            dim: nil,
            localData: Data([0x01, 0x02, 0x03]),
            durationSeconds: 4.0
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

        // 4. Unavailable source on next note fails and stops instead of skipping to key3.
        nextMap[key1] = VoicePlaybackAutoplayTarget(key: key2, item: item2, loader: failingLoader)
        coordinator.togglePlayback(key: key1, item: item1, loader: okLoader)
        try await eventually { coordinator.isPlaying(key1) }
        let playerForUnavailableTest = try #require(createdPlayers.last)
        playerForUnavailableTest.simulateNaturalFinish(successfully: true)
        try await eventually { coordinator.didFail(key2) }
        #expect(!coordinator.isPlaying)
        #expect(!coordinator.isPlaying(key3))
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
}
