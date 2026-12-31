import AVFoundation
import Foundation
import MarmotKit
import MediaPlayer
import NaturalLanguage

extension Notification.Name {
    static let readAloudWillBeginPlayback = Notification.Name("whitenoise.readAloudWillBeginPlayback")
    static let voiceAudioWillBeginActiveUse = Notification.Name("whitenoise.voiceAudioWillBeginActiveUse")
}

/// Tracks active microphone ownership (voice recording and dictation) so
/// Read Aloud pauses on start and cannot start or resume until the mic is free.
@MainActor
enum ReadAloudAudioExclusion {
    private static var activeMicrophoneTokens: Set<UUID> = []

    static var isMicrophoneActive: Bool {
        !activeMicrophoneTokens.isEmpty
    }

    @discardableResult
    static func beginMicrophoneUse(notificationCenter: NotificationCenter = .default) -> UUID {
        let token = UUID()
        activeMicrophoneTokens.insert(token)
        notificationCenter.post(name: .voiceAudioWillBeginActiveUse, object: nil)
        return token
    }

    static func endMicrophoneUse(_ token: UUID?) {
        guard let token else { return }
        activeMicrophoneTokens.remove(token)
    }
}

/// Coordinates a single owner's microphone exclusion token across async stop
/// callbacks so a stale stop completion never releases a newer session's token.
@MainActor
final class CameraMicrophoneExclusionGate {
    private nonisolated(unsafe) var activeToken: UUID?
    private let beginUse: @MainActor () -> UUID
    private let endUse: @MainActor (UUID?) -> Void

    init(
        beginUse: @escaping @MainActor () -> UUID = { ReadAloudAudioExclusion.beginMicrophoneUse() },
        endUse: @escaping @MainActor (UUID?) -> Void = { ReadAloudAudioExclusion.endMicrophoneUse($0) }
    ) {
        self.beginUse = beginUse
        self.endUse = endUse
    }

    nonisolated deinit {
        if let token = activeToken {
            let endUse = self.endUse
            Task { @MainActor in
                endUse(token)
            }
        }
    }

    func acquire() {
        guard activeToken == nil else { return }
        activeToken = beginUse()
    }

    func releaseImmediately() {
        let token = activeToken
        activeToken = nil
        endUse(token)
    }

    func takeReleaseOnStop() -> @Sendable () -> Void {
        let token = activeToken
        activeToken = nil
        let endUse = self.endUse
        return {
            guard let token else { return }
            Task { @MainActor in
                endUse(token)
            }
        }
    }
}

nonisolated struct ReadAloudChunk: Equatable, Sendable {
    let text: String
    let startOffsetUTF16: Int
    let utf16Length: Int
}

nonisolated enum ReadAloudChunker {
    static let maxChunkUTF16Length = 400

    static func chunks(for text: String, maxUTF16Length: Int = maxChunkUTF16Length) -> [ReadAloudChunk] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxUTF16Length > 0 else { return [] }

        let sentenceTokenizer = NLTokenizer(unit: .sentence)
        sentenceTokenizer.string = trimmed

        var rawPieces: [String] = []
        sentenceTokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let piece = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                rawPieces.append(piece)
            }
            return true
        }
        if rawPieces.isEmpty {
            rawPieces = [trimmed]
        }

        var result: [ReadAloudChunk] = []
        var offset = 0
        for piece in rawPieces {
            for subpiece in splitIfNeeded(piece, maxUTF16Length: maxUTF16Length) {
                let length = subpiece.utf16.count
                guard length > 0 else { continue }
                result.append(ReadAloudChunk(text: subpiece, startOffsetUTF16: offset, utf16Length: length))
                offset += length
            }
        }
        return result
    }

    private static func splitIfNeeded(_ text: String, maxUTF16Length: Int) -> [String] {
        guard text.utf16.count > maxUTF16Length else { return [text] }

        let wordTokenizer = NLTokenizer(unit: .word)
        wordTokenizer.string = text
        var wordRanges: [Range<String.Index>] = []
        wordTokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            wordRanges.append(range)
            return true
        }

        var pieces: [String] = []
        var currentStart = text.startIndex
        var lastGoodEnd = text.startIndex

        for range in wordRanges {
            let candidateLength = text[currentStart..<range.upperBound].utf16.count
            if candidateLength <= maxUTF16Length {
                lastGoodEnd = range.upperBound
            } else {
                if lastGoodEnd > currentStart {
                    let slice = String(text[currentStart..<lastGoodEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !slice.isEmpty { pieces.append(slice) }
                    currentStart = lastGoodEnd
                    lastGoodEnd = range.upperBound
                }
                if text[currentStart..<range.upperBound].utf16.count > maxUTF16Length {
                    let forced = forceSplit(String(text[currentStart..<range.upperBound]), maxUTF16Length: maxUTF16Length)
                    pieces.append(contentsOf: forced)
                    currentStart = range.upperBound
                    lastGoodEnd = range.upperBound
                }
            }
        }

        if currentStart < text.endIndex {
            let tail = String(text[currentStart..<text.endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                if tail.utf16.count <= maxUTF16Length {
                    pieces.append(tail)
                } else {
                    pieces.append(contentsOf: forceSplit(tail, maxUTF16Length: maxUTF16Length))
                }
            }
        }
        return pieces
    }

    private static func forceSplit(_ text: String, maxUTF16Length: Int) -> [String] {
        var pieces: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            var end = start
            var count = 0
            while end < text.endIndex {
                let next = text.index(after: end)
                let charLen = text[end..<next].utf16.count
                if count + charLen > maxUTF16Length, end > start { break }
                count += charLen
                end = next
            }
            let slice = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty { pieces.append(slice) }
            start = end
        }
        return pieces
    }
}

