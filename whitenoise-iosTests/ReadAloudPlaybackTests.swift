import AVFoundation
import Foundation
import MarmotKit
import MediaPlayer
import Testing
@testable import whitenoise_ios

@MainActor
private final class FakeReadAloudSynthesizer: ReadAloudSpeechSynthesizing {
    var onWillSpeakRange: ((UUID, NSRange) -> Void)?
    var onDidFinishChunk: ((UUID) -> Void)?
    var onDidCancelChunk: ((UUID) -> Void)?

    private(set) var spokenChunks: [(text: String, token: UUID)] = []
    private(set) var isPaused = false
    private(set) var stopCount = 0
    var canContinueSpeaking = true

    func speak(_ text: String, token: UUID) {
        isPaused = false
        spokenChunks.append((text, token))
    }

    func pause() -> Bool {
        isPaused = true
        return true
    }

    func continueSpeaking() -> Bool {
        guard canContinueSpeaking else { return false }
        isPaused = false
        return true
    }

    func stop() {
        isPaused = false
        stopCount += 1
    }

    func simulateRange(_ range: NSRange, for token: UUID) {
        onWillSpeakRange?(token, range)
    }

    func simulateFinish(token: UUID) {
        onDidFinishChunk?(token)
    }
}

@MainActor
private final class FakeReadAloudRemoteControls: ReadAloudRemoteControlling {
    private(set) var activeSessionID: UUID?
    private(set) var handler: ((UUID, ReadAloudRemoteCommand) -> MPRemoteCommandHandlerStatus)?
    private(set) var publishedMetadata: [ReadAloudNowPlayingMetadata] = []
    private(set) var deactivateCount = 0

    func activate(sessionID: UUID, handler: @escaping (UUID, ReadAloudRemoteCommand) -> MPRemoteCommandHandlerStatus) {
        activeSessionID = sessionID
        self.handler = handler
    }

    func update(metadata: ReadAloudNowPlayingMetadata) {
        publishedMetadata.append(metadata)
    }

    func deactivate() {
        activeSessionID = nil
        handler = nil
        deactivateCount += 1
    }
}

@MainActor
struct ReadAloudPlaybackTests {
    @Test func chunkerSplitsSentencesAndRespectsMaxLength() {
        let short = "First sentence. Second sentence!"
        let chunks = ReadAloudChunker.chunks(for: short)
        #expect(chunks.map(\.text) == ["First sentence.", "Second sentence!"])
        #expect(chunks[0].startOffsetUTF16 == 0)
        #expect(chunks[1].startOffsetUTF16 == "First sentence.".utf16.count)

        let longSentence = Array(repeating: "word", count: 30).joined(separator: " ")
        let bounded = ReadAloudChunker.chunks(for: longSentence, maxUTF16Length: 40)
        #expect(bounded.count > 1)
        #expect(bounded.allSatisfy { $0.utf16Length <= 40 })
    }

