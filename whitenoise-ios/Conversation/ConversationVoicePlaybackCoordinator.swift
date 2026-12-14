import AVFoundation
import Foundation
import MarmotKit
import Observation
import SwiftUI

/// Identifies the owning conversation context for voice-note playback.
/// Any change to account, conversation, or runtime generation invalidates
/// active playback and prevents late completion callbacks from advancing.
nonisolated struct VoicePlaybackScope: Equatable, Sendable {
    let accountRef: String?
    let groupIdHex: String
    let runtimeGeneration: Int
}

/// Identifies a single audio attachment slot within a conversation timeline.
nonisolated struct VoicePlaybackItemKey: Hashable, Sendable {
    let messageIdHex: String
    let attachmentID: String
}

/// Minimal timeline projection consumed by `VoiceNoteAutoplayPolicy`.
nonisolated struct VoiceAutoplayRow: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Skipped without breaking consecutive playback (system rows, deleted or hidden rows).
        case skippable
        /// Ordinary visible content row; empty `audioAttachmentIDs` stops consecutive playback.
        case content(audioAttachmentIDs: [String])
    }

    let messageIdHex: String
    let kind: Kind
}

/// Pure policy determining which voice note (if any) follows a naturally completed one.
/// Mirrors Android's `ConversationVoiceAutoplayChain.kt`: evaluates current timeline
/// order at completion, skips non-visible/system rows, and stops at ordinary content
/// rows or when the completed row is no longer present.
nonisolated enum VoiceNoteAutoplayPolicy {
    static func isEligibleAudio(_ item: MessageMediaAttachment, status: MessageStatus) -> Bool {
        item.kind == .audio
            && item.rejectionKind == nil
            && item.rejectionMessage == nil
            && !MessageMediaUploadPresentation.isUploading(item, status: status)
    }

    static func nextTarget(
        after completed: VoicePlaybackItemKey,
        in rows: [VoiceAutoplayRow]
    ) -> VoicePlaybackItemKey? {
        guard let completedIndex = rows.firstIndex(where: { $0.messageIdHex == completed.messageIdHex }) else {
            return nil
        }

        if case .content(let audioIDs) = rows[completedIndex].kind,
           let slotIndex = audioIDs.firstIndex(of: completed.attachmentID),
           audioIDs.indices.contains(slotIndex + 1) {
            return VoicePlaybackItemKey(
                messageIdHex: completed.messageIdHex,
                attachmentID: audioIDs[slotIndex + 1]
            )
        }

        var nextIndex = completedIndex + 1
        while nextIndex < rows.count {
            switch rows[nextIndex].kind {
            case .skippable:
                nextIndex += 1
            case .content(let audioIDs):
                guard let nextAttachmentID = audioIDs.first else { return nil }
                return VoicePlaybackItemKey(
                    messageIdHex: rows[nextIndex].messageIdHex,
                    attachmentID: nextAttachmentID
                )
            }
        }
        return nil
    }
}

/// Playback handle abstraction so `ConversationVoicePlaybackCoordinator` can drive
/// real `AVAudioPlayer` instances in production and deterministic fakes in tests.
@MainActor
protocol VoiceNoteAudioPlaying: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    var rate: Float { get set }
    var onNaturalFinish: ((Bool) -> Void)? { get set }

    func play() -> Bool
    func pause()
    func stop()
}

@MainActor
final class AVVoiceNoteAudioPlayer: NSObject, VoiceNoteAudioPlaying, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    var onNaturalFinish: ((Bool) -> Void)?

    init(player: AVAudioPlayer) {
        self.player = player
        super.init()
        self.player.enableRate = true
        self.player.delegate = self
    }

    var duration: TimeInterval { player.duration }
    var currentTime: TimeInterval {
        get { player.currentTime }
        set { player.currentTime = newValue }
    }
    var isPlaying: Bool { player.isPlaying }
    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }

    func play() -> Bool {
        player.play()
    }

    func pause() {
        player.pause()
    }

    func stop() {
        player.delegate = nil
        player.stop()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.onNaturalFinish?(flag)
        }
    }
}

