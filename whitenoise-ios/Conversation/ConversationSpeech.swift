import AVFoundation
import Foundation
import MarmotKit
import MediaPlayer
import Observation
import Speech
import SwiftUI

nonisolated enum MessageSpeechAction: String, Hashable {
    case read, pause, resume, stop, transcribe, transcribing, show, hide, copy

    var title: LocalizedStringKey {
        switch self {
        case .read: "Read Aloud"
        case .pause: "Pause"
        case .resume: "Resume"
        case .stop: "Stop Reading"
        case .transcribe: "Transcribe"
        case .transcribing: "Transcribing…"
        case .show: "Show Transcript"
        case .hide: "Hide Transcript"
        case .copy: "Copy Transcript"
        }
    }

    var symbol: String {
        switch self {
        case .read: "speaker.wave.2"
        case .pause: "pause.fill"
        case .resume: "play.fill"
        case .stop: "stop.fill"
        case .transcribe, .show: "text.bubble"
        case .transcribing: "waveform"
        case .hide: "text.bubble.fill"
        case .copy: "doc.on.doc"
        }
    }
}

nonisolated enum VoiceTranscriptDisplay: Equatable {
    case transcribing
    case text(String)
    case checkFailed
}

nonisolated enum MessageSpeechPresentation {
    static func hasBlankText(_ record: AppMessageRecordFfi) -> Bool {
        !ContentSanitizer.hasNonWhitespaceText(record.plaintext)
    }

    static func receivedAudio(for record: AppMessageRecordFfi, myAccountID: String?, media: [MessageMediaAttachment]) -> MessageMediaAttachment? {
        guard !MessageOwnership.isMine(direction: record.direction, sender: record.sender, myAccountId: myAccountID),
              media.count == 1, let audio = media.first, audio.kind == .audio, audio.rejectionKind == nil else { return nil }
        return audio
    }

    static func textActions(for record: AppMessageRecordFfi, myAccountID: String?, standaloneEmoji: @autoclosure () -> Bool,
                            hasSpokenText: @autoclosure () -> Bool) -> [MessageSpeechAction] {
        guard !MessageOwnership.isMine(direction: record.direction, sender: record.sender, myAccountId: myAccountID), !hasBlankText(record) else { return [] }
        switch MessageSemantics.classify(record) {
        case .chat, .reply, .media:
            guard SharedLocationText.location(from: record.plaintext) == nil,
                  RemoteGiphyMedia.parse(wireText: record.plaintext) == nil else { return [] }
            return !standaloneEmoji() && hasSpokenText() ? [.read] : []
        default: return []
        }
    }

    static func voiceActions(for record: AppMessageRecordFfi, isTranscribing: Bool, transcriptVisible: Bool?, supportsTranscription: Bool) -> [MessageSpeechAction] {
        if isTranscribing { return [.transcribing] }
        if let transcriptVisible { return transcriptVisible ? [.hide, .copy] : [.show] }
        return supportsTranscription && hasBlankText(record) ? [.transcribe] : []
    }
}

enum VoiceTranscriptionIssue: Error {
    case needsDownload, empty, tooLarge, checkFailed, missingModel

    var message: String {
        switch self {
        case .needsDownload: L10n.string("Download the recording before transcribing it.")
        case .empty, .checkFailed: L10n.string("Couldn’t transcribe this recording.")
        case .tooLarge: L10n.string("This recording is too large to transcribe.")
        case .missingModel: L10n.string("No on-device speech model is available for this language.")
        }
    }
}

enum VoiceTranscriptionCheck {
    static func retained(_ lookup: Result<AttachmentLocalTargetFfi, VoiceTranscriptionIssue>,
                         recording: ConversationSpeech.Recording, media: MessageMediaAttachment?) -> Bool? {
        guard recording.matches(media) else { return false }
        switch lookup {
        case .success(let target): return target == recording.target
        case .failure(.checkFailed): return nil
        case .failure: return false
        }
    }

    static func availability<Source>(of recording: Result<Source, VoiceTranscriptionIssue>,
                                     hasInstalledModel: Bool) -> Result<Source, VoiceTranscriptionIssue> {
        recording.flatMap { hasInstalledModel ? .success($0) : .failure(.missingModel) }
    }
}

