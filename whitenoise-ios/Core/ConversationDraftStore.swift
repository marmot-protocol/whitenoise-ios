import CryptoKit
import Foundation
import MarmotKit
import Observation
import OSLog

nonisolated struct ConversationDraftKey: Hashable, Codable, Sendable {
    let accountRef: String
    let groupIdHex: String
}

nonisolated struct ConversationDraftSnapshot: Equatable {
    let canonicalText: String
    let replyToMessageIdHex: String?
    let mediaAttachments: [MediaDraftAttachment]

    /// Without the attachments only a file-backed draft can hold, for the
    /// whole-draft saves that carry every attachment's bytes.
    var withInlineAttachments: ConversationDraftSnapshot {
        ConversationDraftSnapshot(canonicalText: canonicalText, replyToMessageIdHex: replyToMessageIdHex,
                                  mediaAttachments: mediaAttachments.filter(MediaDraftProcessor.persistsInDraft))
    }
}

/// Outcome of hydrating one conversation's persisted composer draft.
/// `runtimeUnavailable` is transient (e.g. a notification tap that opens the
/// conversation while the runtime is still resuming) and is retried silently
/// once the runtime is ready.
nonisolated enum ConversationDraftLoadResult: Equatable {
    case loaded(ConversationDraftSnapshot?)
    case runtimeUnavailable
    case failed
    case cancelled

    /// Only an authoritative read may mark the composer hydrated; until then an
    /// untouched composer must not be persisted over the saved draft.
    var hydratesComposer: Bool {
        if case .loaded = self { return true }
        return false
    }

    static func classify(_ error: Error) -> ConversationDraftLoadResult {
        if error is CancellationError { return .cancelled }
        if case ForegroundRuntimeMutationError.runtimeUnavailable = error { return .runtimeUnavailable }
        if let error = error as? MarmotKitError, error.isTransientStartupReadinessFailure {
            return .runtimeUnavailable
        }
        return .failed
    }
}

nonisolated enum ConversationDraftHydrationGate {
    /// Before the saved draft is hydrated, only a real edit may be persisted.
    /// An empty composer (e.g. one restored when a message edit ends) is not an
    /// edit, and writing it would delete the draft that has not loaded yet.
    static func countsAsComposerChange(
        isHydrated: Bool,
        alreadyChanged: Bool,
        composerIsEmpty: Bool
    ) -> Bool {
        isHydrated || alreadyChanged || !composerIsEmpty
    }

    /// Whether a composer's writes keep the saved draft's files: until it has
    /// received the draft, unless the draft couldn't be read (then nothing
    /// could ever show or remove them, and every send would fail on them).
    static func keepsSavedFiles(isHydrated: Bool, hydrationFailed: Bool) -> Bool {
        !isHydrated && !hydrationFailed
    }

    /// A composer edited while its draft loaded keeps its own content and
    /// gains the saved attachments it doesn't have, saved ones first.
    static func attachments(
        composer: [MediaDraftAttachment],
        loaded: [MediaDraftAttachment]
    ) -> [MediaDraftAttachment] {
        let own = Set(composer.map(\.id))
        return Array((loaded.filter { !own.contains($0.id) } + composer).prefix(MediaDraftProcessor.maxAttachmentCount))
    }
}

/// Bounded, authoritative decision when a conditional draft write rejects a
/// stale cached revision. Silent reconciliation is permitted only when MDK's
/// current saved draft proves no competing content can be overwritten.
nonisolated enum ConversationDraftConflictReconciliation {
    enum Intent: Equatable {
        case save(ConversationDraftSnapshot, keepsSavedFiles: Bool)
        case delete(keepsSavedFiles: Bool)
    }

    enum Decision: Equatable {
        case alreadySatisfied
        case retryOnFresh
        case conflict
    }

    static func decide(
        previous: SelectedMessageDraftContentFfi?,
        fresh: SelectedMessageDraftContentFfi?,
        intent: Intent
    ) -> Decision {
        switch intent {
        case .delete(let keepsSavedFiles):
            if fresh == nil { return .alreadySatisfied }
            if sameContent(previous, fresh) { return .retryOnFresh }
            if keepsSavedFiles,
               let fresh,
               fresh.content.isEmpty,
               Hex.normalized32Bytes(fresh.replyToMessageIdHex) == nil,
               sameAttachments(previous?.mediaAttachments ?? [], fresh.mediaAttachments) {
                return .alreadySatisfied
            }
            return .conflict

        case .save(let snapshot, let keepsSavedFiles):
            if fresh == nil { return .retryOnFresh }
            if !keepsSavedFiles, let fresh, matches(fresh, snapshot: snapshot) {
                return .alreadySatisfied
            }
            if sameContent(previous, fresh) { return .retryOnFresh }
            return .conflict
        }
    }

    static func sameContent(
        _ lhs: SelectedMessageDraftContentFfi?,
        _ rhs: SelectedMessageDraftContentFfi?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.content == rhs.content
                && Hex.normalized32Bytes(lhs.replyToMessageIdHex) == Hex.normalized32Bytes(rhs.replyToMessageIdHex)
                && sameAttachments(lhs.mediaAttachments, rhs.mediaAttachments)
        default:
            return false
        }
    }

    private static func sameAttachments(
        _ lhs: [SelectedMessageDraftAttachmentFfi],
        _ rhs: [SelectedMessageDraftAttachmentFfi]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { left, right in
            left.id == right.id
                && left.fileName == right.fileName
                && left.mediaType == right.mediaType
                && left.plaintextSize == right.plaintextSize
                && left.dim == right.dim
                && left.thumbhash == right.thumbhash
                && left.fileBacked == right.fileBacked
        }
    }

    private static func matches(
        _ saved: SelectedMessageDraftContentFfi,
        snapshot: ConversationDraftSnapshot
    ) -> Bool {
        guard saved.content == snapshot.canonicalText,
              Hex.normalized32Bytes(saved.replyToMessageIdHex) == Hex.normalized32Bytes(snapshot.replyToMessageIdHex),
              saved.mediaAttachments.count == snapshot.mediaAttachments.count
        else { return false }
        return zip(saved.mediaAttachments, snapshot.mediaAttachments).allSatisfy { stored, local in
            stored.id == local.id
                && stored.fileName == local.fileName
                && stored.mediaType == local.mediaType
                && stored.plaintextSize == UInt64(local.data.count)
                && stored.dim == local.dim
                && stored.thumbhash == local.thumbhash
        }
    }
}

/// Chat-list presentation of a revision-checked send between capturing its
/// draft revision and MDK settling it (MDK 0.13 pending-send draft handoff).
/// It only correlates the row's opaque `draftVersion` with `revision`; it never
/// authorizes clearing a draft. MDK consumes exactly that revision on durable
/// acceptance, and nothing else deletes the draft on the handoff's strength.
nonisolated struct PendingDraftSendHandoff {
    let revision: MessageDraftRevisionFfi
    /// What was submitted, rendered as the pending outgoing preview.
    let submitted: MessageDraftSummaryFfi

    /// Whether the handoff outlives a settled send. It stays only when the send
    /// was accepted and MDK then selects no draft, so a chat-list snapshot that
    /// still shows the consumed revision cannot flash it back as a draft. A
    /// rejected or unconfirmed send, or one that left a draft selected, restores
    /// MDK's row as is.
    static func retainsAfterSend(accepted: Bool, selectedHasDraft: Bool?) -> Bool {
        accepted && selectedHasDraft == false
    }
}

/// Bounded retry for a draft load that reported `runtimeUnavailable` after the
/// host already considered the runtime ready (e.g. a transient startup-readiness
/// error). The final attempt surfaces such failures instead of staying silent.
/// Readiness changes restart the load through the view's task token.
@MainActor
enum ConversationDraftLoadRetry {
    nonisolated static let delays: [Duration] = [
        .milliseconds(250),
        .milliseconds(500),
        .seconds(1),
        .seconds(2),
    ]

    static func run(
        delays: [Duration] = delays,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        attempt: (_ isFinalAttempt: Bool) async -> ConversationDraftLoadResult?
    ) async -> ConversationDraftLoadResult? {
        var result = await attempt(delays.isEmpty)
        for (index, delay) in delays.enumerated() {
            guard result == .runtimeUnavailable else { return result }
            do { try await sleep(delay) } catch { return .cancelled }
            result = await attempt(index == delays.count - 1)
        }
        return result
    }
}