struct VoicePlaybackAutoplayTarget {
    let key: VoicePlaybackItemKey
    let item: MessageMediaAttachment
    let loader: ConversationMediaLoader
}

/// Single conversation-scoped playback owner for timeline voice notes (#1538).
/// Ensures only one voice note plays at a time, advances to the next adjacent
/// eligible voice note strictly on natural completion, and stops/cancels cleanly
/// on manual pause/stop, replacement, source removal, or chat/account/runtime changes.
@MainActor
@Observable
final class ConversationVoicePlaybackCoordinator {
    static let playbackSpeeds: [Float] = [1, 1.5, 2]

    private(set) var activeKey: VoicePlaybackItemKey?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var failedKeys: Set<VoicePlaybackItemKey> = []
    private(set) var progressByKey: [VoicePlaybackItemKey: CGFloat] = [:]
    private(set) var durationByKey: [VoicePlaybackItemKey: Double] = [:]
    private(set) var speedIndex = 0

    @ObservationIgnored private var scope: VoicePlaybackScope?
    @ObservationIgnored private var playbackToken: UInt64 = 0
    @ObservationIgnored private var activePlayer: (any VoiceNoteAudioPlaying)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var audioSessionLease: VoiceAudioSession.Lease?
    @ObservationIgnored private var currentScopeProvider: (() -> VoicePlaybackScope?)?
    @ObservationIgnored private var nextTargetResolver: ((VoicePlaybackItemKey) -> VoicePlaybackAutoplayTarget?)?
    @ObservationIgnored private var onMetadataResolved: ((VoicePlaybackItemKey, MessageMediaAttachment, Data, Double) -> Void)?

    @ObservationIgnored private let preparePlayer: (Data) async throws -> any VoiceNoteAudioPlaying
    @ObservationIgnored private let acquireSession: () throws -> VoiceAudioSession.Lease?
    @ObservationIgnored private let releaseSession: (VoiceAudioSession.Lease?) -> Void

    init(
        preparePlayer: @escaping (Data) async throws -> any VoiceNoteAudioPlaying = { data in
            let player = try await MessageAudioPlayerPreparer.preparedPlayer(from: data)
            return AVVoiceNoteAudioPlayer(player: player)
        },
        acquireSession: @escaping () throws -> VoiceAudioSession.Lease? = {
            try VoiceAudioSession.configureForPlayback()
        },
        releaseSession: @escaping (VoiceAudioSession.Lease?) -> Void = { lease in
            VoiceAudioSession.deactivate(lease)
        }
    ) {
        self.preparePlayer = preparePlayer
        self.acquireSession = acquireSession
        self.releaseSession = releaseSession
    }

    var currentSpeed: Float {
        Self.playbackSpeeds[speedIndex]
    }

    var speedLabel: String {
        switch currentSpeed {
        case 1: "1x"
        case 1.5: "1.5x"
        default: "2x"
        }
    }

    func isPlaying(_ key: VoicePlaybackItemKey) -> Bool {
        activeKey == key && isPlaying
    }

    func isLoading(_ key: VoicePlaybackItemKey) -> Bool {
        activeKey == key && isLoading
    }

    func didFail(_ key: VoicePlaybackItemKey) -> Bool {
        failedKeys.contains(key)
    }

    func progress(for key: VoicePlaybackItemKey) -> CGFloat {
        progressByKey[key] ?? 0
    }

    func duration(for key: VoicePlaybackItemKey) -> Double? {
        durationByKey[key]
    }

    func configure(
        scope: VoicePlaybackScope?,
        currentScope: @escaping () -> VoicePlaybackScope?,
        nextTarget: @escaping (VoicePlaybackItemKey) -> VoicePlaybackAutoplayTarget?,
        onMetadataResolved: ((VoicePlaybackItemKey, MessageMediaAttachment, Data, Double) -> Void)? = nil
    ) {
        currentScopeProvider = currentScope
        nextTargetResolver = nextTarget
        self.onMetadataResolved = onMetadataResolved
        reconcileScope(scope)
    }