nonisolated enum ReadAloudPlaybackState: Equatable, Sendable {
    case idle
    case preparing
    case playing
    case paused
}

nonisolated struct ReadAloudSessionSource: Equatable, Sendable {
    let messageID: String
    let groupID: String?
    let accountRef: String?
    let sourceText: String
    let expiresAt: UInt64?
    let timelineAt: UInt64?

    init(
        messageID: String,
        groupID: String?,
        accountRef: String?,
        sourceText: String,
        expiresAt: UInt64? = nil,
        timelineAt: UInt64? = nil
    ) {
        self.messageID = messageID
        self.groupID = groupID
        self.accountRef = accountRef
        self.sourceText = sourceText
        self.expiresAt = expiresAt
        self.timelineAt = timelineAt
    }
}

nonisolated enum ReadAloudSourceValidation {
    static func shouldRetire(for record: TimelineMessageRecordFfi, source: ReadAloudSessionSource) -> Bool {
        record.deleted || record.invalidationStatus != nil || record.plaintext != source.sourceText
    }

    static func shouldRetire(for changes: [TimelineMessageChangeFfi], source: ReadAloudSessionSource) -> Bool {
        for change in changes {
            switch change {
            case .remove(let messageIdHex, let reason):
                if messageIdHex.caseInsensitiveCompare(source.messageID) == .orderedSame {
                    switch reason {
                    case .invalidated, .cleared, .pruned:
                        return true
                    case .noLongerMatchesQuery:
                        break
                    }
                }
            case .upsert(_, let message):
                if message.messageIdHex.caseInsensitiveCompare(source.messageID) == .orderedSame,
                   shouldRetire(for: message, source: source) {
                    return true
                }
            }
        }
        return false
    }
}

nonisolated struct ReadAloudNowPlayingMetadata: Equatable, Sendable {
    let title: String
    let artist: String
    let isPlaying: Bool
    let canNext: Bool
    let canPrevious: Bool

    // No duration or elapsed time: sentence progress is not a time, so a fake
    // scale would show a meaningless lock-screen bar.
    static func generic(isPlaying: Bool, canNext: Bool = false, canPrevious: Bool = false) -> Self {
        Self(
            title: L10n.string("Read Aloud"),
            artist: L10n.string("White Noise"),
            isPlaying: isPlaying,
            canNext: canNext,
            canPrevious: canPrevious
        )
    }
}

nonisolated enum ReadAloudRemoteCommand: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case stop
    case nextSentence
    case previousSentence
}

@MainActor
protocol ReadAloudSpeechSynthesizing: AnyObject {
    var onWillSpeakRange: ((UUID, NSRange) -> Void)? { get set }
    var onDidFinishChunk: ((UUID) -> Void)? { get set }
    var onDidCancelChunk: ((UUID) -> Void)? { get set }

