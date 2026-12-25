import Foundation
import Synchronization
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct MessageRetentionSweepTests {

    @Test func sweepsOnlyInReadyPhaseWithLocalForegroundRuntime() {
        #expect(MessageRetentionSweepPolicy.canSweep(
            phase: .ready,
            canUseRuntimeForLocalForegroundWork: true
        ))
        #expect(!MessageRetentionSweepPolicy.canSweep(
            phase: .ready,
            canUseRuntimeForLocalForegroundWork: false
        ))
        #expect(!MessageRetentionSweepPolicy.canSweep(
            phase: .bootstrapping,
            canUseRuntimeForLocalForegroundWork: true
        ))
        #expect(!MessageRetentionSweepPolicy.canSweep(
            phase: .onboarding,
            canUseRuntimeForLocalForegroundWork: true
        ))
        #expect(!MessageRetentionSweepPolicy.canSweep(
            phase: .failed("boom"),
            canUseRuntimeForLocalForegroundWork: true
        ))
    }

    @Test func signedOutAccountsAreExcludedFromSweeps() {
        let accounts = [
            sweepTestAccount(label: "account-1", signedOut: false),
            sweepTestAccount(label: "account-2", signedOut: true),
            sweepTestAccount(label: "account-3", signedOut: false),
        ]
        #expect(MessageRetentionSweepPolicy.sweepAccountRefs(from: accounts) == ["account-1", "account-3"])
    }

    @Test func onlyRetentionEnabledGroupsAreSwept() {
        let retentionOn = sweepTestGroup(groupIdHex: String(repeating: "aa", count: 32), retentionSeconds: 30)
        let retentionOff = sweepTestGroup(groupIdHex: String(repeating: "bb", count: 32), retentionSeconds: 0)
        let longRetention = sweepTestGroup(groupIdHex: String(repeating: "cc", count: 32), retentionSeconds: 2_592_000)
        #expect(MessageRetentionSweepPolicy.sweepGroupIds(from: [retentionOn, retentionOff, longRetention]) == [
            retentionOn.groupIdHex,
            longRetention.groupIdHex,
        ])
        #expect(MessageRetentionSweepPolicy.sweepGroupIds(from: [retentionOff]).isEmpty)
    }

    @Test func duplicateGroupSnapshotsSweepOnce() {
        let group = sweepTestGroup(groupIdHex: String(repeating: "aa", count: 32), retentionSeconds: 30)
        #expect(MessageRetentionSweepPolicy.sweepGroupIds(from: [group, group]) == [group.groupIdHex])
    }

    @Test func sweepIntervalIsPositive() {
        #expect(MessageRetentionSweepPolicy.sweepIntervalNanoseconds > 0)
    }

    /// Cache eviction clears both decrypted stores for each plaintext hash
    /// resolved from Marmot's privacy-safe ciphertext-hash sweep report.
    @Test func cacheEvictionRemovesOnlyReportedPlaintextHashes() throws {
        let cachesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-sweep-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cachesDirectory) }

        let prunedReference = sweepTestReference(
            ciphertextSha256: String(repeating: "AB", count: 32),
            plaintextSha256: String(repeating: "a", count: 64)
        )
        let keptReference = sweepTestReference(
            ciphertextSha256: String(repeating: "cd", count: 32),
            plaintextSha256: String(repeating: "b", count: 64)
        )

        for reference in [prunedReference, keptReference] {
            let url = try #require(MessageMediaCache.cacheURL(for: reference, cachesDirectory: cachesDirectory))
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("plaintext".utf8).write(to: url)
        }
        let playbackDirectory = cachesDirectory
            .appendingPathComponent("EncryptedMediaPlayback", isDirectory: true)
        try FileManager.default.createDirectory(
            at: playbackDirectory,
            withIntermediateDirectories: true
        )
        let prunedPlaybackURL = playbackDirectory.appendingPathComponent("\(prunedReference.plaintextSha256).mp4")
        let keptPlaybackURL = playbackDirectory.appendingPathComponent("\(keptReference.plaintextSha256).mp4")
        try Data("pruned playback".utf8).write(to: prunedPlaybackURL)
        try Data("kept playback".utf8).write(to: keptPlaybackURL)

        let removed = MessageMediaCache.removeCachedData(
            forPlaintextHashes: [prunedReference.plaintextSha256.uppercased()],
            cachesDirectory: cachesDirectory
        )

        let prunedURL = try #require(MessageMediaCache.cacheURL(for: prunedReference, cachesDirectory: cachesDirectory))
        let keptURL = try #require(MessageMediaCache.cacheURL(for: keptReference, cachesDirectory: cachesDirectory))
        #expect(!FileManager.default.fileExists(atPath: prunedURL.path))
        #expect(FileManager.default.fileExists(atPath: keptURL.path))
        #expect(!FileManager.default.fileExists(atPath: prunedPlaybackURL.path))
        #expect(FileManager.default.fileExists(atPath: keptPlaybackURL.path))
        #expect(removed)
    }

    @Test func cacheEvictionReportsDirectoryReadFailures() throws {
        let cachesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-sweep-failure-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cachesDirectory) }
        try FileManager.default.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(
            to: cachesDirectory.appendingPathComponent("EncryptedMedia")
        )

        let removed = MessageMediaCache.removeCachedData(
            forPlaintextHashes: [String(repeating: "a", count: 64)],
            cachesDirectory: cachesDirectory
        )

        #expect(!removed)
    }

    /// MDK's record also has what it let go of while the app wasn't running.
    @Test func decryptedFilesGoOnceMDKLetGoOfAnAttachment() async throws {
        let caches = try DecryptedFiles()
        let read = Mutex<[String?]>([])
        func follow(_ page: AttachmentBodyRemovalPageFfi) async -> Bool {
            await MessageRetentionSweep.followMediaRemovals(
                of: [sweepTestAccount(label: "me", signedOut: false)], cachesDirectory: caches.directory
            ) { _, cursor in
                read.withLock { $0.append(cursor) }
                return page
            }
        }

        // Nothing says what happened before the first time.
        try caches.add()
        #expect(await follow(removalPage(next: "1", reset: true)))
        #expect(!caches.hasFiles)
        try caches.add()
        #expect(await follow(removalPage(next: "1")))
        #expect(caches.hasFiles)
        #expect(await follow(removalPage(1, next: "2")))
        #expect(!caches.hasFiles)
        #expect(await follow(removalPage(next: "2")))
        #expect(read.withLock { $0 } == [nil, "1", "1", "2"])
    }

    @Test func filesThatCannotBeRemovedAreTriedAgain() async throws {
        let caches = try DecryptedFiles()
        MessageMediaCache.saveRemovalCursors([hex("ee"): "1"], cachesDirectory: caches.directory)
        try caches.add()
        let read = Mutex<[String?]>([])
        func follow() async -> Bool {
            await MessageRetentionSweep.followMediaRemovals(
                of: [sweepTestAccount(label: "me", signedOut: false)], cachesDirectory: caches.directory
            ) { _, cursor in
                read.withLock { $0.append(cursor) }
                return removalPage(1, next: "2")
            }
        }

        try caches.setRemovable(false)
        #expect(await !follow())
        #expect(caches.hasFiles)
        try caches.setRemovable(true)
        #expect(await follow())
        #expect(!caches.hasFiles)
        #expect(read.withLock { $0 } == ["1", "1"])
    }

    @Test func everyPageOfEveryProfileIsFollowed() async throws {
        let caches = try DecryptedFiles()
        MessageMediaCache.saveRemovalCursors(
            [hex("a1"): "a", hex("b2"): "1", hex("d4"): "gone"], cachesDirectory: caches.directory)
        try caches.add()
        let accounts = [("closed", "a1"), ("open", "b2")].map {
            var account = sweepTestAccount(label: $0.0, signedOut: false)
            account.accountIdHex = hex($0.1)
            return account
        }

        #expect(await MessageRetentionSweep.followMediaRemovals(of: accounts, cachesDirectory: caches.directory) {
            account, cursor in
            guard account == "open" else { throw CancellationError() }
            return cursor == "1" ? removalPage(next: "2", hasMore: true) : removalPage(1, next: "3")
        })

        #expect(!caches.hasFiles)
        // A profile that couldn't be read starts over, and a removed one leaves nothing.
        #expect(MessageMediaCache.removalCursors(cachesDirectory: caches.directory) == [hex("b2"): "3"])
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    @MainActor func aDeletedMessageStartsAPassOverMDKsRecord() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Following MDK's removals did not complete", breaking: client)
            defer { watchdog.cancel() }
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let caches = try DecryptedFiles()
            let sleeper = ControlledSleeper()
            let state = AppState.test(
                client: client, retentionSweepSleep: { try await sleeper.sleep(.nanoseconds($0)) },
                mediaCachesDirectory: caches.directory)
            state.accountStore.accounts = [account]
            state.activeAccountRef = account.label
            state.setPhase(.ready)

            try caches.add()
            state.startRetentionSweeps()
            try await eventually { sleeper.sleepingCount == 1 }
            #expect(!caches.hasFiles)

            try caches.add()
            state.handleRuntimeEvent(messageDeleted, generation: try #require(state.runtimeEventsGeneration))
            try await eventually { sleeper.requestedDelays.count == 2 }
            // MDK has let go of nothing since the first pass.
            #expect(caches.hasFiles)
            await state.cancelRetentionSweeps()
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    @MainActor func aMessageDeletedDuringAPassStartsAnother() async throws {
        try await withTestClient { client in
            let caches = try DecryptedFiles()
            let sleeper = ControlledSleeper()
            let reads = Mutex(0)
            let reading = AsyncTestCheckpoint()
            let state = AppState.test(
                client: client, retentionSweepSleep: { try await sleeper.sleep(.nanoseconds($0)) },
                mediaCachesDirectory: caches.directory,
                readMediaRemovals: { _, _, _ in
                    if reads.withLock({ $0 += 1; return $0 }) == 1 { await reading.pause() }
                    return removalPage(next: "1")
                })
            state.accountStore.accounts = [sweepTestAccount(label: "me", signedOut: false)]
            state.activeAccountRef = "me"
            state.setPhase(.ready)

            state.startRetentionSweeps()
            await reading.waitUntilPaused()
            state.handleRuntimeEvent(messageDeleted, generation: try #require(state.runtimeEventsGeneration))
            await reading.release()
            try await eventually { sleeper.sleepingCount == 1 }
            #expect(reads.withLock { $0 } == 2)
            #expect(sleeper.requestedDelays.count == 1)
            await state.cancelRetentionSweeps()
        }
    }

    @Test func nextWakeDelayFollowsEarliestDueWithBoundsAndFailureBackoff() {
        let nowMs: UInt64 = 1_700_000_000_000

        // Earliest due across accounts drives the wake delay.
        let dueSoon = MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: [nowMs + 45_000, nowMs + 12_000, nil],
            hadFailure: false,
            nowMs: nowMs
        )
        #expect(dueSoon == 12_000_000_000)

        // Already-due timestamps clamp to the minimum wake gap so deferred groups never spin.
        let dueNow = MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: [nowMs - 500],
            hadFailure: false,
            nowMs: nowMs
        )
        #expect(dueNow == MessageRetentionSweepPolicy.minimumWakeGapNanoseconds)

        // Distant deadlines clamp to the maximum wake interval.
        let dueFar = MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: [nowMs + 3_600_000],
            hadFailure: false,
            nowMs: nowMs
        )
        #expect(dueFar == MessageRetentionSweepPolicy.maxWakeIntervalNanoseconds)

        // Nothing expiring uses the idle poll interval.
        let idle = MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: [nil, nil],
            hadFailure: false,
            nowMs: nowMs
        )
        #expect(idle == MessageRetentionSweepPolicy.idlePollIntervalNanoseconds)

        // A failed prune backs off regardless of due time.
        let failed = MessageRetentionSweepPolicy.nextWakeNanoseconds(
            dueAtMsValues: [nowMs],
            hadFailure: true,
            nowMs: nowMs
        )
        #expect(failed == MessageRetentionSweepPolicy.failureBackoffNanoseconds)
    }
}