nonisolated enum ConversationDraftPreview {
    static let maximumLength = 140

    static func preparedText(
        _ draft: ChatListDraftPreviewFfi,
        mentionDisplayName: MarkdownMentionResolver? = nil
    ) -> String {
        let displayed = CanonicalMentionDisplayProjection.project(draft.text) { npub in
            mentionDisplayName?(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
        }.text
        if let text = ContentSanitizer.singleLine(displayed, maxLength: maximumLength) { return text }
        if draft.attachmentCount > 1 {
            return L10n.plural("📎 %lld attachments", Int64(clamping: draft.attachmentCount))
        }
        switch draft.attachmentKind {
        case .photo: return L10n.string("Photo")
        case .video: return L10n.string("Video")
        case .audio: return L10n.string("Audio")
        case .file, .mixed, nil: return L10n.string("Attachment")
        }
    }

    static func text(
        from summary: MessageDraftSummaryFfi?,
        mentionDisplayName: MarkdownMentionResolver? = nil
    ) -> String? {
        guard let summary else { return nil }
        let displayed = CanonicalMentionDisplayProjection.project(summary.content) { npub in
            mentionDisplayName?(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
        }.text
        if let text = ContentSanitizer.singleLine(displayed, maxLength: maximumLength) {
            return text
        }

        let fileNames = summary.mediaAttachments.compactMap {
            ContentSanitizer.compactSingleLine(
                $0.fileName.trimmingCharacters(in: .whitespacesAndNewlines),
                maxLength: MessageSemantics.maxImetaFileNameBytes
            )
        }
        if fileNames.count == 1 {
            return ContentSanitizer.singleLine(
                "📎 \(fileNames[0])",
                maxLength: maximumLength
            )
        }
        if fileNames.count > 1 {
            return L10n.plural("📎 %lld attachments", Int64(fileNames.count))
        }
        if summary.replyToMessageIdHex != nil {
            return L10n.string("Reply")
        }
        return nil
    }
}

@MainActor
protocol ConversationDraftPersistence: AnyObject {
    func loadMessageDraftSummaries(accountRef: String) async throws -> [MessageDraftSummaryFfi]
    func loadMessageDraft(accountRef: String, groupIdHex: String) async throws -> MessageDraftFfi?
    func persistMessageDraft(
        accountRef: String,
        groupIdHex: String,
        snapshot: ConversationDraftSnapshot
    ) async throws -> MessageDraftFfi
    func deletePersistedMessageDraft(accountRef: String, groupIdHex: String) async throws
}

private nonisolated struct LegacyConversationDraftMention: Codable, Sendable {
    let utf16Location: Int
    let utf16Length: Int
    let displayName: String
    let npub: String
}

private nonisolated struct LegacyConversationDraftEntry: Codable, Sendable {
    let key: ConversationDraftKey
    let text: String
    let mentions: [LegacyConversationDraftMention]
    let updatedAt: UInt64

    private enum CodingKeys: String, CodingKey {
        case key
        case text
        case mentions
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(ConversationDraftKey.self, forKey: .key)
        text = try container.decode(String.self, forKey: .text)
        mentions = try container.decodeIfPresent(
            [LegacyConversationDraftMention].self,
            forKey: .mentions
        ) ?? []
        updatedAt = try container.decode(UInt64.self, forKey: .updatedAt)
    }
}

private nonisolated struct LegacyConversationDraftDocument: Codable, Sendable {
    let version: Int
    let entries: [LegacyConversationDraftEntry]
}

/// Reads the former protected JSON draft file only long enough to import it
/// into Marmot. Successfully migrated rows are removed; the file disappears
/// once no legacy rows remain.
private actor LegacyConversationDraftFile {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func entries(accountRef: String) -> [LegacyConversationDraftEntry] {
        ((try? load()) ?? []).filter { $0.key.accountRef == accountRef }
    }

    func remove(key: ConversationDraftKey) {
        try? remove { $0.key == key }
    }

    /// Returns whether the file holds nothing more for the account.
    func remove(accountRef: String) -> Bool {
        (try? remove { $0.key.accountRef == accountRef }) != nil
    }

    /// Throws if the file can't be read or rewritten, and leaves it as it was:
    /// it also holds drafts that haven't been moved yet.
    private func remove(where isRemoved: (LegacyConversationDraftEntry) -> Bool) throws {
        let entries: [LegacyConversationDraftEntry]
        do {
            entries = try load()
        } catch let error as NSError where AppDataErasure.isNotFoundError(error) {
            return
        }
        let remaining = entries.filter { !isRemoved($0) }
        guard remaining.count < entries.count else { return }
        guard !remaining.isEmpty else { return try FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(LegacyConversationDraftDocument(version: 1, entries: remaining))
            .write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func load() throws -> [LegacyConversationDraftEntry] {
        let document = try JSONDecoder().decode(LegacyConversationDraftDocument.self, from: Data(contentsOf: url))
        guard document.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return document.entries
    }
}

/// A reply typed on a notification, with the token it is sent with.
nonisolated struct NotificationReply: Codable {
    let clientToken: String
    let accountRef: String
    let groupIdHex: String
    let text: String
    let typedAt: Date
}

/// The replies MDK hasn't stored yet: its database can be closed when one is
/// typed, and iOS can end the app before it opens again. Each is a file of its
/// own, because while the phone is locked files can be added but not read. An
/// account's lie in a directory of their own, so they can go without being read.
private struct UnsentReplyFiles {
    let directory: URL

    func add(_ reply: NotificationReply) throws {
        var accountDirectory = accountDirectory(reply.accountRef)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try accountDirectory.setResourceValues(values)
        try JSONEncoder().encode(reply).write(to: file(reply), options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    func contains(_ reply: NotificationReply) -> Bool {
        FileManager.default.fileExists(atPath: file(reply).path)
    }

    func remove(_ reply: NotificationReply) {
        try? FileManager.default.removeItem(at: file(reply))
    }

    /// Returns whether none is left.
    func removeAll(accountRef: String) -> Bool {
        do {
            try FileManager.default.removeItem(at: accountDirectory(accountRef))
            return true
        } catch {
            return AppDataErasure.isNotFoundError(error as NSError)
        }
    }

    func removeAll(exceptOf accountRefs: [String]) {
        let kept = Set(accountRefs.map { accountDirectory($0).lastPathComponent })
        let all = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for accountDirectory in all where !kept.contains(accountDirectory.lastPathComponent) {
            try? FileManager.default.removeItem(at: accountDirectory)
        }
    }

    /// Oldest first. Throws if one can't be read now.
    func replies(accountRef: String) throws -> [NotificationReply] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: accountDirectory(accountRef), includingPropertiesForKeys: nil)
        } catch let error as NSError where AppDataErasure.isNotFoundError(error) {
            return []
        }
        return try files.map { try Data(contentsOf: $0) }
            .compactMap { try? JSONDecoder().decode(NotificationReply.self, from: $0) }
            .sorted { $0.typedAt < $1.typedAt }
    }

    private func file(_ reply: NotificationReply) -> URL {
        accountDirectory(reply.accountRef).appendingPathComponent("\(reply.clientToken).json")
    }

    private func accountDirectory(_ accountRef: String) -> URL {
        let name = SHA256.hash(data: Data(accountRef.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: true)
    }
}

/// MainActor projection and debouncer for Marmot's encrypted composer-draft
/// store. Attachment plaintext lives only in the selected conversation and in
/// Marmot's SQLCipher database; chat-list rows use metadata-only summaries.
@MainActor
@Observable
final class ConversationDraftStore {
    static let saveDebounceNanoseconds: UInt64 = 250_000_000
    private nonisolated static let maximumCanonicalTextLength =
        ContentSanitizer.maxMessageLength * 64
    private static let logger = Logger(
        subsystem: "dev.ipf.whitenoise.ios",
        category: "ConversationDrafts"
    )

    private enum PendingOperation: Equatable {
        case save(ConversationDraftSnapshot)
        case delete

        /// Attachments compare without their bytes: a file-backed one can be
        /// hundreds of MiB, and its id never names other bytes.
        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.delete, .delete):
                return true
            case (.save(let lhs), .save(let rhs)):
                func identity(_ snapshot: ConversationDraftSnapshot) -> [String] {
                    snapshot.mediaAttachments.map {
                        "\($0.id)|\($0.fileName)|\($0.mediaType)|\($0.data.count)|\($0.dim ?? "")|\($0.thumbhash ?? "")"
                    }
                }
                return lhs.canonicalText == rhs.canonicalText && lhs.replyToMessageIdHex == rhs.replyToMessageIdHex
                    && identity(lhs) == identity(rhs)
            default:
                return false
            }
        }
    }

    private struct PendingWrite: Equatable {
        let revision: UInt64
        let operation: PendingOperation
        /// Written by a composer that hasn't received the saved draft: the
        /// write removes nothing, so MDK keeps every attachment it doesn't name.
        let keepsSavedFiles: Bool

        var reconciliationIntent: ConversationDraftConflictReconciliation.Intent {
            switch operation {
            case .save(let snapshot):
                return .save(snapshot, keepsSavedFiles: keepsSavedFiles)
            case .delete:
                return .delete(keepsSavedFiles: keepsSavedFiles)
            }
        }
    }

    /// A composer edit recorded while writes wait, applied afterwards.
    private struct RecordedEdit {
        let snapshot: ConversationDraftSnapshot
        let keepsSavedFiles: Bool
    }

    private var summaries: [ConversationDraftKey: MessageDraftSummaryFfi] = [:]
    private(set) var generation = 0

    @ObservationIgnored private weak var persistence: ConversationDraftPersistence?
    @ObservationIgnored private let legacyFile: LegacyConversationDraftFile
    @ObservationIgnored private let unsentReplies: UnsentReplyFiles
    /// Replies from a notification whose send is still running, by client token.
    @ObservationIgnored private var sendingReplies: Set<String> = []
    @ObservationIgnored private var loadedAccounts = Set<String>()
    @ObservationIgnored private var loadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingWrites: [ConversationDraftKey: PendingWrite] = [:]
    @ObservationIgnored private var saveTasks: [ConversationDraftKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var resetPausedKeys: Set<ConversationDraftKey> = []
    @ObservationIgnored private var resetKeys: Set<ConversationDraftKey> = []
    @ObservationIgnored private var activeWrites: [ConversationDraftKey: Int] = [:]
    @ObservationIgnored private var resetWaiters: [ConversationDraftKey: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var selections: [ConversationDraftKey: SelectedMessageDraftFfi] = [:]
    /// Preserves the last-known saved draft content when a revision conflict's
    /// reconciliation read fails transiently, so the next flush must reconcile
    /// against this baseline instead of silently overwriting a competing edit.
    @ObservationIgnored private var pendingConflictBases: [ConversationDraftKey: SelectedMessageDraftContentFfi?] = [:]
    @ObservationIgnored private var sendingKeys: Set<ConversationDraftKey> = []
    @ObservationIgnored private var suppressEmptyAfterSendKeys: Set<ConversationDraftKey> = []
    @ObservationIgnored private var editedWhileSending: Set<ConversationDraftKey> = []
    @ObservationIgnored private var pendingSendHandoffs: [ConversationDraftKey: PendingDraftSendHandoff] = [:]
    /// Large attachments MDK is copying into the draft as files, by chat and id.
    @ObservationIgnored private var stagingControls: [ConversationDraftKey: [String: MediaFileTransferControlFfi]] = [:]
    /// Copies still running, by chat, cancelled ones included until they return.
    @ObservationIgnored private var runningCopies: [ConversationDraftKey: Int] = [:]
    /// Advances when MDK finishes holding a large attachment as a file, so the
    /// composer can start its pre-upload.
    private(set) var fileBackedGeneration = 0
    /// Draft sends tapped but not yet claimed, by chat. Composer edits are
    /// only recorded meanwhile: a save of the next message would drop the
    /// tapped one's staged files, which MDK then deletes.
    @ObservationIgnored private var unclaimedSends: [ConversationDraftKey: Int] = [:]
    /// The composer's latest content since the last Send tap, applied once
    /// every tapped send is claimed.
    @ObservationIgnored private var typedWhileQueued: [ConversationDraftKey: RecordedEdit?] = [:]
    /// Chats whose Send is writing and claiming its submission.
    @ObservationIgnored private var claimingKeys: Set<ConversationDraftKey> = []
    /// A composer's read of the saved draft, by chat. It holds the draft's
    /// write slot, so no write changes the revision it reads, and the
    /// runtime's suspension cancels it rather than waiting.
    @ObservationIgnored private var hydrationReads: [ConversationDraftKey: Task<(MessageDraftFfi?, PendingWrite?), Error>] = [:]
    /// Advances on every suspension. A composer's read started before one
    /// ends as cancelled when it next wakes, even if it was still waiting.
    @ObservationIgnored private var suspensionEpoch = 0
    /// Writes the host copy of a large attachment that MDK then copies into the
    /// draft. Runs outside the draft's write slot.
    @ObservationIgnored private let prepareStagingSource: @Sendable (MediaDraftAttachment) async throws -> MediaUploadSourceFiles
    /// Has MDK copy a prepared host file into the draft revision.
    @ObservationIgnored private let stageIntoDraft: @MainActor (
        MarmotClient, String, MessageDraftRevisionFfi, MediaDraftAttachment, String, MediaFileTransferControlFfi
    ) async throws -> SelectedMessageDraftFfi
    /// Reads a selected draft's attachments for a composer (chunked for files).
    @ObservationIgnored private let readSelectedDraft: @MainActor (MarmotClient, String, SelectedMessageDraftFfi) async throws -> MessageDraftFfi?
    /// Advances whenever a pending-send handoff starts or ends, so the chat
    /// list can re-project its rows.
    private(set) var pendingSendHandoffGeneration = 0
    /// Advances when a reply from a notification came back unsent, so an open
    /// chat reads its draft again.
    private(set) var unsentReplyGeneration = 0
    private(set) var loadErrorKeys: Set<ConversationDraftKey> = []
    private(set) var conflictedKeys: Set<ConversationDraftKey> = []
    /// Custom emoji sends (`sendTaggedMedia`, no draft revision or client
    /// token) in flight, by chat. Owned here so the claim outlives the
    /// conversation screen: a reopened composer sees it and cannot send the
    /// same text again.
    private(set) var unrevisionedSends: [ConversationDraftKey: UnrevisionedSend] = [:]
    /// The last accepted unrevisioned submission per chat, until the composer
    /// moves on. The composer on screen clears itself when it still shows this
    /// submission, and saving the same text again is ignored.
    private(set) var acceptedUnrevisionedSends: [ConversationDraftKey: UnrevisionedSend] = [:]

    /// The attachments MDK holds as files in this chat's draft.
    func fileBackedAttachmentIDs(accountRef: String, groupIdHex: String) -> Set<String> {
        MessageDraftAttachmentInputs.fileBackedIDs(
            in: selections[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
        )
    }

    /// Whether the draft holds every attachment, so Send can go through its revision.
    func sendsThroughDraft(_ attachments: [MediaDraftAttachment], accountRef: String, groupIdHex: String) -> Bool {
        MediaDraftProcessor.sendsThroughDraft(
            attachments, fileBackedIDs: fileBackedAttachmentIDs(accountRef: accountRef, groupIdHex: groupIdHex)
        )
    }

    /// Copies each large attachment of the draft into it as a file, so it
    /// survives leaving the chat and sends through the draft's revision.
    /// Cancels the copy of one the draft no longer holds. Driven by draft
    /// edits, never by a composer that hasn't loaded the draft yet. A copy
    /// that fails leaves the attachment out of the draft, sent as before.
    private func stageLargeAttachments(_ attachments: [MediaDraftAttachment], key: ConversationDraftKey) {
        let wanted = attachments.filter(MessageDraftAttachmentInputs.needsStaging)
        let wantedIDs = Set(wanted.map(\.id))
        var controls = stagingControls[key] ?? [:]
        for (id, control) in controls where !wantedIDs.contains(id) {
            control.cancel()
            controls[id] = nil
        }
        let held = MessageDraftAttachmentInputs.fileBackedIDs(in: selections[key])
        for attachment in wanted {
            let id = attachment.id
            // A cancelled copy may still be returning; start a new one.
            guard controls[id]?.isCancelled() ?? true, !held.contains(id) else { continue }
            let control = MediaFileTransferControlFfi()
            controls[id] = control
            Task { [weak self] in await self?.stage(attachment, key: key, control: control) }
        }
        stagingControls[key] = controls.isEmpty ? nil : controls
    }

    private func stage(_ attachment: MediaDraftAttachment, key: ConversationDraftKey,
                       control: MediaFileTransferControlFfi) async {
        let id = attachment.id
        runningCopies[key, default: 0] += 1
        defer {
            runningCopies[key, default: 0] -= 1
            if runningCopies[key] == 0 { runningCopies[key] = nil }
            if stagingControls[key]?[id] === control {
                stagingControls[key]?[id] = nil
                if stagingControls[key]?.isEmpty == true { stagingControls[key] = nil }
            }
            // A composer's read waits for copies as well as writes.
            if activeWrites[key] == nil { resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() } }
        }
        guard let state = persistence as? AppState else { return }
        // The host copy MDK reads from is written before taking the draft's
        // write slot, so no save waits for it. A copy cancelled meanwhile
        // (the runtime suspending) stops here.
        let sources: MediaUploadSourceFiles
        do { sources = try await prepareStagingSource(attachment) } catch {
            Self.logger.error("Failed to keep a large attachment in the composer draft")
            return
        }
        await copyIntoDraft(attachment, from: sources, key: key, control: control, state: state)
        await sources.remove()
    }

    private func copyIntoDraft(_ attachment: MediaDraftAttachment, from sources: MediaUploadSourceFiles,
                               key: ConversationDraftKey, control: MediaFileTransferControlFfi, state: AppState) async {
        // One write at a time per draft: a save waits for the copy and then
        // uses the revision it returns, keeping the file by id.
        while !control.isCancelled(), activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
        guard !control.isCancelled(), !resetPausedKeys.contains(key), !sendingKeys.contains(key),
              unclaimedSends[key] == nil, !conflictedKeys.contains(key),
              pendingConflictBases.index(forKey: key) == nil,
              !MessageDraftAttachmentInputs.fileBackedIDs(in: selections[key]).contains(attachment.id)
        else { return }
        activeWrites[key, default: 0] += 1
        defer {
            activeWrites[key, default: 0] -= 1
            if activeWrites[key] == 0 {
                activeWrites[key] = nil
                resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            }
        }
        var attemptedSelection: SelectedMessageDraftFfi?
        do {
            // No runtime lease: a suspension that closes the runtime fails the
            // copy, and the attachment is sent as before.
            let client = try state.currentMarmotClient()
            let selected: SelectedMessageDraftFfi
            if let cached = selections[key] { selected = cached }
            else { selected = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex) }
            attemptedSelection = selected
            let staged = try await stageIntoDraft(client, key.accountRef, selected.revision, attachment,
                                                  sources.urls[0].path, control)
            selections[key] = staged
            fileBackedGeneration &+= 1
            if pendingWrites[key] == nil {
                summaries[key] = Self.summary(for: staged)
                generation &+= 1
            }
            // A write that waited saves next, on the new revision.
        } catch MarmotKitError.MessageDraftRevisionConflict {
            // The draft changed during the copy, so the staged file was
            // rejected. Preserve the pre-conflict baseline so the next save
            // reconciles against what this composer saw instead of blindly
            // overwriting a competing edit.
            if let selected = attemptedSelection {
                if pendingConflictBases.index(forKey: key) == nil {
                    pendingConflictBases.updateValue(selected.draft, forKey: key)
                }
                if selections[key]?.revision === selected.revision {
                    selections[key] = nil
                }
            }
            return
        } catch {
            if !control.isCancelled() { Self.logger.error("Failed to keep a large attachment in the composer draft") }
        }
    }

    func receiveSelection(_ selection: SelectedMessageDraftFfi, accountRef: String, groupIdHex: String) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        // Live metadata must not advance the write token behind an unchanged composer.
        // Hydration, successful writes and explicit conflict resolution adopt revisions.
        guard selections[key] == nil, pendingConflictBases.index(forKey: key) == nil,
              pendingWrites[key] == nil, activeWrites[key, default: 0] == 0,
              !sendingKeys.contains(key), !conflictedKeys.contains(key) else { return }
        selections[key] = selection
    }

    func resolveConflict(accountRef: String, groupIdHex: String, keepLocal: Bool) async throws {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard let state = persistence as? AppState else { return }
        while activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
        guard !sendingKeys.contains(key) else {
            throw MarmotKitError.MessageDraftRevisionConflict
        }
        let shouldFlushLocal: Bool
        do {
            activeWrites[key, default: 0] += 1
            defer {
                activeWrites[key, default: 0] -= 1
                if activeWrites[key] == 0 {
                    activeWrites[key] = nil
                    resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
                }
            }
            let lease = try state.runtimeLifecycle.beginForegroundRuntimeMutation()
            defer { state.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
            let fresh = try await lease.client.selectedMessageDraft(accountRef: accountRef, groupIdHex: groupIdHex)
            selections[key] = fresh
            pendingConflictBases.removeValue(forKey: key)
            conflictedKeys.remove(key)
            if keepLocal {
                if let pending = pendingWrites[key],
                   case .save(let next) = pending.operation,
                   !pending.keepsSavedFiles {
                    stageLargeAttachments(next.mediaAttachments, key: key)
                }
                shouldFlushLocal = pendingWrites[key] != nil
            } else {
                pendingWrites[key] = nil
                saveTasks.removeValue(forKey: key)?.cancel()
                stageLargeAttachments([], key: key)
                summaries[key] = Self.summary(for: fresh)
                generation &+= 1
                shouldFlushLocal = false
            }
        }
        if shouldFlushLocal {
            await flush(key: key, using: nil)
        }
    }

    /// Claims the conversation's send slot synchronously, at the Send tap.
    ///
    /// The composer clears immediately so its bubble can be staged, and that
    /// empty write must not delete the draft the queued submission still has to
    /// claim by revision. Until `prepareSend` claims it, whatever the user types
    /// is only recorded (`setDraft`); it is applied once every tapped send is
    /// claimed. Every call is followed by one `prepareSend`.
    func beginQueuedSend(accountRef: String, groupIdHex: String) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        suppressEmptyAfterSendKeys.insert(key)
        unclaimedSends[key, default: 0] += 1
        typedWhileQueued[key] = .some(nil)
    }

    /// Whether a tapped send still needs the chat's draft.
    func isHeldBySend(accountRef: String, groupIdHex: String) -> Bool {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        return sendingKeys.contains(key) || unclaimedSends[key] != nil
    }

    /// For a message that goes out beside the send that holds the draft. What
    /// was typed of it isn't the next draft any more, and the held one stays: if
    /// its send fails, it's the only copy MDK has. The composer reports that it
    /// was cleared only later, maybe after the claim.
    func discardTypedDuringSend(accountRef: String, groupIdHex: String) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard unclaimedSends[key] == nil else {
            typedWhileQueued[key] = .some(nil)
            return
        }
        guard sendingKeys.contains(key) else { return }
        saveTasks.removeValue(forKey: key)?.cancel()
        pendingWrites[key] = nil
        editedWhileSending.remove(key)
        suppressEmptyAfterSendKeys.insert(key)
        summaries[key] = pendingSendHandoffs[key]?.submitted
        generation &+= 1
    }

    func prepareSend(_ snapshot: ConversationDraftSnapshot, accountRef: String, groupIdHex: String) async throws -> MessageDraftRevisionFfi {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        if unclaimedSends[key] == nil {
            unclaimedSends[key] = 1
            typedWhileQueued[key] = .some(nil)
        }
        guard !sendingKeys.contains(key), !claimingKeys.contains(key), !conflictedKeys.contains(key) else {
            endClaim(key)
            throw MarmotKitError.MessageDraftRevisionConflict
        }
        claimingKeys.insert(key)
        // Runs after a successful claim has marked the chat sending, so what
        // was typed meanwhile is saved by `finishSend`.
        defer {
            claimingKeys.remove(key)
            endClaim(key)
        }
        // Wait out a running write first (a large attachment's copy can take a while).
        while activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
        guard !sendingKeys.contains(key), !conflictedKeys.contains(key) else {
            throw MarmotKitError.MessageDraftRevisionConflict
        }
        applyDraft(snapshot, key: key)
        await flush(key: key, using: nil)
        // The revision must hold exactly the tapped attachments: not one MDK no
        // longer holds (left out of the write), and not one the composer never
        // received (kept by the write, but not part of what was tapped).
        guard pendingWrites[key] == nil, let selection = selections[key],
              Self.holdsExactlyAttachments(of: snapshot, in: selection) else {
            throw MarmotKitError.MessageDraftRevisionConflict
        }
        return claimRevision(selection, key: key)
    }

    /// Claims `revision` for a failed-send retry only if it is still the chat's
    /// unchanged selected revision. Returns nil without touching the draft when
    /// the user has saved a newer draft (even with identical text) or another
    /// send/edit is in flight.
    func prepareRetryIfUnchanged(
        revision: MessageDraftRevisionFfi,
        accountRef: String,
        groupIdHex: String
    ) async -> MessageDraftRevisionFfi? {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard !claimingKeys.contains(key), canClaimRetry(key) else { return nil }
        claimingKeys.insert(key)
        defer { claimingKeys.remove(key) }
        while activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
        guard canClaimRetry(key),
              let selection = selections[key],
              selection.revision === revision
        else { return nil }
        return claimRevision(selection, key: key)
    }

    /// The revision of the draft MDK holds for the chat, as last read.
    func savedRevision(accountRef: String, groupIdHex: String) -> MessageDraftRevisionFfi? {
        selections[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
            .flatMap { $0.draft == nil ? nil : $0.revision }
    }

    private func canClaimRetry(_ key: ConversationDraftKey) -> Bool {
        !sendingKeys.contains(key)
            && unclaimedSends[key] == nil
            && !conflictedKeys.contains(key)
            && !resetPausedKeys.contains(key)
            && !resetKeys.contains(key)
            && pendingWrites[key] == nil
    }

    private func claimRevision(
        _ selection: SelectedMessageDraftFfi,
        key: ConversationDraftKey
    ) -> MessageDraftRevisionFfi {
        sendingKeys.insert(key)
        suppressEmptyAfterSendKeys.insert(key)
        activeWrites[key, default: 0] += 1
        editedWhileSending.remove(key)
        setPendingSendHandoff(Self.summary(for: selection).map {
            PendingDraftSendHandoff(revision: selection.revision, submitted: $0)
        }, for: key)
        return selection.revision
    }

    /// Whether the draft `selection` holds the attachments of `snapshot` and no others.
    nonisolated static func holdsExactlyAttachments(of snapshot: ConversationDraftSnapshot, in selection: SelectedMessageDraftFfi) -> Bool {
        guard let draft = selection.draft else { return false }
        return Set(draft.mediaAttachments.map(\.id)) == Set(snapshot.mediaAttachments.map(\.id))
    }

    /// Ends every copy into a draft and every composer's read of one, so the
    /// writes waiting behind them can run before the runtime suspends. A
    /// cancelled copy's attachment is left out of saves and copied again on
    /// the next edit, or sent without a revision; a cancelled read is retried
    /// when the runtime is back.
    private func cancelDraftTransfers() {
        for controls in stagingControls.values {
            for control in controls.values { control.cancel() }
        }
        for read in hydrationReads.values { read.cancel() }
        suspensionEpoch &+= 1
    }

    /// Ends one tapped send's hold. Once none is left unclaimed, applies what
    /// the composer was given after the last tap. A cleared composer changes
    /// nothing: the submission's draft stays until it sends.
    private func endClaim(_ key: ConversationDraftKey) {
        let remaining = unclaimedSends[key, default: 1] - 1
        guard remaining <= 0 else {
            unclaimedSends[key] = remaining
            return
        }
        unclaimedSends[key] = nil
        if case .some(.some(let typed)) = typedWhileQueued.removeValue(forKey: key) {
            applyDraft(typed.snapshot, key: key, keepsSavedFiles: typed.keepsSavedFiles)
        }
    }

    func finishSend(accountRef: String, groupIdHex: String, accepted: Bool) async {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        var selectedHasDraft: Bool?
        if accepted {
            pendingConflictBases.removeValue(forKey: key)
            if let state = persistence as? AppState,
               let client = try? state.currentMarmotClient(),
               let selected = try? await client.selectedMessageDraft(accountRef: accountRef, groupIdHex: groupIdHex) {
                selectedHasDraft = selected.draft != nil
                selections[key] = selected
                if pendingWrites[key] == nil {
                    summaries[key] = Self.summary(for: selected)
                    generation &+= 1
                }
            } else {
                // MDK consumed the claimed revision on acceptance; never keep that
                // stale token cached if refreshing fails.
                selections[key] = nil
                if pendingWrites[key] == nil {
                    summaries[key] = nil
                    generation &+= 1
                }
            }
        }
        if !PendingDraftSendHandoff.retainsAfterSend(accepted: accepted, selectedHasDraft: selectedHasDraft) {
            setPendingSendHandoff(nil, for: key)
        }
        if sendingKeys.remove(key) != nil {
            activeWrites[key, default: 0] -= 1
            if activeWrites[key] == 0 {
                activeWrites[key] = nil
                resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            }
        }
        editedWhileSending.remove(key)
        if let pending = pendingWrites[key] {
            // Copies wait while a send runs; start those of the next message.
            if case .save(let next) = pending.operation { stageLargeAttachments(next.mediaAttachments, key: key) }
            scheduleSave(for: key)
        }
    }

    struct UnrevisionedSend: Equatable {
        let id: UUID
        let submitted: ConversationDraftSnapshot
    }

    /// Claims the chat for one unrevisioned send; nil while another is in
    /// flight for the same chat (from this screen or a reopened one).
    func beginUnrevisionedSend(_ submitted: ConversationDraftSnapshot, accountRef: String, groupIdHex: String) -> UUID? {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard unrevisionedSends[key] == nil, !sendingKeys.contains(key) else { return nil }
        let id = UUID()
        unrevisionedSends[key] = UnrevisionedSend(id: id, submitted: submitted)
        return id
    }

    func isUnrevisionedSendInFlight(accountRef: String, groupIdHex: String) -> Bool {
        unrevisionedSends[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)] != nil
    }

    func acceptedUnrevisionedSend(accountRef: String, groupIdHex: String) -> UnrevisionedSend? {
        acceptedUnrevisionedSends[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
    }

    /// Whether `snapshot` is the text MDK already accepted for this chat.
    func isAcceptedUnrevisionedSend(_ snapshot: ConversationDraftSnapshot, accountRef: String, groupIdHex: String) -> Bool {
        guard let accepted = acceptedUnrevisionedSend(accountRef: accountRef, groupIdHex: groupIdHex) else { return false }
        return Self.isSameSubmission(snapshot, accepted.submitted)
    }

    /// Releases the claim. On acceptance the saved draft is cleared (unless
    /// the person kept typing) before the claim is released, independently of
    /// any conversation screen, and the accepted submission is recorded for
    /// the composer on screen to reconcile.
    func finishUnrevisionedSend(_ id: UUID, accepted: Bool, accountRef: String, groupIdHex: String) async {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard let send = unrevisionedSends[key], send.id == id else { return }
        if accepted {
            await completeUnrevisionedSend(send.submitted, key: key)
            acceptedUnrevisionedSends[key] = send
        }
        if unrevisionedSends[key]?.id == id { unrevisionedSends[key] = nil }
    }

    /// The composer on screen applied (or declined) the accepted submission.
    func consumeAcceptedUnrevisionedSend(_ id: UUID, accountRef: String, groupIdHex: String) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        if acceptedUnrevisionedSends[key]?.id == id { acceptedUnrevisionedSends[key] = nil }
    }

    private func completeUnrevisionedSend(_ submitted: ConversationDraftSnapshot, key: ConversationDraftKey) async {
        guard !sendingKeys.contains(key), !conflictedKeys.contains(key),
              let current = await snapshot(accountRef: key.accountRef, groupIdHex: key.groupIdHex),
              Self.isSameSubmission(current, submitted)
        else { return }
        // A keystroke may have landed while the saved draft was read.
        if let pending = pendingWrites[key] {
            guard case .save(let latest) = pending.operation, Self.isSameSubmission(latest, submitted) else { return }
        }
        suppressEmptyAfterSendKeys.remove(key)
        removeDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        await flush(key: key, using: nil)
    }

    nonisolated static func isSameSubmission(_ current: ConversationDraftSnapshot, _ submitted: ConversationDraftSnapshot) -> Bool {
        current.mediaAttachments.isEmpty
            && current.canonicalText.trimmingCharacters(in: .whitespacesAndNewlines)
                == submitted.canonicalText.trimmingCharacters(in: .whitespacesAndNewlines)
            && Hex.normalized32Bytes(current.replyToMessageIdHex) == Hex.normalized32Bytes(submitted.replyToMessageIdHex)
    }

    @ObservationIgnored private var nextRevision: UInt64 = 0

    init(
        persistence: ConversationDraftPersistence? = nil,
        legacyFileURL: URL? = nil,
        prepareStagingSource: @escaping @Sendable (MediaDraftAttachment) async throws -> MediaUploadSourceFiles = {
            try await MediaUploadSourceFiles.stage([$0])
        },
        readSelectedDraft: @escaping @MainActor (MarmotClient, String, SelectedMessageDraftFfi) async throws -> MessageDraftFfi? = {
            try await $0.hydrateSelectedDraft(accountRef: $1, selected: $2)
        },
        stageIntoDraft: @escaping @MainActor (
            MarmotClient, String, MessageDraftRevisionFfi, MediaDraftAttachment, String, MediaFileTransferControlFfi
        ) async throws -> SelectedMessageDraftFfi = {
            try await $0.stageMessageDraftAttachment(accountRef: $1, revision: $2, attachment: $3, sourcePath: $4, control: $5)
        }
    ) {
        self.persistence = persistence
        self.prepareStagingSource = prepareStagingSource
        self.readSelectedDraft = readSelectedDraft
        self.stageIntoDraft = stageIntoDraft
        let legacyFileURL = legacyFileURL ?? Self.defaultLegacyFileURL()
        self.legacyFile = LegacyConversationDraftFile(url: legacyFileURL)
        self.unsentReplies = UnsentReplyFiles(
            directory: legacyFileURL.deletingPathExtension().appendingPathExtension("replies"))
    }

    // Task cancellation needs no actor hop; avoid the older runtime's isolated-deinit crash.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {
        for task in loadTasks.values {
            task.cancel()
        }
        for task in saveTasks.values {
            task.cancel()
        }
    }

    func configure(persistence: ConversationDraftPersistence) {
        if self.persistence == nil {
            self.persistence = persistence
        }
    }

    func loadIfNeeded(accountRef: String) async {
        guard !loadedAccounts.contains(accountRef), let persistence else { return }
        let task = loadTasks[accountRef] ?? Task { [weak self] in
            defer { self?.loadTasks[accountRef] = nil }
            do {
                let loaded = try await persistence.loadMessageDraftSummaries(accountRef: accountRef)
                guard let self else { return }
                self.applyLoadedSummaries(loaded, accountRef: accountRef)
                // A composer reads its draft right after this, so what isn't in
                // MDK yet has to be there by then.
                await self.migrateLegacyDrafts(accountRef: accountRef)
                guard await self.moveUnsentReplies(accountRef: accountRef) else { return }
                self.loadedAccounts.insert(accountRef)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed to load encrypted composer draft summaries")
            }
        }
        loadTasks[accountRef] = task
        await task.value
    }

    /// Keeps a reply typed on a notification until MDK has stored it. Every
    /// call is followed by one `endReply`.
    func beginReply(_ text: String, accountRef: String, groupIdHex: String) -> NotificationReply {
        let reply = NotificationReply(
            clientToken: UUID().uuidString, accountRef: accountRef, groupIdHex: groupIdHex, text: text, typedAt: Date())
        sendingReplies.insert(reply.clientToken)
        do {
            try unsentReplies.add(reply)
        } catch {
            Self.logger.error("Failed to keep a reply from a notification")
        }
        return reply
    }

    /// MDK has stored the reply, so the chat shows it from now on, or the
    /// profile it was typed for is gone.
    func forgetReply(_ reply: NotificationReply) {
        unsentReplies.remove(reply)
    }

    /// A notification can outlast its profile, and so can a wipe that couldn't
    /// remove everything. `accountRefs` are all the profiles MDK still stores.
    func removeReplies(exceptOf accountRefs: [String]) {
        unsentReplies.removeAll(exceptOf: accountRefs)
    }

    /// A reply MDK didn't store becomes the chat's draft when that is read next.
    func endReply(_ reply: NotificationReply) async {
        sendingReplies.remove(reply.clientToken)
        guard unsentReplies.contains(reply) else { return }
        await loadTasks[reply.accountRef]?.value
        loadedAccounts.remove(reply.accountRef)
        unsentReplyGeneration &+= 1
    }

    func pendingSendHandoff(accountRef: String, groupIdHex: String) -> PendingDraftSendHandoff? {
        pendingSendHandoffs[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
    }

    private func setPendingSendHandoff(_ handoff: PendingDraftSendHandoff?, for key: ConversationDraftKey) {
        guard handoff != nil || pendingSendHandoffs[key] != nil else { return }
        pendingSendHandoffs[key] = handoff
        pendingSendHandoffGeneration &+= 1
    }

    func summary(accountRef: String, groupIdHex: String) -> MessageDraftSummaryFfi? {
        summaries[ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)]
    }

    func snapshot(accountRef: String, groupIdHex: String) async -> ConversationDraftSnapshot? {
        guard case .loaded(let snapshot) = await loadSnapshot(accountRef: accountRef, groupIdHex: groupIdHex)
        else { return nil }
        return snapshot
    }

    /// An edit written with `keepsSavedFiles` (by a composer that hasn't
    /// received the draft) is returned with the saved attachments merged in.
    func loadSnapshot(
        accountRef: String,
        groupIdHex: String,
        surfacesTransientFailures: Bool = false
    ) async -> ConversationDraftLoadResult {
        let epoch = suspensionEpoch
        await loadIfNeeded(accountRef: accountRef)
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        guard !resetPausedKeys.contains(key), !resetKeys.contains(key) else { return .loaded(nil) }
        // The saved draft is still the tapped message; a reopened composer
        // shows what was typed after it.
        if unclaimedSends[key] != nil { return .loaded(typedWhileQueued[key]??.snapshot) }
        // An edit from a composer that hasn't received the saved draft leaves
        // out its files, so it never stands in for the stored draft.
        if let pending = pendingWrites[key], !pending.keepsSavedFiles {
            switch pending.operation {
            case .save(let snapshot):
                return .loaded(snapshot)
            case .delete:
                return .loaded(nil)
            }
        }
        guard let persistence else { return .loaded(nil) }
        loadErrorKeys.remove(key)
        do {
            let loaded: MessageDraftFfi?
            // An earlier edit that kept the files, taken as the read ends.
            var editBeforeRead: PendingWrite?
            if let state = persistence as? AppState {
                let client = try state.currentMarmotClient()
                // Every read holds the write slot: a write landing between its
                // chunks would change the revision they're bound to.
                (loaded, editBeforeRead) = try await readForComposer(key: key, client: client, epoch: epoch)
            } else {
                loaded = try await persistence.loadMessageDraft(accountRef: accountRef, groupIdHex: groupIdHex)
            }
            let attachments = try await MediaDraftProcessor.restoredDraftAttachments(
                from: loaded?.mediaAttachments ?? []
            )
            guard !resetPausedKeys.contains(key), !resetKeys.contains(key) else { return .loaded(nil) }
            // An edit made before the composer received the draft wins, with
            // the saved attachments it lacks.
            if let pending = editBeforeRead {
                let edited: ConversationDraftSnapshot? = switch pending.operation {
                case .save(let snapshot): snapshot
                case .delete: nil
                }
                return .loaded(Self.normalizedSnapshot(ConversationDraftSnapshot(
                    canonicalText: edited?.canonicalText ?? "",
                    replyToMessageIdHex: edited?.replyToMessageIdHex,
                    mediaAttachments: ConversationDraftHydrationGate.attachments(
                        composer: edited?.mediaAttachments ?? [], loaded: attachments)
                )))
            }
            guard let draft = loaded else { return .loaded(nil) }
            return .loaded(Self.normalizedSnapshot(ConversationDraftSnapshot(
                canonicalText: draft.content,
                replyToMessageIdHex: draft.replyToMessageIdHex,
                mediaAttachments: attachments
            )))
        } catch {
            let result = ConversationDraftLoadResult.classify(error)
            // A missing client is covered by the view's readiness gate; only a
            // startup-readiness error that outlives the retry budget surfaces.
            let surfacesTransient = surfacesTransientFailures && error is MarmotKitError
            guard result == .failed || (result == .runtimeUnavailable && surfacesTransient) else {
                if result == .runtimeUnavailable {
                    Self.logger.info("Deferred composer draft hydration until the runtime is ready")
                }
                return result
            }
            loadErrorKeys.insert(key)
            if let state = persistence as? AppState {
                state.present(UserFacingError.toast(title: L10n.string("Couldn't load draft"), error: error))
            }
            Self.logger.error("Failed to hydrate encrypted composer draft")
            // A readiness error that outlived the retries is still transient: the
            // draft is readable once the runtime is, so its files stay kept.
            return result == .failed ? .failed : .runtimeUnavailable
        }
    }

    /// Reads the saved draft for a composer while holding the draft's write
    /// slot: a write in between would change the revision its chunked reads
    /// are bound to. It also waits out a send, which holds the slot until it
    /// settles: read earlier, the composer could restore the message MDK is
    /// sending. And it waits for copies already under way (a previous composer
    /// started them): one landing after the read would put a file in the draft
    /// that this composer doesn't show, and its next save would delete it.
    private func readForComposer(key: ConversationDraftKey, client: MarmotClient, epoch: Int) async throws
        -> (MessageDraftFfi?, PendingWrite?) {
        let read = Task { @MainActor [weak self] () async throws -> (MessageDraftFfi?, PendingWrite?) in
            guard let self else { throw CancellationError() }
            return try await self.readHoldingSlot(key: key, client: client, epoch: epoch)
        }
        hydrationReads[key] = read
        defer { if hydrationReads[key] == read { hydrationReads[key] = nil } }
        do {
            return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
        } catch {
            // Suspension cancels the read and may close storage under a chunk
            // already in flight; that is a cancelled read, retried on resume,
            // never a failed one (which would stop keeping the draft's files).
            if read.isCancelled || Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// Throws `CancellationError` once a suspension has happened since the
    /// read started (`epoch`), including one while it waited: the runtime it
    /// would read through may be closed, and that must not read as a failure.
    /// The selection it read and any earlier edit are taken while it still
    /// holds the slot: a write waiting on it then starts from that revision and
    /// that edit, and nothing older overwrites what the write records.
    private func readHoldingSlot(key: ConversationDraftKey, client: MarmotClient, epoch: Int) async throws
        -> (MessageDraftFfi?, PendingWrite?) {
        func checkSuspension() throws {
            try Task.checkCancellation()
            guard epoch == suspensionEpoch else { throw CancellationError() }
        }
        while activeWrites[key, default: 0] > 0 || runningCopies[key] != nil {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
            try checkSuspension()
        }
        try checkSuspension()
        activeWrites[key, default: 0] += 1
        defer {
            activeWrites[key, default: 0] -= 1
            if activeWrites[key] == 0 {
                activeWrites[key] = nil
                resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            }
        }
        let selected = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        try checkSuspension()
        let loaded = try await readSelectedDraft(client, key.accountRef, selected)
        selections[key] = selected
        pendingConflictBases.removeValue(forKey: key)
        return (loaded, pendingWrites[key].flatMap { $0.keepsSavedFiles ? $0 : nil })
    }

    /// `keepsSavedFiles`: the composer hasn't received the saved draft yet
    /// (its read hasn't finished, or hasn't started), so the write removes
    /// nothing and MDK keeps every attachment the snapshot doesn't name.
    func setDraft(
        _ snapshot: ConversationDraftSnapshot,
        accountRef: String,
        groupIdHex: String,
        keepsSavedFiles: Bool = false
    ) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        if unclaimedSends[key] != nil {
            typedWhileQueued[key] = .some(Self.normalizedSnapshot(snapshot) == nil
                ? nil : RecordedEdit(snapshot: snapshot, keepsSavedFiles: keepsSavedFiles))
            return
        }
        applyDraft(snapshot, key: key, keepsSavedFiles: keepsSavedFiles)
    }

    private func applyDraft(_ snapshot: ConversationDraftSnapshot, key: ConversationDraftKey, keepsSavedFiles: Bool = false) {
        let groupIdHex = key.groupIdHex
        guard !resetPausedKeys.contains(key) else { return }
        resetKeys.remove(key)
        let operation = Self.normalizedSnapshot(snapshot).map(PendingOperation.save) ?? .delete
        if let accepted = acceptedUnrevisionedSends[key] {
            // A composer still showing an accepted custom emoji message (for
            // example on disappear) must not save it back as a draft.
            if case .save(let latest) = operation, Self.isSameSubmission(latest, accepted.submitted) { return }
            acceptedUnrevisionedSends[key] = nil
        }
        if case .delete = operation, suppressEmptyAfterSendKeys.contains(key) { return }
        suppressEmptyAfterSendKeys.remove(key)
        if sendingKeys.contains(key) {
            if case .delete = operation, !editedWhileSending.contains(key) { return }
            editedWhileSending.insert(key)
        }
        // A composer that hasn't received the draft doesn't know its
        // attachments, so it neither starts nor cancels their copies.
        if !keepsSavedFiles {
            if case .save(let saved) = operation {
                stageLargeAttachments(saved.mediaAttachments, key: key)
            } else {
                stageLargeAttachments([], key: key)
            }
        }
        if let pending = pendingWrites[key], pending.operation == operation, pending.keepsSavedFiles == keepsSavedFiles {
            return
        }
        // A copy still running may commit after the summary was taken, so the
        // saved draft can't be assumed to match it until the copy is done.
        if pendingWrites[key] == nil, runningCopies[key] == nil {
            switch operation {
            case .save(let snapshot) where Self.summary(summaries[key], matches: snapshot):
                return
            case .delete where summaries[key] == nil:
                return
            default:
                break
            }
        }

        nextRevision &+= 1
        pendingWrites[key] = PendingWrite(revision: nextRevision, operation: operation, keepsSavedFiles: keepsSavedFiles)
        switch operation {
        case .save(let snapshot):
            summaries[key] = Self.optimisticSummary(
                for: snapshot,
                groupIdHex: groupIdHex,
                existing: summaries[key]
            )
        case .delete:
            summaries[key] = nil
        }
        generation &+= 1
        scheduleSave(for: key)
    }

    func pauseForGroupReset(accountRef: String, groupIdHex: String) async {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        resetPausedKeys.insert(key)
        saveTasks.removeValue(forKey: key)?.cancel()
        if activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
    }

    func finishGroupReset(accountRef: String, groupIdHex: String, succeeded: Bool) {
        let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
        resetPausedKeys.remove(key)
        if succeeded {
            resetKeys.insert(key)
            selections[key] = nil
            pendingConflictBases.removeValue(forKey: key)
            suppressEmptyAfterSendKeys.remove(key)
            conflictedKeys.remove(key)
            pendingWrites[key] = nil
            summaries[key] = nil
            setPendingSendHandoff(nil, for: key)
            generation &+= 1
        } else if pendingWrites[key] != nil {
            scheduleSave(for: key)
        }
    }

    func removeDraft(accountRef: String, groupIdHex: String) {
        guard !resetKeys.contains(ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)) else { return }
        setDraft(
            ConversationDraftSnapshot(
                canonicalText: "",
                replyToMessageIdHex: nil,
                mediaAttachments: []
            ),
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    /// Clears projections after a destructive account wipe. Marmot has already
    /// deleted the account database, so no per-draft binding calls are possible
    /// or necessary here. Drafts still waiting to be moved into Marmot go too,
    /// and replies it hasn't stored; returns false if some may be left in their
    /// files.
    @discardableResult
    func removeDrafts(accountRef: String) async -> Bool {
        let repliesRemoved = unsentReplies.removeAll(accountRef: accountRef)
        let removedAll = await legacyFile.remove(accountRef: accountRef) && repliesRemoved
        let keys = Set(summaries.keys.filter { $0.accountRef == accountRef })
            .union(pendingWrites.keys.filter { $0.accountRef == accountRef })
            .union(selections.keys.filter { $0.accountRef == accountRef })
            .union(pendingConflictBases.keys.filter { $0.accountRef == accountRef })
            .union(pendingSendHandoffs.keys.filter { $0.accountRef == accountRef })
        guard !keys.isEmpty else { return removedAll }
        for key in keys {
            saveTasks.removeValue(forKey: key)?.cancel()
            pendingWrites[key] = nil
            summaries[key] = nil
            selections[key] = nil
            pendingConflictBases.removeValue(forKey: key)
            suppressEmptyAfterSendKeys.remove(key)
            conflictedKeys.remove(key)
            sendingKeys.remove(key)
            editedWhileSending.remove(key)
            acceptedUnrevisionedSends[key] = nil
            setPendingSendHandoff(nil, for: key)
        }
        loadedAccounts.remove(accountRef)
        generation &+= 1
        return removedAll
    }

    func flush() async {
        let keys = Array(pendingWrites.keys)
        for key in keys {
            await flush(key: key, using: nil)
        }
    }

    /// Lifecycle path used while AppState holds a foreground-runtime mutation
    /// lease. The lease keeps the runtime and SQLCipher database alive until all
    /// pending draft writes finish.
    func flush(using client: MarmotClient) async {
        cancelDraftTransfers()
        let keys = Array(pendingWrites.keys)
        for key in keys {
            await flush(key: key, using: client)
        }
    }

    private func applyLoadedSummaries(
        _ loaded: [MessageDraftSummaryFfi],
        accountRef: String
    ) {
        let pendingKeys = Set(pendingWrites.keys)
        summaries = summaries.filter {
            $0.key.accountRef != accountRef || pendingKeys.contains($0.key)
        }
        for summary in loaded {
            let key = ConversationDraftKey(
                accountRef: accountRef,
                groupIdHex: summary.groupIdHex
            )
            if pendingWrites[key] == nil, !resetPausedKeys.contains(key), !resetKeys.contains(key) {
                summaries[key] = summary
            }
        }
        generation &+= 1
    }

    private func scheduleSave(for key: ConversationDraftKey) {
        saveTasks.removeValue(forKey: key)?.cancel()
        saveTasks[key] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.saveDebounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flush(key: key, using: nil)
        }
    }

    private func flush(key: ConversationDraftKey, using client: MarmotClient?) async {
        saveTasks.removeValue(forKey: key)?.cancel()
        guard !sendingKeys.contains(key), !conflictedKeys.contains(key) else { return }
        // A large attachment's copy can start when the last write ends, so wait
        // until no write is running rather than for the current one.
        while activeWrites[key, default: 0] > 0 {
            await withCheckedContinuation { resetWaiters[key, default: []].append($0) }
        }
        guard !resetPausedKeys.contains(key), !sendingKeys.contains(key),
              !conflictedKeys.contains(key), let pending = pendingWrites[key] else { return }
        activeWrites[key, default: 0] += 1
        defer {
            activeWrites[key, default: 0] -= 1
            if activeWrites[key] == 0 {
                activeWrites[key] = nil
                resetWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            }
        }

        do {
            let state = persistence as? AppState
            let lease = try client == nil ? state?.runtimeLifecycle.beginForegroundRuntimeMutation() : nil
            defer { if let lease { state?.runtimeLifecycle.endForegroundRuntimeMutation(lease) } }
            if let liveClient = client ?? lease?.client {
                let saved: SelectedMessageDraftFfi
                if let cached = selections[key] {
                    do {
                        saved = try await performRevisionedWrite(
                            client: liveClient,
                            key: key,
                            selected: cached,
                            pending: pending
                        )
                    } catch MarmotKitError.MessageDraftRevisionConflict {
                        saved = try await reconcileAfterConflict(
                            client: liveClient,
                            key: key,
                            base: cached.draft,
                            rejectedRevision: cached.revision,
                            pending: pending
                        )
                    }
                } else if let deferredBase = pendingConflictBases[key] {
                    saved = try await reconcileAfterConflict(
                        client: liveClient,
                        key: key,
                        base: deferredBase,
                        rejectedRevision: nil,
                        pending: pending
                    )
                } else {
                    let selected = try await liveClient.selectedMessageDraft(
                        accountRef: key.accountRef,
                        groupIdHex: key.groupIdHex
                    )
                    do {
                        saved = try await performRevisionedWrite(
                            client: liveClient,
                            key: key,
                            selected: selected,
                            pending: pending
                        )
                    } catch MarmotKitError.MessageDraftRevisionConflict {
                        saved = try await reconcileAfterConflict(
                            client: liveClient,
                            key: key,
                            base: selected.draft,
                            rejectedRevision: selected.revision,
                            pending: pending
                        )
                    }
                }
                pendingConflictBases.removeValue(forKey: key)
                selections[key] = saved
                if pendingWrites[key]?.revision == pending.revision {
                    if client == nil, case .save(let snapshot) = pending.operation, !pending.keepsSavedFiles {
                        let heldAfterSave = MessageDraftAttachmentInputs.fileBackedIDs(in: saved)
                        if snapshot.mediaAttachments.contains(where: {
                            MessageDraftAttachmentInputs.needsStaging($0) && !heldAfterSave.contains($0.id)
                        }) {
                            stageLargeAttachments(snapshot.mediaAttachments, key: key)
                        }
                    }
                    pendingWrites[key] = nil
                    summaries[key] = Self.summary(for: saved)
                    generation &+= 1
                }
                return
            }
            // Without a runtime (tests' persistence): a supplied client always
            // took the revisioned path above.
            guard let persistence else { return }
            let saved: MessageDraftFfi?
            switch pending.operation {
            case .save(let snapshot):
                saved = try await persistence.persistMessageDraft(
                    accountRef: key.accountRef,
                    groupIdHex: key.groupIdHex,
                    snapshot: snapshot.withInlineAttachments
                )
            case .delete:
                try await persistence.deletePersistedMessageDraft(
                    accountRef: key.accountRef,
                    groupIdHex: key.groupIdHex
                )
                saved = nil
            }

            guard pendingWrites[key]?.revision == pending.revision else { return }
            pendingWrites[key] = nil
            summaries[key] = saved.map(MessageDraftSummaryFfi.init)
            generation &+= 1
        } catch MarmotKitError.MessageDraftRevisionConflict {
            conflictedKeys.insert(key)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Failed to persist encrypted composer draft")
        }
    }

    private func reconcileAfterConflict(
        client: MarmotClient,
        key: ConversationDraftKey,
        base: SelectedMessageDraftContentFfi?,
        rejectedRevision: MessageDraftRevisionFfi?,
        pending: PendingWrite
    ) async throws -> SelectedMessageDraftFfi {
        let fresh: SelectedMessageDraftFfi
        do {
            fresh = try await client.selectedMessageDraft(
                accountRef: key.accountRef,
                groupIdHex: key.groupIdHex
            )
        } catch {
            if pendingConflictBases.index(forKey: key) == nil {
                pendingConflictBases.updateValue(base, forKey: key)
            }
            if let rejectedRevision, selections[key]?.revision === rejectedRevision {
                selections[key] = nil
            }
            throw error
        }
        switch ConversationDraftConflictReconciliation.decide(
            previous: base,
            fresh: fresh.draft,
            intent: pending.reconciliationIntent
        ) {
        case .alreadySatisfied:
            return fresh
        case .retryOnFresh:
            pendingConflictBases.removeValue(forKey: key)
            selections[key] = fresh
            return try await performRevisionedWrite(
                client: client,
                key: key,
                selected: fresh,
                pending: pending
            )
        case .conflict:
            pendingConflictBases.removeValue(forKey: key)
            throw MarmotKitError.MessageDraftRevisionConflict
        }
    }

    private func performRevisionedWrite(
        client: MarmotClient,
        key: ConversationDraftKey,
        selected: SelectedMessageDraftFfi,
        pending: PendingWrite
    ) async throws -> SelectedMessageDraftFfi {
        let draftIDs = selected.draft?.mediaAttachments.map(\.id) ?? []
        // MDK keeps what a save leaves out. A composer that has the draft
        // removes what it no longer shows; one that hasn't received it
        // can't have removed anything.
        let removing = pending.keepsSavedFiles ? [] : draftIDs
        switch pending.operation {
        case .save(let snapshot):
            return try await client.saveMessageDraftIfRevision(
                accountRef: key.accountRef,
                revision: selected.revision,
                snapshot: snapshot,
                // An id never names other bytes, so what the draft holds stays.
                retainedIDs: Set(draftIDs),
                removingUnnamed: removing
            )
        case .delete where pending.keepsSavedFiles && !draftIDs.isEmpty:
            // Clearing the text the composer had keeps the attachments it never received.
            return try await client.saveMessageDraftIfRevision(
                accountRef: key.accountRef,
                revision: selected.revision,
                snapshot: ConversationDraftSnapshot(canonicalText: "", replyToMessageIdHex: nil, mediaAttachments: [])
            )
        case .delete:
            return try await client.clearMessageDraftIfRevision(
                accountRef: key.accountRef,
                revision: selected.revision
            )
        }
    }

    private func migrateLegacyDrafts(accountRef: String) async {
        guard let persistence else { return }
        let entries = await legacyFile.entries(accountRef: accountRef)
        for entry in entries {
            let key = entry.key
            if pendingWrites[key] != nil {
                await legacyFile.remove(key: key)
                continue
            }
            if let summary = summaries[key],
               Self.updatedAtMilliseconds(for: entry) <= summary.updatedAtMs {
                await legacyFile.remove(key: key)
                continue
            }
            guard let text = Self.normalizedLegacyText(entry.text) else {
                await legacyFile.remove(key: key)
                continue
            }

            let selectedMentions = entry.mentions.map {
                ComposerMentionSelection(
                    utf16Location: $0.utf16Location,
                    utf16Length: $0.utf16Length,
                    displayName: $0.displayName,
                    npub: $0.npub
                )
            }
            let canonicalText = ComposerMentionCanonicalizer.canonicalize(
                text,
                candidates: [],
                selectedMentions: selectedMentions,
                rosterResolution: .unresolved
            )
            let snapshot = ConversationDraftSnapshot(
                canonicalText: canonicalText,
                replyToMessageIdHex: nil,
                mediaAttachments: []
            )
            do {
                if let state = persistence as? AppState {
                    let lease = try state.runtimeLifecycle.beginForegroundRuntimeMutation()
                    defer { state.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
                    try await saveIfChatHasNoDraft(snapshot, key: key, client: lease.client)
                } else {
                    let saved = try await persistence.persistMessageDraft(accountRef: accountRef,
                        groupIdHex: key.groupIdHex, snapshot: snapshot)
                    summaries[key] = MessageDraftSummaryFfi(saved)
                }
                generation &+= 1
                await legacyFile.remove(key: key)
            } catch {
                Self.logger.error("Failed to migrate legacy composer draft")
            }
        }
    }

    /// A draft MDK already has always wins over one from device storage.
    private func saveIfChatHasNoDraft(
        _ snapshot: ConversationDraftSnapshot, key: ConversationDraftKey, client: MarmotClient
    ) async throws {
        let selected = try await client.selectedMessageDraft(accountRef: key.accountRef, groupIdHex: key.groupIdHex)
        guard selected.draft == nil else { return }
        let saved = try await client.saveMessageDraftIfRevision(
            accountRef: key.accountRef, revision: selected.revision, snapshot: snapshot)
        selections[key] = saved
        if let hydrated = try await client.hydrateSelectedDraft(accountRef: key.accountRef, selected: saved) {
            summaries[key] = MessageDraftSummaryFfi(hydrated)
        }
    }

    /// Makes the replies MDK didn't store their chat's draft, unless it has
    /// one. Returns false if some have to be tried again.
    private func moveUnsentReplies(accountRef: String) async -> Bool {
        guard let kept = try? unsentReplies.replies(accountRef: accountRef) else { return false }
        let replies = kept.filter { !sendingReplies.contains($0.clientToken) }
        guard !replies.isEmpty, let state = persistence as? AppState else { return true }
        var movedAll = true
        for (groupIdHex, replies) in Dictionary(grouping: replies, by: \.groupIdHex) {
            let key = ConversationDraftKey(accountRef: accountRef, groupIdHex: groupIdHex)
            // What the user did last decides whether the chat has a draft.
            if pendingWrites[key] != nil { await flush(key: key, using: nil) }
            guard pendingWrites[key] == nil else {
                movedAll = false
                continue
            }
            do {
                let lease = try state.runtimeLifecycle.beginForegroundRuntimeMutation()
                defer { state.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
                // iOS can have ended the app after MDK stored a reply.
                var unsent: [String] = []
                for reply in replies where try await lease.client.localSendStatus(
                    accountRef: accountRef, groupIdHex: groupIdHex, clientToken: reply.clientToken) == nil {
                    unsent.append(reply.text)
                }
                if let snapshot = Self.normalizedSnapshot(ConversationDraftSnapshot(
                    canonicalText: unsent.joined(separator: "\n"), replyToMessageIdHex: nil, mediaAttachments: [])) {
                    try await saveIfChatHasNoDraft(snapshot, key: key, client: lease.client)
                    generation &+= 1
                }
            } catch MarmotKitError.UnknownGroup {
                // The chat was deleted, so nothing can show the reply.
            } catch {
                Self.logger.error("Failed to save a reply from a notification as a draft")
                movedAll = false
                continue
            }
            replies.forEach(unsentReplies.remove)
        }
        return movedAll
    }

    private static func summary(for selection: SelectedMessageDraftFfi) -> MessageDraftSummaryFfi? {
        selection.draft.map { draft in
            MessageDraftSummaryFfi(groupIdHex: draft.groupIdHex, content: draft.content,
                replyToMessageIdHex: draft.replyToMessageIdHex,
                mediaAttachments: draft.mediaAttachments.map { MessageDraftAttachmentSummaryFfi(
                    id: $0.id, fileName: $0.fileName, mediaType: $0.mediaType, plaintextSize: $0.plaintextSize) },
                createdAtMs: draft.createdAtMs, updatedAtMs: draft.updatedAtMs)
        }
    }

    private nonisolated static func normalizedSnapshot(
        _ snapshot: ConversationDraftSnapshot
    ) -> ConversationDraftSnapshot? {
        let content = String(snapshot.canonicalText.prefix(maximumCanonicalTextLength))
        let replyToMessageIdHex = Hex.normalized32Bytes(snapshot.replyToMessageIdHex)
        var attachmentIDs = Set<String>()
        let attachments = snapshot.mediaAttachments
            .prefix(MediaDraftProcessor.maxAttachmentCount)
            .filter { attachment in
                let maxBytes = attachment.kind == .image
                    ? MediaDraftProcessor.maxImageAttachmentBytes
                    : MediaDraftProcessor.maxAttachmentBytes
                // A large attachment stays: MDK may hold it as a file. Each save
                // leaves out one it doesn't hold yet (`MessageDraftAttachmentInputs`).
                return attachment.data.count <= maxBytes
                    && attachmentIDs.insert(attachment.id).inserted
                    && attachment.durationSeconds?.isFinite != false
                    && attachment.waveformSamples.allSatisfy(\.isFinite)
            }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || replyToMessageIdHex != nil
                || !attachments.isEmpty
        else { return nil }
        return ConversationDraftSnapshot(
            canonicalText: content,
            replyToMessageIdHex: replyToMessageIdHex,
            mediaAttachments: Array(attachments)
        )
    }

    private nonisolated static func normalizedLegacyText(_ text: String) -> String? {
        let capped = String(text.prefix(ContentSanitizer.maxMessageLength))
        guard !capped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return capped
    }

    private nonisolated static func summary(
        _ summary: MessageDraftSummaryFfi?,
        matches snapshot: ConversationDraftSnapshot
    ) -> Bool {
        guard let summary,
              summary.content == snapshot.canonicalText,
              summary.replyToMessageIdHex == snapshot.replyToMessageIdHex,
              summary.mediaAttachments.count == snapshot.mediaAttachments.count
        else { return false }
        return zip(summary.mediaAttachments, snapshot.mediaAttachments).allSatisfy {
            stored, local in
            stored.id == local.id
                && stored.fileName == local.fileName
                && stored.mediaType == local.mediaType
                && stored.plaintextSize == UInt64(local.data.count)
        }
    }

    private nonisolated static func optimisticSummary(
        for snapshot: ConversationDraftSnapshot,
        groupIdHex: String,
        existing: MessageDraftSummaryFfi?
    ) -> MessageDraftSummaryFfi {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return MessageDraftSummaryFfi(
            groupIdHex: groupIdHex,
            content: snapshot.canonicalText,
            replyToMessageIdHex: snapshot.replyToMessageIdHex,
            mediaAttachments: snapshot.mediaAttachments.map {
                MessageDraftAttachmentSummaryFfi(
                    id: $0.id,
                    fileName: $0.fileName,
                    mediaType: $0.mediaType,
                    plaintextSize: UInt64($0.data.count)
                )
            },
            createdAtMs: existing?.createdAtMs ?? now,
            updatedAtMs: now
        )
    }

    private nonisolated static func updatedAtMilliseconds(
        for entry: LegacyConversationDraftEntry
    ) -> Int64 {
        let (milliseconds, overflow) = entry.updatedAt.multipliedReportingOverflow(by: 1_000)
        guard !overflow, milliseconds <= UInt64(Int64.max) else { return Int64.max }
        return Int64(milliseconds)
    }

    private nonisolated static func defaultLegacyFileURL() -> URL {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return root
            .appendingPathComponent("White Noise", isDirectory: true)
            .appendingPathComponent("Drafts", isDirectory: true)
            .appendingPathComponent("conversation-drafts.json", isDirectory: false)
    }
}

private extension MessageDraftSummaryFfi {
    init(_ draft: MessageDraftFfi) {
        self.init(
            groupIdHex: draft.groupIdHex,
            content: draft.content,
            replyToMessageIdHex: draft.replyToMessageIdHex,
            mediaAttachments: draft.mediaAttachments.map {
                MessageDraftAttachmentSummaryFfi(
                    id: $0.id,
                    fileName: $0.fileName,
                    mediaType: $0.mediaType,
                    plaintextSize: UInt64($0.plaintext.count)
                )
            },
            createdAtMs: draft.createdAtMs,
            updatedAtMs: draft.updatedAtMs
        )
    }
}

extension AppState: ConversationDraftPersistence {
    func loadMessageDraftSummaries(accountRef: String) async throws
        -> [MessageDraftSummaryFfi]
    {
        let lease = try runtimeLifecycle.beginForegroundRuntimeMutation()
        defer { runtimeLifecycle.endForegroundRuntimeMutation(lease) }
        return try await lease.client.messageDrafts(accountRef: accountRef)
    }

    func loadMessageDraft(accountRef: String, groupIdHex: String) async throws
        -> MessageDraftFfi?
    {
        let lease = try runtimeLifecycle.beginForegroundRuntimeMutation()
        defer { runtimeLifecycle.endForegroundRuntimeMutation(lease) }
        return try await lease.client.messageDraft(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }

    func persistMessageDraft(
        accountRef: String,
        groupIdHex: String,
        snapshot: ConversationDraftSnapshot
    ) async throws -> MessageDraftFfi {
        let lease = try runtimeLifecycle.beginForegroundRuntimeMutation()
        defer { runtimeLifecycle.endForegroundRuntimeMutation(lease) }
        return try await lease.client.saveMessageDraft(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            content: snapshot.canonicalText,
            replyToMessageIdHex: snapshot.replyToMessageIdHex,
            mediaAttachments: snapshot.withInlineAttachments.mediaAttachments.map(\.messageDraftAttachment)
        )
    }

    func deletePersistedMessageDraft(accountRef: String, groupIdHex: String) async throws {
        let lease = try runtimeLifecycle.beginForegroundRuntimeMutation()
        defer { runtimeLifecycle.endForegroundRuntimeMutation(lease) }
        try await lease.client.deleteMessageDraft(
            accountRef: accountRef,
            groupIdHex: groupIdHex
        )
    }
}