    @Test func playbackSurvivesRouteChangesAndUsesGenericExternalMetadata() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var releasedLease = false
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in releasedLease = true },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        let secretText = "Secret meeting at 9pm. Bring the key."
        speech.read(markdown: secretText, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: secretText) {
            Issue.record("Expected spoken text")
        }

        try await eventually { speech.readingState == .playing }
        #expect(speech.readingState == .playing)
        #expect(synth.spokenChunks.count == 1)
        #expect(synth.spokenChunks[0].text == "Secret meeting at 9pm.")

        let metadata = try #require(remote.publishedMetadata.last)
        #expect(metadata.title == L10n.string("Read Aloud"))
        #expect(metadata.artist == L10n.string("White Noise"))
        #expect(!metadata.title.contains("Secret"))
        #expect(!metadata.artist.contains("Secret"))
        #expect(metadata.isPlaying)

        // Leaving chat / backgrounding conversation-scoped state preserves active reading
        speech.resetConversationScopedState()
        #expect(speech.readingState == .playing)
        #expect(speech.readingID == "msg-1")
        #expect(speech.readingGroupID == "chat-1")

        // Pruning a different chat does not stop this chat's reading
        speech.prune(groupID: "chat-2", currentText: { _ in .removed }, audioMatches: { _, _ in false })
        #expect(speech.readingState == .playing)

        // Finish first chunk -> advances to second chunk
        let firstToken = try #require(synth.spokenChunks.first?.token)
        synth.simulateFinish(token: firstToken)
        #expect(synth.spokenChunks.count == 2)
        let secondChunk = try #require(synth.spokenChunks.dropFirst().first)
        #expect(secondChunk.text == "Bring the key.")
        #expect(speech.readingProgress > 0)

        // Finish second chunk -> retires cleanly
        synth.simulateFinish(token: secondChunk.token)
        #expect(speech.readingState == .idle)
        #expect(speech.readingID == nil)
        #expect(remote.deactivateCount == 1)
        #expect(releasedLease)
    }

    @Test func sourceLoadedStateRetiresOnlyWhenRemovedOrEdited() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )
        let text = "Keep reading this."
        speech.read(markdown: text, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: text) {}
        try await eventually { speech.readingState == .playing }

        // Paged out of the loaded window: the source still exists, so keep reading.
        speech.prune(groupID: "chat-1", currentText: { _ in .notLoaded }, audioMatches: { _, _ in true })
        #expect(speech.readingState == .playing)

        // Edited to different text: retire.
        speech.prune(groupID: "chat-1", currentText: { _ in .text("Changed.") }, audioMatches: { _, _ in true })
        #expect(speech.readingState == .idle)
    }

    @Test func deletedSourceRetiresReading() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )
        let text = "Soon deleted."
        speech.read(markdown: text, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: text) {}
        try await eventually { speech.readingState == .playing }

        speech.prune(groupID: "chat-1", currentText: { _ in .removed }, audioMatches: { _, _ in true })
        #expect(speech.readingState == .idle)
        #expect(remote.deactivateCount == 1)
    }

    @Test func remoteControlsRejectStaleSessionsAndRespectAppLockPolicy() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var locked = true
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { locked },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "First line. Second line.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "First line. Second line.") {}
        try await eventually { speech.readingState == .playing }
        let firstSessionID = try #require(speech.readingSessionID)

        // Stale session ID is rejected
        #expect(speech.handleRemoteCommand(.pause, sessionID: UUID()) == .noSuchContent)
        #expect(speech.readingState == .playing)

        // Valid remote Pause works
        #expect(speech.handleRemoteCommand(.pause, sessionID: firstSessionID) == .success)
        #expect(speech.readingState == .paused)

        // Remote Resume is blocked while App Lock requires unlock
        #expect(speech.handleRemoteCommand(.play, sessionID: firstSessionID) == .commandFailed)
        #expect(speech.readingState == .paused)

        // Once unlocked, remote Resume succeeds
        locked = false
        #expect(speech.handleRemoteCommand(.play, sessionID: firstSessionID) == .success)
        #expect(speech.readingState == .playing)

        // Stop retires session and rejects subsequent commands with that sessionID
        #expect(speech.handleRemoteCommand(.stop, sessionID: firstSessionID) == .success)
        #expect(speech.readingState == .idle)
        #expect(speech.handleRemoteCommand(.play, sessionID: firstSessionID) == .noSuchContent)
    }

    @Test func interruptionsRouteDisconnectAccountChangeAndSourceRemovalRetireOrPause() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "Hello world.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Hello world.") {}
        try await eventually { speech.readingState == .playing }

        // Audio interruption pauses and does NOT auto-resume on .ended
        speech.handleAudioInterruption(type: .began)
        #expect(speech.readingState == .paused)
        speech.handleAudioInterruption(type: .ended)
        #expect(speech.readingState == .paused)

        // Explicit user resume works even if AVSpeechSynthesizer lost its paused utterance
        synth.canContinueSpeaking = false
        #expect(speech.resumeReading())
        #expect(speech.readingState == .playing)
        #expect(synth.spokenChunks.count == 2)

        // Route disconnection pauses and requires user action
        speech.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        #expect(speech.readingState == .paused)

        // Account change retires the session
        speech.retireReadingIfAccountChanged(currentAccount: "acct-2")
        #expect(speech.readingState == .idle)
        #expect(speech.readingID == nil)
    }

    @Test func chunkerPreservesPunctuationWhenSplittingLongSentences() {
        let sentence = "Alpha, beta, gamma, delta, epsilon, zeta."
        let chunks = ReadAloudChunker.chunks(for: sentence, maxUTF16Length: 16)
        #expect(chunks.count > 1)
        let compact = chunks.map(\.text).joined().filter { !$0.isWhitespace }
        #expect(compact == sentence.filter { !$0.isWhitespace })
    }

    @Test func finishCallbackAfterPauseAdvancesPositionWithoutSpeakingUntilResume() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "First sentence. Second sentence.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1",
                    sourceText: "First sentence. Second sentence.") {}
        try await eventually { speech.readingState == .playing }
        let firstToken = try #require(synth.spokenChunks.first?.token)

        #expect(speech.pauseReading())
        #expect(speech.readingState == .paused)

        // Queued synthesizer finish callback arrives after Pause
        synth.simulateFinish(token: firstToken)
        #expect(speech.readingState == .paused)
        #expect(speech.currentChunkIndex == 1)
        #expect(synth.spokenChunks.count == 1)

        // Resuming speaks the advanced chunk
        #expect(speech.resumeReading())
        #expect(speech.readingState == .playing)
        #expect(synth.spokenChunks.count == 2)
        #expect(synth.spokenChunks[1].text == "Second sentence.")
    }

    @Test func pauseDuringPreparingPreservesSessionForResume() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "Prepared text.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Prepared text.") {}
        #expect(speech.readingState == .preparing)
        #expect(speech.pauseReading())
        #expect(speech.readingState == .paused)

        try await eventually { !speech.readingChunks.isEmpty }
        #expect(speech.readingState == .paused)
        #expect(synth.spokenChunks.isEmpty)
        #expect(remote.publishedMetadata.last?.isPlaying == false)

        #expect(speech.resumeReading())
        #expect(speech.readingState == .playing)
        #expect(synth.spokenChunks.count == 1)
    }

    @Test func audioSessionAcquisitionFailureRetiresPlayback() async throws {
        enum FakeError: Error { case denied }
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var shouldFail = true
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: {
                if shouldFail { throw FakeError.denied }
                return nil
            },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "Hello.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Hello.") {}
        try await eventually { speech.readingState == .idle }
        #expect(speech.readingState == .idle)
        #expect(synth.spokenChunks.isEmpty)

        shouldFail = false
        speech.read(markdown: "Hello.", id: "msg-2", groupID: "chat-1", accountRef: "acct-1", sourceText: "Hello.") {}
        try await eventually { speech.readingState == .playing }
        #expect(speech.readingState == .playing)
    }

    @Test func microphoneExclusionBlocksStartAndResumeWhileActive() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var micActive = true
        let center = NotificationCenter()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { micActive },
            notificationCenter: center
        )

        // Cannot start while microphone is active
        speech.read(markdown: "Blocked.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Blocked.") {}
        #expect(speech.readingState == .idle)

        // Start when mic is free, then mic takes over and pauses Read Aloud
        micActive = false
        speech.read(markdown: "Allowed.", id: "msg-2", groupID: "chat-1", accountRef: "acct-1", sourceText: "Allowed.") {}
        try await eventually { speech.readingState == .playing }
        #expect(speech.readingState == .playing)

        micActive = true
        center.post(name: .voiceAudioWillBeginActiveUse, object: nil)
        try await eventually { speech.readingState == .paused }
        #expect(speech.readingState == .paused)
        #expect(!speech.resumeReading())
        #expect(!speech.resumeReading(isExternal: true))

        micActive = false
        #expect(speech.resumeReading())
        #expect(speech.readingState == .playing)
    }

    @Test func voiceAudioHandoffClearsPendingVoiceLoadWhenReadAloudStarts() async throws {
        let center = NotificationCenter()
        let coordinator = ConversationVoicePlaybackCoordinator(
            preparePlayer: { _ in throw CancellationError() },
            acquireSession: { nil },
            releaseSession: { _ in },
            notificationCenter: center
        )
        let key = VoicePlaybackItemKey(messageIdHex: "m1", attachmentID: "a1")
        let item = MessageMediaAttachment(id: "a1", reference: nil, fileName: "v.m4a", mediaType: "audio/mp4", dim: nil, localData: nil)
        let loader = ConversationMediaLoader { _ in
            try await parkUntilCancelled()
            return Data()
        }
        coordinator.togglePlayback(key: key, item: item, loader: loader)
        #expect(coordinator.isLoading(key))

        center.post(name: .readAloudWillBeginPlayback, object: nil)
        try await eventually { !coordinator.isLoading(key) }
        #expect(!coordinator.isLoading(key))
    }

    @Test func expiredSourceRetiresAtChunkBoundary() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var currentTime = Date(timeIntervalSince1970: 1000)
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            now: { currentTime },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "First. Second.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1",
                    sourceText: "First. Second.", expiresAt: 1010) {}
        try await eventually { speech.readingState == .playing }
        let firstToken = try #require(synth.spokenChunks.first?.token)
        currentTime = Date(timeIntervalSince1970: 1011)
        synth.simulateFinish(token: firstToken)
        #expect(speech.readingState == .idle)
        #expect(speech.readingID == nil)
    }

    @Test func findTimelineMessageStatusDistinguishesNotFoundFromInconclusive() throws {
        let emptyLastPage = TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false)
        let notFound = try MarmotClient.findTimelineMessageStatus(messageIdHex: "missing") { _, _, _ in emptyLastPage }
        guard case .notFound = notFound else {
            Issue.record("Expected .notFound")
            return
        }

        let fullPage = TimelinePageFfi(messages: [timelineRecord(messageIdHex: "other", timelineAt: 1)], hasMoreBefore: true, hasMoreAfter: false)
        let inconclusive = try MarmotClient.findTimelineMessageStatus(messageIdHex: "older", maxPages: 1) { _, _, _ in fullPage }
        guard case .inconclusive = inconclusive else {
            Issue.record("Expected .inconclusive")
            return
        }
    }

    @Test func pauseReleasesAudioSessionLeaseAndResumeReacquiresAfterInterruption() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let sessionSpy = AudioSessionSpy()
        var acquireCount = 0
        var releaseCount = 0
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: {
                acquireCount += 1
                return try VoiceAudioSession.configureForPlayback(sessionSpy)
            },
            releaseAudioSession: { lease in
                guard let lease else { return }
                releaseCount += 1
                VoiceAudioSession.deactivate(lease)
            },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )
        defer { speech.stopReading() }

        speech.read(markdown: "First. Second.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "First. Second.") {}
        try await eventually { speech.readingState == .playing }
        #expect(acquireCount == 1)
        #expect(releaseCount == 0)
        #expect(sessionSpy.activeCalls.map(\.active) == [true])

        speech.handleAudioInterruption(type: .began)
        #expect(speech.readingState == .paused)
        #expect(releaseCount == 1)
        #expect(sessionSpy.activeCalls.map(\.active) == [true, false])
        #expect(sessionSpy.activeCalls.last?.options == [.notifyOthersOnDeactivation])

        speech.handleAudioInterruption(type: .ended)
        #expect(speech.readingState == .paused)
        #expect(releaseCount == 1)

        #expect(speech.resumeReading())
        #expect(speech.readingState == .playing)
        #expect(acquireCount == 2)
        #expect(sessionSpy.activeCalls.map(\.active) == [true, false, true])
    }

    @Test func routeDisconnectionDuringPreparingPausesBeforeSpeechStarts() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false },
            isMicrophoneActive: { false },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "Do not blast through speaker.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1",
                    sourceText: "Do not blast through speaker.") {}
        #expect(speech.readingState == .preparing)
        speech.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        #expect(speech.readingState == .paused)

        try await eventually { !speech.readingChunks.isEmpty }
        #expect(speech.readingState == .paused)
        #expect(synth.spokenChunks.isEmpty)
    }

    @Test func lockScreenSentenceSkipObeysAppLockExpiryAndBoundaryMetadata() async throws {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        var locked = true
        var currentTime = Date(timeIntervalSince1970: 1000)
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { locked },
            isMicrophoneActive: { false },
            now: { currentTime },
            notificationCenter: NotificationCenter()
        )

        speech.read(markdown: "One. Two.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1",
                    sourceText: "One. Two.", expiresAt: 1010) {}
        try await eventually { speech.readingState == .playing }
        let sessionID = try #require(speech.readingSessionID)

        let startMetadata = try #require(remote.publishedMetadata.last)
        #expect(startMetadata.canNext)
        #expect(!startMetadata.canPrevious)

        // Blocked while App Lock requires unlock
        #expect(speech.handleRemoteCommand(.nextSentence, sessionID: sessionID) == .commandFailed)
        #expect(speech.currentChunkIndex == 0)

        // Allowed once unlocked
        locked = false
        #expect(speech.handleRemoteCommand(.nextSentence, sessionID: sessionID) == .success)
        #expect(speech.currentChunkIndex == 1)
        let endMetadata = try #require(remote.publishedMetadata.last)
        #expect(!endMetadata.canNext)
        #expect(endMetadata.canPrevious)

        // Retires if source expired while paused
        #expect(speech.pauseReading())
        currentTime = Date(timeIntervalSince1970: 1011)
        #expect(speech.handleRemoteCommand(.previousSentence, sessionID: sessionID) == .commandFailed)
        #expect(speech.readingState == .idle)
    }

    @Test func sourceValidationRetiresOnDeletedInvalidatedEditedOrRemovedProjection() {
        let source = ReadAloudSessionSource(messageID: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Hello")

        let intact = timelineRecord(messageIdHex: "msg-1", plaintext: "Hello", timelineAt: 1)
        #expect(!ReadAloudSourceValidation.shouldRetire(for: intact, source: source))

        let deleted = timelineRecord(messageIdHex: "msg-1", plaintext: "Hello", timelineAt: 1, deleted: true)
        #expect(ReadAloudSourceValidation.shouldRetire(for: deleted, source: source))

        let invalidated = timelineRecord(messageIdHex: "msg-1", plaintext: "Hello", timelineAt: 1, invalidationStatus: "revoked")
        #expect(ReadAloudSourceValidation.shouldRetire(for: invalidated, source: source))

        let edited = timelineRecord(messageIdHex: "msg-1", plaintext: "Edited", timelineAt: 1)
        #expect(ReadAloudSourceValidation.shouldRetire(for: edited, source: source))

        let unrelatedDeleted = timelineRecord(messageIdHex: "msg-other", plaintext: "Hello", timelineAt: 2, deleted: true)
        #expect(!ReadAloudSourceValidation.shouldRetire(
            for: [.upsert(trigger: .messageDeleted, message: unrelatedDeleted)],
            source: source
        ))
        #expect(ReadAloudSourceValidation.shouldRetire(
            for: [.upsert(trigger: .messageDeleted, message: deleted)],
            source: source
        ))
        #expect(ReadAloudSourceValidation.shouldRetire(
            for: [.remove(messageIdHex: "msg-1", reason: .pruned)],
            source: source
        ))
        #expect(!ReadAloudSourceValidation.shouldRetire(
            for: [.remove(messageIdHex: "msg-1", reason: .noLongerMatchesQuery)],
            source: source
        ))
    }

    @Test func videoPlaybackAudioSessionCoordinatesForwardAndReverseHandoffsAndStop() async throws {
        final class PausingPlayerSpy: AVPlayer {
            var simulatedStatus: AVPlayer.TimeControlStatus = .paused
            private(set) var statusReadCount = 0
            private(set) var pauseCount = 0

            override var timeControlStatus: AVPlayer.TimeControlStatus {
                statusReadCount += 1
                return simulatedStatus
            }

            override func pause() {
                pauseCount += 1
                simulatedStatus = .paused
                super.pause()
            }
        }

        let center = NotificationCenter()
        let sessionSpy = AudioSessionSpy()
        var acquireCount = 0
        var releaseCount = 0
        var voiceActiveNotifications = 0
        let observer = center.addObserver(forName: .voiceAudioWillBeginActiveUse, object: nil, queue: nil) { _ in
            voiceActiveNotifications += 1
        }
        defer { center.removeObserver(observer) }

        let videoSession = ObservableVideoPlaybackAudioSession(
            notificationCenter: center,
            acquireSession: {
                acquireCount += 1
                return try VoiceAudioSession.configureForVideoPlayback(sessionSpy)
            },
            releaseSession: { lease in
                guard let lease else { return }
                releaseCount += 1
                VoiceAudioSession.deactivate(lease)
            }
        )
        defer { videoSession.stop() }

        let player = PausingPlayerSpy()
        videoSession.attach(to: player)
        // Drain the initial `.paused` KVO callback before acquiring the test lease.
        try await eventually { player.statusReadCount >= 1 }

        // Video starting posts .voiceAudioWillBeginActiveUse and acquires a playback lease
        player.simulatedStatus = .playing
        videoSession.sync(to: .playing)
        #expect(voiceActiveNotifications == 1)
        #expect(acquireCount == 1)
        #expect(releaseCount == 0)
        #expect(player.pauseCount == 0)
        #expect(sessionSpy.activeCalls.map(\.active) == [true])

        // Reverse handoff: Read Aloud starting synchronously pauses the player and releases the lease
        center.post(name: .readAloudWillBeginPlayback, object: nil)
        #expect(player.pauseCount == 1)
        #expect(releaseCount == 1)
        #expect(sessionSpy.activeCalls.map(\.active) == [true, false])

        // Re-acquiring on play and closing the preview releases the lease cleanly
        player.simulatedStatus = .playing
        videoSession.sync(to: .playing)
        #expect(acquireCount == 2)
        videoSession.stop()
        #expect(releaseCount == 2)
        #expect(sessionSpy.activeCalls.map(\.active) == [true, false, true, false])
    }

    @Test func cameraMicrophoneExclusionStaleStopCallbackLeavesNewTokenActive() async throws {
        var activeTokens: Set<UUID> = []
        let gate = CameraMicrophoneExclusionGate(
            beginUse: {
                let token = UUID()
                activeTokens.insert(token)
                return token
            },
            endUse: { token in
                guard let token else { return }
                activeTokens.remove(token)
            }
        )

        // First open acquires token A
        gate.acquire()
        #expect(activeTokens.count == 1)
        let firstToken = try #require(activeTokens.first)

        // Closing queues stop: token A stays active until stop completion fires
        let releaseFirst = gate.takeReleaseOnStop()
        #expect(activeTokens == [firstToken])

        // Reopening before the old stop completes acquires token B
        gate.acquire()
        #expect(activeTokens.count == 2)
        let secondToken = try #require(activeTokens.first(where: { $0 != firstToken }))

        // Old stop completion fires: releases only token A and leaves token B active
        releaseFirst()
        try await eventually { !activeTokens.contains(firstToken) }
        #expect(activeTokens == [secondToken])

        // Closing second session releases token B
        let releaseSecond = gate.takeReleaseOnStop()
        #expect(activeTokens == [secondToken])
        releaseSecond()
        try await eventually { activeTokens.isEmpty }
        #expect(activeTokens.isEmpty)
    }
}