/// Someone deleted a message in some chat.
private let messageDeleted = MarmotEventFfi.projectionUpdated(update: RuntimeProjectionUpdateFfi(
    accountIdHex: hex("ee"), accountLabel: "me",
    update: TimelineProjectionUpdateFfi(
        groupIdHex: hex("aa"), messages: [],
        changes: [.upsert(
            trigger: .messageDeleted,
            message: timelineRecord(messageIdHex: hex("d1"), timelineAt: 10, deleted: true))],
        chatListRow: nil, chatListTrigger: .snapshotRefresh)))

private func removalPage(
    _ removals: Int = 0, next cursor: String, reset: Bool = false, hasMore: Bool = false
) -> AttachmentBodyRemovalPageFfi {
    AttachmentBodyRemovalPageFfi(
        removals: Array(repeating: AttachmentBodyRemovalFfi(
            groupIdHex: hex("aa"), messageIdHex: hex("d1"), sourceMessageIdHex: hex("d1"), attachmentIndex: 0,
            state: .unavailable), count: removals),
        nextCursor: cursor, resetRequired: reset, hasMore: hasMore)
}

/// A caches directory of its own, removed afterwards.
private final class DecryptedFiles {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DecryptedFiles-\(UUID())")
    private var media: URL { directory.appendingPathComponent("EncryptedMedia") }
    private var file: URL { media.appendingPathComponent("photo.jpg") }

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }

    deinit {
        try? setRemovable(true)
        try? FileManager.default.removeItem(at: directory)
    }

    var hasFiles: Bool { FileManager.default.fileExists(atPath: file.path) }

    func add() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data("plaintext".utf8).write(to: file)
    }

    func setRemovable(_ removable: Bool) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: removable ? 0o755 : 0o555], ofItemAtPath: media.path)
    }
}

