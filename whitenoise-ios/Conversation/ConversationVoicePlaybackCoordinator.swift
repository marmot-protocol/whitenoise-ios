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

/// Identifies a single audio attachment slot within a conversation timeline, or
/// a voice draft in the composer, which has no message yet.
nonisolated struct VoicePlaybackItemKey: Hashable, Sendable {
    let messageIdHex: String?
    let attachmentID: String

    static func draft(_ attachmentID: String) -> Self {
        Self(messageIdHex: nil, attachmentID: attachmentID)
    }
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
    static func allowsAutoplay(
        allowsAutomaticMediaLoads: Bool,
        hasLocalData: Bool,
        allowsAttachmentScope: Bool
    ) -> Bool {
        guard allowsAttachmentScope else { return false }
        return allowsAutomaticMediaLoads || hasLocalData
    }

    static func isEligibleAudio(_ item: MessageMediaAttachment, status: MessageStatus) -> Bool {
        item.kind == .audio
            && item.rejectionKind == nil
            && item.rejectionMessage == nil
            && !MessageMediaUploadPresentation.isUploading(item, status: status)
    }

    /// Projects a timeline message record into an autoplay row.
    /// Ordinary chat activity (kind-9 messages, polls, thread replies) stays in
    /// the content projection so consecutive voice notes chain and non-voice
    /// messages break the chain; deleted/hidden/blocked/non-chat rows are skipped.
    static func row(
        for record: AppMessageRecordFfi,
        status: MessageStatus,
        isDeleted: Bool,
        isHidden: Bool,
        isBlockedAuthor: Bool,
        mediaItems: [MessageMediaAttachment]
    ) -> (row: VoiceAutoplayRow, eligibleAudio: [MessageMediaAttachment]) {
        if isDeleted || isHidden || isBlockedAuthor || !MessageSemantics.isChatActivity(record) {
            return (VoiceAutoplayRow(messageIdHex: record.messageIdHex, kind: .skippable), [])
        }
        let eligible = mediaItems.filter { isEligibleAudio($0, status: status) }
        return (
            VoiceAutoplayRow(
                messageIdHex: record.messageIdHex,
                kind: .content(audioAttachmentIDs: eligible.map(\.id))
            ),
            eligible
        )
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
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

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

/// Single playback owner for a screen's voice notes: the messages and the draft of
/// a conversation (#1538), or its reported messages.
/// Ensures only one voice note plays at a time, advances to the next adjacent
/// eligible voice note strictly on natural completion, and stops/cancels cleanly
/// on manual pause/stop, replacement, source removal, or chat/account/runtime changes.
@MainActor
@Observable
final class ConversationVoicePlaybackCoordinator {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {
        if let readAloudObserver {
            notificationCenter.removeObserver(readAloudObserver)
        }
    }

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
    @ObservationIgnored private var activeAttachmentGeneration: UInt64 = 0
    @ObservationIgnored private var activePlayer: (any VoiceNoteAudioPlaying)?
    @ObservationIgnored private var activeAttachment: MessageMediaAttachment?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var audioSessionLease: VoiceAudioSession.Lease?
    @ObservationIgnored private var currentScopeProvider: (() -> VoicePlaybackScope?)?
    @ObservationIgnored private var nextTargetResolver: ((VoicePlaybackItemKey) -> VoicePlaybackAutoplayTarget?)?

    @ObservationIgnored private let preparePlayer: (Data) async throws -> any VoiceNoteAudioPlaying
    @ObservationIgnored private let acquireSession: () throws -> VoiceAudioSession.Lease?
    @ObservationIgnored private let releaseSession: (VoiceAudioSession.Lease?) -> Void
    @ObservationIgnored private nonisolated(unsafe) var readAloudObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) let notificationCenter: NotificationCenter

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
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.preparePlayer = preparePlayer
        self.acquireSession = acquireSession
        self.releaseSession = releaseSession
        self.notificationCenter = notificationCenter
        self.readAloudObserver = notificationCenter.addObserver(
            forName: .readAloudWillBeginPlayback,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pause()
            }
        }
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
        nextTarget: @escaping (VoicePlaybackItemKey) -> VoicePlaybackAutoplayTarget?
    ) {
        currentScopeProvider = currentScope
        nextTargetResolver = nextTarget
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
        guard let messageIdHex = activeKey?.messageIdHex, !presentMessageIDs.contains(messageIdHex) else { return }
        stop()
    }

    /// Revalidates that the active MDK-backed attachment is still retained locally
    /// (for example after "Remove download" in Message Info) and stops playback if removed.
    func reconcileActiveAttachmentAvailability(
        isRetained: @escaping (MessageMediaAttachment) async -> Bool
    ) async {
        guard !isLoading, activePlayer != nil, let attachment = activeAttachment, attachment.localData == nil else {
            return
        }
        // Fence by active-attachment identity (not playbackToken) so pausing or resuming
        // while the lookup is in flight cannot bypass stopping a removed download.
        let generation = activeAttachmentGeneration
        let retained = await isRetained(attachment)
        guard activeAttachmentGeneration == generation else { return }
        if !retained {
            stop()
        }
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
        activePlayer?.rate = activeRate
        if isPlaying {
            _ = activePlayer?.play()
            activePlayer?.rate = activeRate
        }
    }

    /// The composer shows no speed control, so a draft plays at normal speed.
    private var activeRate: Float {
        activeKey?.messageIdHex == nil ? 1 : currentSpeed
    }

    func pause() {
        guard activeKey != nil else { return }
        // Invalidate any pending completion/autoplay callback from the paused run.
        playbackToken &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        progressTask?.cancel()
        progressTask = nil
        activePlayer?.pause()
        isPlaying = false
        if activePlayer == nil {
            activeKey = nil
        }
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
        activeAttachment = nil
        activeAttachmentGeneration &+= 1
        activeKey = nil
        isPlaying = false
        isLoading = false
        releaseActiveAudioSession()
    }

    /// Stops `key` if it is what plays, or is about to.
    func stop(_ key: VoicePlaybackItemKey) {
        if activeKey == key { stop() }
    }

    /// Stops playback and clears view-bound callbacks so leaving a conversation
    /// cannot retain the view or its timeline state.
    func teardown() {
        stop()
        currentScopeProvider = nil
        nextTargetResolver = nil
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
        activeAttachment = item
        activeAttachmentGeneration &+= 1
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
                self.activePlayer = player
                self.beginPlaying(player, key: key, token: token, scope: startingScope, demand: demand)
            } catch {
                if Task.isCancelled || !self.isCurrent(token: token, scope: startingScope) { return }
                self.failPlayback(for: key, token: token, demand: demand)
            }
        }
    }

    private func resumeActivePlayer(_ player: any VoiceNoteAudioPlaying, key: VoicePlaybackItemKey) {
        let startingScope = currentScopeProvider?() ?? scope
        playbackToken &+= 1
        let token = playbackToken
        beginPlaying(player, key: key, token: token, scope: startingScope, demand: .explicit)
    }

    private func beginPlaying(
        _ player: any VoiceNoteAudioPlaying,
        key: VoicePlaybackItemKey,
        token: UInt64,
        scope expectedScope: VoicePlaybackScope?,
        demand: AttachmentDemand
    ) {
        guard isCurrent(token: token, scope: expectedScope) else {
            player.stop()
            return
        }
        do {
            NotificationCenter.default.post(name: .voiceAudioWillBeginActiveUse, object: nil)
            releaseActiveAudioSession()
            audioSessionLease = try acquireSession()
        } catch {
            failPlayback(for: key, token: token, demand: demand)
            return
        }

        if player.currentTime >= player.duration {
            player.currentTime = 0
        }
        player.rate = activeRate
        player.onNaturalFinish = { [weak self] successfully in
            self?.handleNaturalCompletion(
                token: token,
                completedKey: key,
                expectedScope: expectedScope,
                successfully: successfully
            )
        }
        guard player.play() else {
            failPlayback(for: key, token: token, demand: demand)
            return
        }
        player.rate = activeRate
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
        // `pause()` and `stop()` both bump `playbackToken`, so a matching token
        // guarantees this run was neither paused nor stopped even if the progress
        // loop observed `!player.isPlaying` right before `onNaturalFinish` fired.
        guard isCurrent(token: token, scope: expectedScope),
              activeKey == completedKey
        else { return }

        progressTask?.cancel()
        progressTask = nil
        activePlayer?.onNaturalFinish = nil
        activePlayer = nil
        activeAttachment = nil
        activeAttachmentGeneration &+= 1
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

        // Autoplay handoffs must honor MDK's automatic audio download policy
        // rather than escalating to an explicit download job.
        startLoadingAndPlaying(
            key: nextTarget.key,
            item: nextTarget.item,
            loader: nextTarget.loader,
            demand: .automatic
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
                    // Interrupted or externally paused playback retains the player and position
                    // so the user can resume. Autoplay chains only from `onNaturalFinish`.
                    self.isPlaying = false
                    self.progressTask = nil
                    self.releaseActiveAudioSession()
                    return
                }
            }
        }
    }

    private func failPlayback(for key: VoicePlaybackItemKey, token: UInt64, demand: AttachmentDemand) {
        guard playbackToken == token else { return }
        progressTask?.cancel()
        progressTask = nil
        activePlayer?.onNaturalFinish = nil
        activePlayer?.stop()
        activePlayer = nil
        activeAttachment = nil
        activeAttachmentGeneration &+= 1
        isPlaying = false
        isLoading = false
        if demand.failureOffersRetry {
            failedKeys.insert(key)
        } else {
            activeKey = nil
        }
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