/// The navigation stack owns speech so a profile push leaves transcription
/// running and popping past a covered conversation cancels transcription, while
/// an explicitly started Read Aloud session persists across chat navigation and
/// background playback until stopped, retired, or the stack is dismantled.
struct ConversationSpeechSession<Route: Equatable>: ViewModifier {
    let speech: ConversationSpeech
    let route: Route
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .environment(speech)
            .background { SpeechSessionLifetime(speech: speech).frame(width: 0, height: 0) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { speech.resetConversationScopedState() }
            }
            .onChange(of: route) { speech.resetConversationScopedState() }
    }
}

/// A full-screen cover can hide the stack without removing it. End speech
/// when SwiftUI dismantles the stack, including while a detail covers the chat.
private struct SpeechSessionLifetime: UIViewRepresentable {
    let speech: ConversationSpeech

    func makeCoordinator() -> ConversationSpeech { speech }
    func makeUIView(context: Context) -> UIView { UIView(frame: .zero) }
    func updateUIView(_ view: UIView, context: Context) {}
    static func dismantleUIView(_ view: UIView, coordinator: ConversationSpeech) { coordinator.reset() }
}

@Observable @MainActor
final class ConversationSpeech: NSObject {
    struct Route: Equatable {
        let groupID: String
        let modelID: ObjectIdentifier?
        let account: String?
        let runtimeGeneration: Int
    }

    struct Scope: Equatable {
        let route: Route
        let revision: Int
    }

    struct RetentionCheck: Equatable {
        let scope: Scope
        let publication: UUID?
    }

    private var lastPublication: UUID?
    func retentionCheck(in scope: Scope) -> RetentionCheck {
        RetentionCheck(scope: scope, publication: lastPublication)
    }

    struct Recording: Equatable {
        let displayID: String
        let target: AttachmentLocalTargetFfi

        func matches(_ media: MessageMediaAttachment?) -> Bool {
            guard let media, media.id == displayID else { return false }
            if let direct = media.localTarget { return direct == target }
            return media.sourceHint == AttachmentSourceHint(messageID: target.messageIdHex, slot: target.attachmentIndex)
        }
    }

    struct Transcript {
        var scope: Scope
        let recording: Recording
        let text: String
        var visible = true
        var verified = true

        func isVerified(in current: Scope) -> Bool { verified && scope == current }

        func display(in current: Scope) -> VoiceTranscriptDisplay? {
            guard visible, scope == current else { return nil }
            return verified ? .text(text) : .checkFailed
        }

        func revalidated(held: Bool?, in current: Scope) -> Self? {
            guard held != false, scope.route == current.route else { return nil }
            var next = self
            next.verified = held == true
            next.scope = current
            return next
        }
    }

    private(set) var readingSource: ReadAloudSessionSource?
    var readingID: String? { readingSource?.messageID }
    var readingGroupID: String? { readingSource?.groupID }
    var readingAccountRef: String? { readingSource?.accountRef }
    private(set) var readingState: ReadAloudPlaybackState = .idle
    private(set) var readingChunks: [ReadAloudChunk] = []
    private(set) var currentChunkIndex = 0
    private(set) var readingProgress = 0.0
    private(set) var readingSessionID: UUID?
    private var recognizingID: String?
    private var verifyingID: String?
    var transcribingID: String? { recognizingID ?? verifyingID }
    private(set) var transcripts: [String: Transcript] = [:]
    struct VoiceRequest: Equatable {
        let scope: Scope
        let messageID: String
        let attachmentID: String?
        let target: AttachmentLocalTargetFfi?
        let sourceHint: AttachmentSourceHint?
    }

    var checkedVoice: (request: VoiceRequest, result: Result<LocalVoiceAttachment, VoiceTranscriptionIssue>)?
    private var transcribingRecording: Recording?
    @ObservationIgnored private var readingPreparation: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var currentChunkToken: UUID?
    @ObservationIgnored private var totalReadingUTF16Length = 0
    @ObservationIgnored private var audioSessionLease: VoiceAudioSession.Lease?
    @ObservationIgnored private let synthesizer: any ReadAloudSpeechSynthesizing
    @ObservationIgnored private let remoteControls: any ReadAloudRemoteControlling
    @ObservationIgnored private let acquireAudioSession: @MainActor () throws -> VoiceAudioSession.Lease?
    @ObservationIgnored private let releaseAudioSession: @MainActor (VoiceAudioSession.Lease?) -> Void
    @ObservationIgnored private var requiresUnlockForExternalResume: () -> Bool
    @ObservationIgnored private let isMicrophoneActive: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private var notificationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var transcription: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?