private func sweepTestAccount(label: String, signedOut: Bool) -> AccountSummaryFfi {
    AccountSummaryFfi(
        label: label,
        accountIdHex: String(repeating: "ee", count: 32),
        localSigning: true,
        externalSigning: false,
        signedOut: signedOut,
        running: !signedOut,
        unlinked: false
    )
}

private func sweepTestGroup(groupIdHex: String, retentionSeconds: UInt64) -> AppGroupRecordFfi {
    AppGroupRecordFfi(
        groupIdHex: groupIdHex,
        endpoint: "",
        name: "Sweep Test Group",
        description: "",
        admins: [],
        relays: [],
        nostrGroupIdHex: String(repeating: "cd", count: 32),
        avatarUrl: nil,
        avatarDim: nil,
        avatarThumbhash: nil,
        imageHashHex: nil,
        encryptedMedia: AppGroupEncryptedMediaComponentFfi(
            componentId: 0x8008,
            component: "marmot.group.encrypted-media.v1",
            required: true,
            mediaFormat: EncryptedMediaVersionFfi.v1.wireValue,
            allowedLocatorKinds: ["blossom-v1"],
            defaultBlobEndpoints: []
        ),
        disappearingMessageSecs: retentionSeconds,
        archived: false,
        pendingConfirmation: false,
        selfMembership: .member,
        welcomerAccountIdHex: nil,
        viaWelcomeMessageIdHex: nil
    )
}

private func sweepTestReference(
    ciphertextSha256: String,
    plaintextSha256: String
) -> MediaAttachmentReferenceFfi {
    MediaAttachmentReferenceFfi(
        locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/media")],
        ciphertextSha256: ciphertextSha256,
        plaintextSha256: plaintextSha256,
        nonceHex: String(repeating: "2", count: 24),
        fileName: "photo.jpg",
        mediaType: "image/jpeg",
        version: .v1,
        sourceEpoch: 1,
        dim: nil,
        thumbhash: nil
    )
}