    func reconcileScope(_ newScope: VoicePlaybackScope?) {
        guard scope != newScope else { return }
        stop()
        scope = newScope
        failedKeys.removeAll()
        progressByKey.removeAll()
        durationByKey.removeAll()
    }

    /// Stops playback if the currently active message was deleted or removed from the timeline.
    func reconcilePresentMessages(_ presentMessageIDs: Set<String>) {
        guard let activeKey, !presentMessageIDs.contains(activeKey.messageIdHex) else { return }
        stop()
    }

    func togglePlayback(
        key: VoicePlaybackItemKey,
        item: MessageMediaAttachment,
        loader: ConversationMediaLoader
    ) {
        if activeKey == key && isPlaying {
            pause()
            return
        }
        if activeKey == key, let activePlayer, !failedKeys.contains(key), !isLoading {
            resumeActivePlayer(activePlayer, key: key)
            return
        }
        startLoadingAndPlaying(
            key: key,
            item: item,
            loader: loader,
            demand: AttachmentDemand.userTap(afterFailure: failedKeys.contains(key))
        )
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % Self.playbackSpeeds.count
        activePlayer?.rate = currentSpeed
        if isPlaying {
            _ = activePlayer?.play()
            activePlayer?.rate = currentSpeed
        }
    }

    func pause() {
        guard activeKey != nil else { return }
        // Invalidate any pending completion/autoplay callback from the paused run.
        playbackToken &+= 1
        progressTask?.cancel()
        progressTask = nil
        activePlayer?.pause()
        isPlaying = false
        releaseActiveAudioSession()
    }

    func stop() {
        playbackToken &+= 1
        loadTask?.cancel()
        loadTask = nil
        progressTask?.cancel()
        progressTask = nil
        activePlayer?.onNaturalFinish = nil
        activePlayer?.stop()
        activePlayer = nil
        activeKey = nil
        isPlaying = false
        isLoading = false
        releaseActiveAudioSession()
    }