    init(
        synthesizer: (any ReadAloudSpeechSynthesizing)? = nil,
        remoteControls: (any ReadAloudRemoteControlling)? = nil,
        acquireAudioSession: @escaping @MainActor () throws -> VoiceAudioSession.Lease? = {
            try VoiceAudioSession.configureForPlayback()
        },
        releaseAudioSession: @escaping @MainActor (VoiceAudioSession.Lease?) -> Void = { lease in
            VoiceAudioSession.deactivate(lease)
        },
        requiresUnlockForExternalResume: @escaping () -> Bool = { false },
        isMicrophoneActive: @escaping @MainActor () -> Bool = { ReadAloudAudioExclusion.isMicrophoneActive },
        now: @escaping () -> Date = { Date() },
        notificationCenter: NotificationCenter = .default
    ) {
        self.synthesizer = synthesizer ?? AVReadAloudSpeechSynthesizer()
        self.remoteControls = remoteControls ?? SystemReadAloudRemoteController()
        self.acquireAudioSession = acquireAudioSession
        self.releaseAudioSession = releaseAudioSession
        self.requiresUnlockForExternalResume = requiresUnlockForExternalResume
        self.isMicrophoneActive = isMicrophoneActive
        self.now = now
        self.notificationCenter = notificationCenter
        super.init()
        bindSynthesizerCallbacks()
        registerAudioObservers()
    }