    func speak(_ text: String, token: UUID)
    func pause() -> Bool
    func continueSpeaking() -> Bool
    func stop()
}

@MainActor
final class AVReadAloudSpeechSynthesizer: NSObject, ReadAloudSpeechSynthesizing, AVSpeechSynthesizerDelegate {
    var onWillSpeakRange: ((UUID, NSRange) -> Void)?
    var onDidFinishChunk: ((UUID) -> Void)?
    var onDidCancelChunk: ((UUID) -> Void)?

    private var synthesizer: AVSpeechSynthesizer?
    private var utteranceTokens: [ObjectIdentifier: UUID] = [:]

    func speak(_ text: String, token: UUID) {
        let speaker = synthesizer ?? makeSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utteranceTokens[ObjectIdentifier(utterance)] = token
        speaker.speak(utterance)
    }

    func pause() -> Bool {
        synthesizer?.pauseSpeaking(at: .immediate) ?? false
    }

    func continueSpeaking() -> Bool {
        synthesizer?.continueSpeaking() ?? false
    }

    func stop() {
        utteranceTokens.removeAll()
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
    }

    private func makeSynthesizer() -> AVSpeechSynthesizer {
        let speaker = AVSpeechSynthesizer()
        speaker.usesApplicationAudioSession = true
        speaker.delegate = self
        synthesizer = speaker
        return speaker
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                        willSpeakRangeOfSpeechString range: NSRange,
                                        utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let token = utteranceTokens[id] else { return }
            onWillSpeakRange?(token, range)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let token = utteranceTokens.removeValue(forKey: id) else { return }
            onDidFinishChunk?(token)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let token = utteranceTokens.removeValue(forKey: id) else { return }
            onDidCancelChunk?(token)
        }
    }
}

@MainActor
protocol ReadAloudRemoteControlling: AnyObject {
    func activate(sessionID: UUID, handler: @escaping (UUID, ReadAloudRemoteCommand) -> MPRemoteCommandHandlerStatus)
    func update(metadata: ReadAloudNowPlayingMetadata)
    func deactivate()
}

@MainActor
final class SystemReadAloudRemoteController: ReadAloudRemoteControlling {
    private var activeSessionID: UUID?
    private var commandHandler: ((UUID, ReadAloudRemoteCommand) -> MPRemoteCommandHandlerStatus)?
    private var targets: [(MPRemoteCommand, Any)] = []

    func activate(sessionID: UUID, handler: @escaping (UUID, ReadAloudRemoteCommand) -> MPRemoteCommandHandlerStatus) {
        deactivate()
        activeSessionID = sessionID
        commandHandler = handler

        let center = MPRemoteCommandCenter.shared()
        disableUnusedCommands(center)

        register(center.playCommand, sessionID: sessionID, commandType: .play)
        register(center.pauseCommand, sessionID: sessionID, commandType: .pause)
        register(center.togglePlayPauseCommand, sessionID: sessionID, commandType: .togglePlayPause)
        register(center.stopCommand, sessionID: sessionID, commandType: .stop)
        register(center.nextTrackCommand, sessionID: sessionID, commandType: .nextSentence)
        register(center.previousTrackCommand, sessionID: sessionID, commandType: .previousSentence)
    }

    func update(metadata: ReadAloudNowPlayingMetadata) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: metadata.title,
            MPMediaItemPropertyArtist: metadata.artist,
            MPNowPlayingInfoPropertyPlaybackRate: metadata.isPlaying ? 1.0 : 0.0
        ]
        MPNowPlayingInfoCenter.default().playbackState = metadata.isPlaying ? .playing : .paused
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = metadata.canNext
        center.previousTrackCommand.isEnabled = metadata.canPrevious
    }

    func deactivate() {
        activeSessionID = nil
        commandHandler = nil
        for (command, token) in targets {
            command.removeTarget(token)
            command.isEnabled = false
        }
        targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func register(_ command: MPRemoteCommand, sessionID: UUID, commandType: ReadAloudRemoteCommand) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            guard let self, self.activeSessionID == sessionID, let handler = self.commandHandler else {
                return .noSuchContent
            }
            return handler(sessionID, commandType)
        }
        targets.append((command, target))
    }

    private func disableUnusedCommands(_ center: MPRemoteCommandCenter) {
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
    }
}