    private func startLoadingAndPlaying(
        key: VoicePlaybackItemKey,
        item: MessageMediaAttachment,
        loader: ConversationMediaLoader,
        demand: AttachmentDemand
    ) {
        let startingScope = currentScopeProvider?() ?? scope
        stop()
        scope = startingScope
        let token = playbackToken
        activeKey = key
        isLoading = true
        failedKeys.remove(key)

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.playbackToken == token {
                    self.isLoading = false
                    self.loadTask = nil
                }
            }
            do {
                let data = try await loader.data(for: item, demand: demand)
                guard AudioPlaybackLoadOutcome.resolve(isCancelled: Task.isCancelled) == .proceed,
                      self.isCurrent(token: token, scope: startingScope)
                else { return }

                let player = try await self.preparePlayer(data)
                guard AudioPlaybackLoadOutcome.resolve(isCancelled: Task.isCancelled) == .proceed,
                      self.isCurrent(token: token, scope: startingScope)
                else {
                    player.stop()
                    return
                }

                if player.duration.isFinite, player.duration > 0 {
                    self.durationByKey[key] = player.duration
                }
                self.onMetadataResolved?(key, item, data, player.duration)
                self.activePlayer = player
                self.beginPlaying(player, key: key, token: token, scope: startingScope)
            } catch {
                if Task.isCancelled || !self.isCurrent(token: token, scope: startingScope) { return }
                self.failPlayback(for: key, token: token)
            }
        }
    }

    private func resumeActivePlayer(_ player: any VoiceNoteAudioPlaying, key: VoicePlaybackItemKey) {
        let startingScope = currentScopeProvider?() ?? scope
        playbackToken &+= 1
        let token = playbackToken
        beginPlaying(player, key: key, token: token, scope: startingScope)
    }

    private func beginPlaying(
        _ player: any VoiceNoteAudioPlaying,
        key: VoicePlaybackItemKey,
        token: UInt64,
        scope expectedScope: VoicePlaybackScope?
    ) {
        guard isCurrent(token: token, scope: expectedScope) else {
            player.stop()
            return
        }
        do {
            releaseActiveAudioSession()
            audioSessionLease = try acquireSession()
        } catch {
            failPlayback(for: key, token: token)
            return
        }

        if player.currentTime >= player.duration {
            player.currentTime = 0
        }
        player.rate = currentSpeed
        player.onNaturalFinish = { [weak self] successfully in
            self?.handleNaturalCompletion(
                token: token,
                completedKey: key,
                expectedScope: expectedScope,
                successfully: successfully
            )
        }
        guard player.play() else {
            failPlayback(for: key, token: token)
            return
        }
        player.rate = currentSpeed
        failedKeys.remove(key)
        isPlaying = true
        startProgressLoop(for: key, token: token, expectedScope: expectedScope)
    }

    private func handleNaturalCompletion(
        token: UInt64,
        completedKey: VoicePlaybackItemKey,
        expectedScope: VoicePlaybackScope?,
        successfully: Bool
    ) {
        guard isCurrent(token: token, scope: expectedScope),
              activeKey == completedKey,
              isPlaying
        else { return }

        progressTask?.cancel()
        progressTask = nil
        activePlayer?.onNaturalFinish = nil
        activePlayer = nil
        isPlaying = false
        releaseActiveAudioSession()

        guard successfully else {
            activeKey = nil
            return
        }

        progressByKey[completedKey] = 0

        guard let nextTarget = nextTargetResolver?(completedKey),
              nextTarget.key != completedKey
        else {
            activeKey = nil
            return
        }

        startLoadingAndPlaying(
            key: nextTarget.key,
            item: nextTarget.item,
            loader: nextTarget.loader,
            demand: .explicit
        )
    }

    private func startProgressLoop(
        for key: VoicePlaybackItemKey,
        token: UInt64,
        expectedScope: VoicePlaybackScope?
    ) {
        progressTask?.cancel()
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self, !Task.isCancelled, self.isCurrent(token: token, scope: expectedScope) else { return }
                guard let player = self.activePlayer else { return }
                let duration = max(0.01, player.duration)
                let nextProgress = min(1, max(0, CGFloat(player.currentTime / duration)))
                self.progressByKey[key] = nextProgress
                if !player.isPlaying {
                    // Fallback if AVAudioPlayer finished between ticks before delegate delivery.
                    self.handleNaturalCompletion(
                        token: token,
                        completedKey: key,
                        expectedScope: expectedScope,
                        successfully: nextProgress >= 0.995
                    )
                    return
                }
            }
        }
    }

    private func failPlayback(for key: VoicePlaybackItemKey, token: UInt64) {
        guard playbackToken == token else { return }
        progressTask?.cancel()
        progressTask = nil
        activePlayer?.onNaturalFinish = nil
        activePlayer?.stop()
        activePlayer = nil
        isPlaying = false
        isLoading = false
        failedKeys.insert(key)
        releaseActiveAudioSession()
    }

    private func isCurrent(token: UInt64, scope expectedScope: VoicePlaybackScope?) -> Bool {
        guard playbackToken == token else { return false }
        if let currentScopeProvider {
            return currentScopeProvider() == expectedScope
        }
        return self.scope == expectedScope
    }

    private func releaseActiveAudioSession() {
        releaseSession(audioSessionLease)
        audioSessionLease = nil
    }
}

private struct VoicePlaybackCoordinatorKey: EnvironmentKey {
    static let defaultValue: ConversationVoicePlaybackCoordinator? = nil
}

extension EnvironmentValues {
    var voicePlaybackCoordinator: ConversationVoicePlaybackCoordinator? {
        get { self[VoicePlaybackCoordinatorKey.self] }
        set { self[VoicePlaybackCoordinatorKey.self] = newValue }
    }
}