    deinit {
        for observer in notificationObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    func configureExternalResumePolicy(_ policy: @escaping () -> Bool) {
        requiresUnlockForExternalResume = policy
    }

    private func bindSynthesizerCallbacks() {
        synthesizer.onWillSpeakRange = { [weak self] token, range in
            self?.handleWillSpeakRange(token: token, range: range)
        }
        synthesizer.onDidFinishChunk = { [weak self] token in
            self?.handleDidFinishChunk(token: token)
        }
        synthesizer.onDidCancelChunk = { [weak self] token in
            self?.handleDidCancelChunk(token: token)
        }
    }

    private func registerAudioObservers() {
        let center = notificationCenter
        notificationObservers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                Task { @MainActor [weak self] in
                    self?.handleAudioInterruption(type: type)
                }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                Task { @MainActor [weak self] in
                    self?.handleAudioRouteChange(reason: reason)
                }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: .voiceAudioWillBeginActiveUse, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleVoiceAudioDidStart()
                }
            }
        )
    }

    private var isSourceExpired: Bool {
        guard let expiresAt = readingSource?.expiresAt else { return false }
        return now().timeIntervalSince1970 >= TimeInterval(expiresAt)
    }

    private func scheduleExpiryRetirement(sessionID: UUID, expiresAt: UInt64?) {
        expiryTask?.cancel()
        expiryTask = nil
        guard let expiresAt else { return }
        let remaining = TimeInterval(expiresAt) - now().timeIntervalSince1970
        guard remaining > 0 else {
            stopReading()
            return
        }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self, self.readingSessionID == sessionID else { return }
            if self.isSourceExpired {
                self.stopReading()
            }
        }
    }

    func read(markdown: String, id: String, groupID: String? = nil, accountRef: String? = nil,
              sourceText: String, expiresAt: UInt64? = nil, timelineAt: UInt64? = nil,
              onEmpty: @escaping () -> Void) {
        stopReading()
        guard !isMicrophoneActive() else { return }
        if let expiresAt, now().timeIntervalSince1970 >= TimeInterval(expiresAt) { return }
        let sessionID = UUID()
        readingSessionID = sessionID
        readingSource = ReadAloudSessionSource(
            messageID: id,
            groupID: groupID,
            accountRef: accountRef,
            sourceText: sourceText,
            expiresAt: expiresAt,
            timelineAt: timelineAt
        )
        readingState = .preparing
        scheduleExpiryRetirement(sessionID: sessionID, expiresAt: expiresAt)
        readingPreparation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let prepared = await Self.prepareReading(markdown)
            guard !Task.isCancelled, let self, self.readingSessionID == sessionID else { return }
            readingPreparation = nil
            guard !self.isSourceExpired else {
                stopReading()
                return
            }
            let chunks = ReadAloudChunker.chunks(for: prepared.text)
            guard !chunks.isEmpty else {
                stopReading()
                onEmpty()
                return
            }
            readingChunks = chunks
            currentChunkIndex = 0
            totalReadingUTF16Length = chunks.reduce(0) { $0 + $1.utf16Length }
            if readingState == .paused {
                remoteControls.activate(sessionID: sessionID) { [weak self] commandSessionID, command in
                    guard let self else { return .noSuchContent }
                    return self.handleRemoteCommand(command, sessionID: commandSessionID)
                }
                publishNowPlayingMetadata()
            } else {
                beginPlaybackSession(sessionID: sessionID)
            }
        }
    }

    private func beginPlaybackSession(sessionID: UUID) {
        guard readingSessionID == sessionID,
              readingChunks.indices.contains(currentChunkIndex),
              !isMicrophoneActive(),
              !isSourceExpired else {
            stopReading()
            return
        }
        notificationCenter.post(name: .readAloudWillBeginPlayback, object: nil)
        if audioSessionLease == nil {
            do {
                audioSessionLease = try acquireAudioSession()
            } catch {
                stopReading()
                return
            }
        }
        remoteControls.activate(sessionID: sessionID) { [weak self] commandSessionID, command in
            guard let self else { return .noSuchContent }
            return self.handleRemoteCommand(command, sessionID: commandSessionID)
        }
        readingState = .playing
        speakCurrentChunk()
        publishNowPlayingMetadata()
    }

    private func speakCurrentChunk() {
        guard !isSourceExpired else {
            stopReading()
            return
        }
        guard readingChunks.indices.contains(currentChunkIndex) else {
            stopReading()
            return
        }
        let token = UUID()
        currentChunkToken = token
        synthesizer.speak(readingChunks[currentChunkIndex].text, token: token)
    }

    private func publishNowPlayingMetadata() {
        guard readingState == .playing || readingState == .paused, !readingChunks.isEmpty else { return }
        let canNext = readingChunks.indices.contains(currentChunkIndex + 1)
        let canPrevious = currentChunkIndex > 0
        remoteControls.update(metadata: .generic(
            isPlaying: readingState == .playing,
            canNext: canNext,
            canPrevious: canPrevious
        ))
    }

    @discardableResult
    func pauseReading() -> Bool {
        guard readingState == .playing || readingState == .preparing else { return false }
        if readingState == .playing {
            _ = synthesizer.pause()
        }
        releaseAudioSession(audioSessionLease)
        audioSessionLease = nil
        readingState = .paused
        publishNowPlayingMetadata()
        return true
    }

    @discardableResult
    func resumeReading(isExternal: Bool = false) -> Bool {
        guard readingState == .paused, readingSessionID != nil else { return false }
        guard !isSourceExpired else {
            stopReading()
            return false
        }
        guard !isMicrophoneActive() else { return false }
        if isExternal, requiresUnlockForExternalResume() {
            return false
        }
        if readingChunks.isEmpty {
            readingState = .preparing
            return true
        }
        guard readingChunks.indices.contains(currentChunkIndex) else { return false }
        notificationCenter.post(name: .readAloudWillBeginPlayback, object: nil)
        if audioSessionLease == nil {
            do {
                audioSessionLease = try acquireAudioSession()
            } catch {
                stopReading()
                return false
            }
        }
        readingState = .playing
        if currentChunkToken == nil || !synthesizer.continueSpeaking() {
            speakCurrentChunk()
        }
        publishNowPlayingMetadata()
        return true
    }

    @discardableResult
    func nextSentence(isExternal: Bool = false) -> Bool {
        guard readingSessionID != nil else { return false }
        guard !isSourceExpired else {
            stopReading()
            return false
        }
        if isExternal, requiresUnlockForExternalResume() {
            return false
        }
        guard readingChunks.indices.contains(currentChunkIndex + 1) else { return false }
        if readingState == .playing, isMicrophoneActive() {
            return false
        }
        currentChunkToken = nil
        synthesizer.stop()
        currentChunkIndex += 1
        readingProgress = Double(readingChunks[currentChunkIndex].startOffsetUTF16) / Double(max(1, totalReadingUTF16Length))
        if readingState == .playing {
            speakCurrentChunk()
        }
        publishNowPlayingMetadata()
        return true
    }

    @discardableResult
    func previousSentence(isExternal: Bool = false) -> Bool {
        guard readingSessionID != nil else { return false }
        guard !isSourceExpired else {
            stopReading()
            return false
        }
        if isExternal, requiresUnlockForExternalResume() {
            return false
        }
        guard currentChunkIndex > 0 else { return false }
        if readingState == .playing, isMicrophoneActive() {
            return false
        }
        currentChunkToken = nil
        synthesizer.stop()
        currentChunkIndex -= 1
        readingProgress = Double(readingChunks[currentChunkIndex].startOffsetUTF16) / Double(max(1, totalReadingUTF16Length))
        if readingState == .playing {
            speakCurrentChunk()
        }
        publishNowPlayingMetadata()
        return true
    }

    func handleRemoteCommand(_ command: ReadAloudRemoteCommand, sessionID: UUID) -> MPRemoteCommandHandlerStatus {
        guard let activeSessionID = readingSessionID, activeSessionID == sessionID,
              readingState != .idle else {
            return .noSuchContent
        }
        switch command {
        case .play:
            return resumeReading(isExternal: true) ? .success : .commandFailed
        case .pause:
            return pauseReading() ? .success : .commandFailed
        case .togglePlayPause:
            if readingState == .playing {
                return pauseReading() ? .success : .commandFailed
            }
            return resumeReading(isExternal: true) ? .success : .commandFailed
        case .stop:
            stopReading()
            return .success
        case .nextSentence:
            return nextSentence(isExternal: true) ? .success : .commandFailed
        case .previousSentence:
            return previousSentence(isExternal: true) ? .success : .commandFailed
        }
    }

    func handleAudioInterruption(type: AVAudioSession.InterruptionType) {
        guard type == .began else { return }
        if readingState == .playing || readingState == .preparing {
            pauseReading()
        }
    }

    func handleAudioRouteChange(reason: AVAudioSession.RouteChangeReason) {
        guard reason == .oldDeviceUnavailable else { return }
        if readingState == .playing || readingState == .preparing {
            pauseReading()
        }
    }

    private func handleVoiceAudioDidStart() {
        if readingState == .playing || readingState == .preparing {
            pauseReading()
        }
    }

    @concurrent
    nonisolated private static func prepareReading(_ markdown: String) async -> (text: String, length: Int) {
        let text = (try? AttributedString(markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))).map { String($0.characters) } ?? markdown
        let spoken = ContentSanitizer.textRun(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return (spoken, spoken.utf16.count)
    }

    func stopReading() {
        readingPreparation?.cancel()
        readingPreparation = nil
        expiryTask?.cancel()
        expiryTask = nil
        currentChunkToken = nil
        // Idle stops (for example, starting a new read) must not tear down controls that were never published.
        if readingState != .idle {
            remoteControls.deactivate()
        }
        readingSessionID = nil
        synthesizer.stop()
        releaseAudioSession(audioSessionLease)
        audioSessionLease = nil
        readingSource = nil
        readingChunks = []
        currentChunkIndex = 0
        totalReadingUTF16Length = 0
        readingState = .idle
        readingProgress = 0
    }

    private func handleWillSpeakRange(token: UUID, range: NSRange) {
        guard currentChunkToken == token,
              readingChunks.indices.contains(currentChunkIndex),
              totalReadingUTF16Length > 0 else { return }
        let chunk = readingChunks[currentChunkIndex]
        let spokenInChunk = min(NSMaxRange(range), chunk.utf16Length)
        let progress = Double(chunk.startOffsetUTF16 + spokenInChunk) / Double(totalReadingUTF16Length)
        readingProgress = max(readingProgress, progress)
    }

    private func handleDidFinishChunk(token: UUID) {
        guard currentChunkToken == token else { return }
        currentChunkToken = nil
        guard !isSourceExpired else {
            stopReading()
            return
        }
        let nextIndex = currentChunkIndex + 1
        if readingChunks.indices.contains(nextIndex) {
            currentChunkIndex = nextIndex
            readingProgress = Double(readingChunks[nextIndex].startOffsetUTF16) / Double(max(1, totalReadingUTF16Length))
            if readingState == .playing {
                speakCurrentChunk()
            }
            publishNowPlayingMetadata()
        } else {
            stopReading()
        }
    }

    private func handleDidCancelChunk(token: UUID) {
        guard currentChunkToken == token else { return }
        stopReading()
    }

    func transcribe(id: String, recording: Recording, scope: Scope, data: @escaping () async throws -> Data,
                    isCurrent: @escaping () -> Bool, onError: @escaping () -> Void) {
        guard #available(iOS 26, *), transcribingID == nil else { return }
        let request = UUID()
        requestID = request
        recognizingID = id
        transcribingRecording = recording
        transcription = Task {
            defer {
                if requestID == request {
                    recognizingID = nil
                    transcribingRecording = nil
                    transcription = nil
                    requestID = nil
                }
            }
            do {
                let bytes = try await data()
                try Task.checkCancellation()
                let text = try await LocalVoiceRecognition.transcript(data: bytes)
                try Task.checkCancellation()
                guard requestID == request, isCurrent() else { return }
                stageTranscript(text, id: id, recording: recording, scope: scope)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, requestID == request { onError() }
            }
        }
    }

    /// Keep recognized words hidden until a check of their original slot completes.
    /// Publication wakes the check even if the attachment revision changed during recognition.
    func stageTranscript(_ text: String, id: String, recording: Recording, scope: Scope) {
        transcripts[id] = Transcript(scope: scope, recording: recording, text: text, verified: false)
        verifyingID = id
        lastPublication = UUID()
    }

    /// A revised attachment presentation immediately hides derived text. Restore
    /// only recordings whose original slots are still held in the opening route.
    func revalidate(in scope: Scope, isHeld: (String, Recording) async -> Bool?) async {
        if let running = requestID, let transcribingID, let transcribingRecording,
           await isHeld(transcribingID, transcribingRecording) == false,
           !Task.isCancelled, requestID == running {
            cancelTranscription()
        }
        for (id, transcript) in transcripts where !transcript.isVerified(in: scope) {
            guard !Task.isCancelled else { return }
            let held = transcript.scope.route == scope.route ? await isHeld(id, transcript.recording) : false
            guard !Task.isCancelled else { return }
            guard let current = transcripts[id], current.recording == transcript.recording,
                  current.scope == transcript.scope || current.scope == scope else { continue }
            updateRetention(held, id: id, recording: transcript.recording, scope: scope)
        }
    }

    func updateRetention(_ held: Bool?, id: String, recording: Recording, scope: Scope, wasVerified: Bool = false) {
        guard let transcript = transcripts[id], transcript.recording == recording else { return }
        // An overlapping check can verify this recording while the lookup is suspended.
        if held == nil, !wasVerified, transcript.isVerified(in: scope) { return }
        transcripts[id] = transcript.revalidated(held: held, in: scope)
        if verifyingID == id { verifyingID = nil }
    }

    func setTranscriptVisible(_ visible: Bool, id: String) {
        transcripts[id]?.visible = visible
    }

    enum LoadedText: Equatable {
        case text(String)
        case removed
        case notLoaded
    }

    func prune(groupID: String? = nil, currentText: (String) -> LoadedText, audioMatches: (String, Recording) -> Bool) {
        if let readingSource,
           groupID == nil || readingSource.groupID == nil || readingSource.groupID == groupID {
            switch currentText(readingSource.messageID) {
            case .removed:
                stopReading()
            case .text(let text) where text != readingSource.sourceText:
                stopReading()
            case .text, .notLoaded:
                break
            }
        }
        if let transcribingID, let transcribingRecording, !audioMatches(transcribingID, transcribingRecording) { cancelTranscription() }
        let removed = transcripts.compactMap { id, value in audioMatches(id, value.recording) ? nil : id }
        for id in removed {
            transcripts.removeValue(forKey: id)
            if verifyingID == id { verifyingID = nil }
        }
    }

    func retireReadingIfAccountChanged(currentAccount: String?) {
        guard let readingSource, let sourceAccount = readingSource.accountRef else {
            if currentAccount == nil { stopReading() }
            return
        }
        if currentAccount != sourceAccount {
            stopReading()
        }
    }

    private func cancelTranscription() {
        requestID = nil
        transcription?.cancel()
        transcription = nil
        recognizingID = nil
        transcribingRecording = nil
    }

    func resetConversationScopedState() {
        cancelTranscription()
        verifyingID = nil
        transcripts.removeAll()
        checkedVoice = nil
    }

    func reset() {
        stopReading()
        resetConversationScopedState()
    }
}

