import AVFoundation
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
            requiresUnlockForExternalResume: { false }
        )

        let secretText = "Secret meeting at 9pm. Bring the key."
        speech.read(markdown: secretText, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: secretText) {
            Issue.record("Expected spoken text")
        }

        // Wait for async markdown preparation
        for _ in 0..<50 where speech.readingState != .playing {
            await Task.yield()
        }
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
        let firstToken = synth.spokenChunks[0].token
        synth.simulateFinish(token: firstToken)
        #expect(synth.spokenChunks.count == 2)
        #expect(synth.spokenChunks[1].text == "Bring the key.")
        #expect(speech.readingProgress > 0)

        // Finish second chunk -> retires cleanly
        synth.simulateFinish(token: synth.spokenChunks[1].token)
        #expect(speech.readingState == .idle)
        #expect(speech.readingID == nil)
        #expect(remote.deactivateCount == 1)
        #expect(releasedLease)
    }

    @Test func sourceLoadedStateRetiresOnlyWhenRemovedOrEdited() async {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false }
        )
        let text = "Keep reading this."
        speech.read(markdown: text, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: text) {}
        for _ in 0..<50 where speech.readingState != .playing {
            await Task.yield()
        }

        // Paged out of the loaded window: the source still exists, so keep reading.
        speech.prune(groupID: "chat-1", currentText: { _ in .notLoaded }, audioMatches: { _, _ in true })
        #expect(speech.readingState == .playing)

        // Edited to different text: retire.
        speech.prune(groupID: "chat-1", currentText: { _ in .text("Changed.") }, audioMatches: { _, _ in true })
        #expect(speech.readingState == .idle)
    }

    @Test func deletedSourceRetiresReading() async {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false }
        )
        let text = "Soon deleted."
        speech.read(markdown: text, id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: text) {}
        for _ in 0..<50 where speech.readingState != .playing {
            await Task.yield()
        }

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
            requiresUnlockForExternalResume: { locked }
        )

        speech.read(markdown: "First line. Second line.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "First line. Second line.") {}
        for _ in 0..<50 where speech.readingState != .playing {
            await Task.yield()
        }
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

    @Test func interruptionsRouteDisconnectAccountChangeAndSourceRemovalRetireOrPause() async {
        let synth = FakeReadAloudSynthesizer()
        let remote = FakeReadAloudRemoteControls()
        let speech = ConversationSpeech(
            synthesizer: synth,
            remoteControls: remote,
            acquireAudioSession: { nil },
            releaseAudioSession: { _ in },
            requiresUnlockForExternalResume: { false }
        )

        speech.read(markdown: "Hello world.", id: "msg-1", groupID: "chat-1", accountRef: "acct-1", sourceText: "Hello world.") {}
        for _ in 0..<50 where speech.readingState != .playing {
            await Task.yield()
        }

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
}