@available(iOS 26, *)
nonisolated enum LocalVoiceRecognition {
    static func recognizer() async -> DictationRecognizer? {
        await DictationRecognizer.resolve(Locale.preferredLanguages, installedOnly: true)
    }

    static func transcript(data: Data) async throws -> String {
        guard let recognizer = await recognizer(),
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [recognizer.module])
        else { throw AttachmentReadError.unavailable }
        let input = try VoiceTranscriptionInput(data: data, format: format)
        let buffers = AsyncThrowingStream(unfolding: { try await input.next() })
        let analyzer = SpeechAnalyzer(modules: [recognizer.module])
        return try await withTaskCancellationHandler {
            async let transcript = finalizedText(from: recognizer)
            do {
                try Task.checkCancellation()
                guard let end = try await analyzer.analyzeSequence(buffers) else { throw AttachmentReadError.unavailable }
                try await analyzer.finalizeAndFinish(through: end)
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
            return try await transcript
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func finalizedText(from recognizer: DictationRecognizer) async throws -> String {
        var segments: [String] = []
        for try await (text, isFinal) in recognizer.results() {
            try Task.checkCancellation()
            if isFinal { segments.append(text) }
        }
        let text = segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AttachmentReadError.unavailable }
        return text
    }
}

/// A reference to bytes already held for this attachment. Neither checking
/// availability nor reading the original slot can admit a download or retry.
@MainActor
struct LocalVoiceAttachment {
    private let account: String
    private let group: String
    private let client: MarmotClient
    let target: AttachmentLocalTargetFfi

    static func validateSize(_ byteCount: UInt64) throws {
        guard byteCount > 0 else { throw VoiceTranscriptionIssue.empty }
        guard byteCount <= MessageMediaAttachment.audioAnalysisByteLimit else { throw VoiceTranscriptionIssue.tooLarge }
    }

    static func check(_ media: MessageMediaAttachment, group: String, app: AppState) async -> Result<Self, VoiceTranscriptionIssue> {
        do {
            guard let source = try await resolve(media, group: group, app: app) else { return .failure(.needsDownload) }
            return .success(source)
        } catch let issue as VoiceTranscriptionIssue {
            return .failure(issue)
        } catch {
            return .failure(.checkFailed)
        }
    }

    private static func resolve(_ media: MessageMediaAttachment, group: String, app: AppState) async throws -> Self? {
        guard let account = app.activeAccountRef else { return nil }
        let client = try app.currentMarmotClient()
        let target: AttachmentLocalTargetFfi
        if let original = media.localTarget {
            target = original
        } else if let hint = media.sourceHint {
            guard let resolved = try await client.findAttachmentTarget(accountRef: account, groupID: group, hint: hint) else { return nil }
            target = resolved
        } else {
            return nil
        }
        let source = Self(account: account, group: group, client: client, target: target)
        return try await source.isAvailable(in: app) ? source : nil
    }

    private func isAvailable(in app: AppState) async throws -> Bool {
        guard app.client === client, app.activeAccountRef == account else { return false }
        let assets = try await client.marmot.attachmentLocalAssets(accountRef: account, groupIdHex: group, targets: [target])
        guard !Task.isCancelled, app.client === client, app.activeAccountRef == account else { throw CancellationError() }
        guard let asset = assets.first, asset.reference != nil else { return false }
        try Self.validateSize(asset.byteCount)
        return true
    }

    func data(in app: AppState) async throws -> Data {
        guard app.activeAccountRef == account, app.client === client,
              let data = try await client.attachmentData(accountRef: account, groupID: group, target: target,
                                                         previewByteLimit: MessageMediaAttachment.audioAnalysisByteLimit),
              !Task.isCancelled, app.activeAccountRef == account, app.client === client else {
            throw AttachmentReadError.unavailable
        }
        return data
    }
}

struct MessageReadingProgress: View {
    let speech: ConversationSpeech

    var body: some View {
        HStack(spacing: 12) {
            Button {
                if speech.readingState == .paused {
                    speech.resumeReading()
                } else {
                    speech.pauseReading()
                }
            } label: {
                Image(systemName: speech.readingState == .paused ? "play.fill" : "pause.fill")
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(speech.readingState == .paused ? L10n.string("Resume") : L10n.string("Pause"))

            ProgressView(value: speech.readingProgress)
                .progressViewStyle(.linear)
                .tint(MessageBubblePalette.receivedForeground.opacity(0.75))
                .accessibilityLabel("Read Aloud")
                .accessibilityValue(speech.readingProgress.formatted(.percent.precision(.fractionLength(0))))

            Button {
                speech.stopReading()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string("Stop Reading"))
        }
    }
}
