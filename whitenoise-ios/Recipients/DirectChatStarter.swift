import Foundation
import MarmotKit

/// Failure taxonomy for starting a direct chat. On this path a recipient
/// whose identity resolves but who has no usable messaging setup gets an
/// invite prompt, not an error: `MissingKeyPackage`, `InvalidKeyPackageEvent`,
/// and post-resolution `InvalidIdentity` all mean "not reachable on White
/// Noise yet". A recipient with only outdated KeyPackages is on White Noise
/// and needs to update, so that stays a retryable error. Group-membership
/// mutations keep their strict error mapping.
nonisolated enum StartChatFailurePresentation {
    enum Failure: Equatable {
        case missingSetup
        case other(message: String)
    }

    static func failure(for error: Error) -> Failure {
        if let unavailable = error as? GroupMembersUnavailableError {
            return failure(for: unavailable)
        }
        guard let marmotError = error as? MarmotKitError else {
            return .other(message: UserFacingError.message(for: error))
        }
        switch marmotError {
        case .MissingKeyPackage(_, .obsoleteOnly):
            return .other(message: UserFacingError.message(for: marmotError))
        case .MissingKeyPackage, .InvalidKeyPackageEvent, .InvalidIdentity:
            return .missingSetup
        default:
            return .other(message: UserFacingError.message(for: marmotError))
        }
    }

    /// A separate chat's create reached nobody. Only a person with no
    /// White Noise setup at all gets the invite prompt.
    private static func failure(for unavailable: GroupMembersUnavailableError) -> Failure {
        guard let outcome = unavailable.skipped.first else {
            return .other(message: UserFacingError.message(for: unavailable))
        }
        switch outcome.status {
        case .missingKeyPackage, .invalidKeyPackage:
            return .missingSetup
        case .selected, .obsoleteKeyPackage, .incompatibleKeyPackage, .missingInboxRoute, .incomplete:
            return .other(message: UserFacingError.message(for: unavailable))
        }
    }

    static func inviteDetail(recipientName: String?) -> String {
        if let recipientName, !recipientName.isEmpty {
            return L10n.formatted(
                "%@ isn't on White Noise yet. Share the app so you can chat securely.",
                recipientName
            )
        }
        return L10n.string("They aren't on White Noise yet. Share the app so you can chat securely.")
    }

    static func inviteMessage() -> String {
        L10n.string("Let's chat on White Noise — private, secure messaging. Get it at https://whitenoise.chat and share your profile QR with me.")
    }
}

/// Inline follow-up after a failed chat start, shared by New Message and the
/// profile surface: an invite prompt when the recipient has no usable
/// messaging setup, an error with retry otherwise. Carries the start inputs
/// so Retry can re-run the same attempt.
nonisolated struct StartChatPrompt: Equatable {
    enum Kind: Equatable {
        case invite
        case error(message: String)
    }

    let kind: Kind
    let recipientName: String?
    let accountIdHex: String
    let memberRef: String
    let existingGroupIdHex: String?
    /// Retry repeats an explicit "Start New Conversation", not the canonical chat.
    var startsSeparateChat = false

    static func kind(for failure: StartChatFailurePresentation.Failure) -> Kind {
        switch failure {
        case .missingSetup:
            return .invite
        case .other(let message):
            return .error(message: message)
        }
    }
}

/// Starts (or reopens) a direct chat with one person. Owns the flow-level
/// in-flight guard so a fast double-tap — on the same row or a different one —
/// can't create two groups, and reports a row-scoped identity so only the
/// tapped person's row shows progress.
@MainActor
@Observable
final class DirectChatStarter {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    enum Outcome: Equatable {
        case opened(groupIdHex: String)
        /// MDK reused or created the canonical direct chat.
        case started(groupIdHex: String)
        case created(groupIdHex: String)
        case failed(StartChatFailurePresentation.Failure)
        /// Another start was already in flight; nothing happened.
        case ignored
    }

    /// Account id of the person whose start is in flight, for row-scoped
    /// progress. `nil` when idle.
    private(set) var creatingAccountIdHex: String?

    var isCreating: Bool { creatingAccountIdHex != nil }

    /// Support opens quietly while other entry points keep their existing feedback.
    var playsSuccessHaptic = true

    /// The canonical direct chat MDK reused or created, with its chat-list row
    /// when a read right after could supply one.
    struct StartedDirectChat: Equatable {
        let groupIdHex: String
        let chatListRow: ChatListRowFfi?
    }

    /// Reuses or creates the canonical direct chat with `memberRef` (hex or npub).
    typealias StartDirect = @MainActor (
        _ appState: AppState,
        _ accountRef: String,
        _ memberRef: String
    ) async throws -> StartedDirectChat

    /// Creates a separate unnamed two-member group for `accountRef` and `memberRef`.
    typealias CreateGroup = @MainActor (
        _ appState: AppState,
        _ accountRef: String,
        _ memberRef: String
    ) async throws -> CreatedGroupFfi

    @ObservationIgnored private let startDirect: StartDirect
    @ObservationIgnored private let createGroup: CreateGroup

    init(
        startDirect: @escaping StartDirect = DirectChatStarter.startDirectInMarmot,
        createGroup: @escaping CreateGroup = DirectChatStarter.createGroupInMarmot
    ) {
        self.startDirect = startDirect
        self.createGroup = createGroup
    }

    /// MDK looks up and creates on the account worker, so a retry after a
    /// cancellation or lost response reuses the same chat. Its row seeds the
    /// creation cache; if the read fails, Chats falls back to a keyed read.
    private static func startDirectInMarmot(
        appState: AppState,
        accountRef: String,
        memberRef: String
    ) async throws -> StartedDirectChat {
        let client = try appState.currentMarmotClient()
        let groupIdHex = try await client.startDirectConversation(
            accountRef: accountRef,
            peerAccountId: memberRef
        )
        appState.attachmentPolicyBridge.refreshContactsIfChanged()
        let row = try? await client.chatListRow(accountRef: accountRef, groupIdHex: groupIdHex)
        return StartedDirectChat(groupIdHex: groupIdHex, chatListRow: row ?? nil)
    }

    /// Options for an explicit second chat with the same person. Both people
    /// found it as admins, matching the canonical direct chat MDK creates, so
    /// the other person can change the timer, name and members.
    static func separateChatOptions(memberRef: String) -> CreateGroupOptionsFfi {
        CreateGroupOptionsFfi(
            description: nil,
            initialImage: nil,
            disappearingMessageSecs: 0,
            initialAdmins: [memberRef]
        )
    }

    private static func createGroupInMarmot(
        appState: AppState,
        accountRef: String,
        memberRef: String
    ) async throws -> CreatedGroupFfi {
        try await appState.currentMarmotClient().createGroupWithOptionsDetailed(
            accountRef: accountRef,
            name: "",
            memberRefs: [memberRef],
            options: separateChatOptions(memberRef: memberRef)
        ).requireCreated()
    }

    /// Opens `existingGroupIdHex` when the person already shares an open
    /// direct chat. Otherwise starts the canonical direct chat, or, for an
    /// explicit "Start New Conversation", creates a separate unnamed
    /// two-member group. The guard is taken synchronously before the first await.
    func start(
        accountIdHex: String,
        memberRef: String,
        existingGroupIdHex: String?,
        startsSeparateChat: Bool = false,
        using appState: AppState
    ) async -> Outcome {
        guard creatingAccountIdHex == nil else { return .ignored }
        guard let accountRef = appState.activeAccountRef else {
            return .failed(.other(message: L10n.string("No active account is selected.")))
        }
        if let existingGroupIdHex {
            appState.noteDirectChatPeer(
                accountRef: accountRef,
                groupIdHex: existingGroupIdHex,
                peerAccountIdHex: accountIdHex
            )
            return .opened(groupIdHex: existingGroupIdHex)
        }
        creatingAccountIdHex = accountIdHex
        defer { creatingAccountIdHex = nil }
        let performance = HostActionPerformance.begin()
        do {
            let groupIdHex: String
            let row: ChatListRowFfi?
            if startsSeparateChat {
                let created = try await createGroup(appState, accountRef, memberRef)
                (groupIdHex, row) = (created.groupIdHex, created.chatListRow)
            } else {
                let started = try await startDirect(appState, accountRef, memberRef)
                (groupIdHex, row) = (started.groupIdHex, started.chatListRow)
            }
            if let row {
                appState.noteCreatedChatListRow(accountRef: accountRef, row: row)
            }
            HostActionPerformance.groupBecameCanonical(
                groupIdHex: groupIdHex,
                since: performance
            )
            appState.noteDirectChatPeer(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                peerAccountIdHex: accountIdHex
            )
            return startsSeparateChat ? .created(groupIdHex: groupIdHex) : .started(groupIdHex: groupIdHex)
        } catch {
            let named = (error as? GroupMembersUnavailableError)?.naming {
                appState.knownDisplayName(forAccountIdHex: $0)
            }
            return .failed(StartChatFailurePresentation.failure(for: named ?? error))
        }
    }

    enum MappedOutcome: Equatable {
        case open(groupIdHex: String)
        case prompt(StartChatPrompt)
        case ignored
    }

    /// `start` plus haptics and prompt mapping — the shape both New Message
    /// and the profile surface consume.
    func startMapped(
        accountIdHex: String,
        memberRef: String,
        existingGroupIdHex: String?,
        startsSeparateChat: Bool = false,
        using appState: AppState
    ) async -> MappedOutcome {
        let outcome = await start(
            accountIdHex: accountIdHex,
            memberRef: memberRef,
            existingGroupIdHex: existingGroupIdHex,
            startsSeparateChat: startsSeparateChat,
            using: appState
        )
        switch outcome {
        case .opened(let groupIdHex), .started(let groupIdHex), .created(let groupIdHex):
            if playsSuccessHaptic { Haptics.success() }
            return .open(groupIdHex: groupIdHex)
        case .failed(let failure):
            Haptics.error()
            return .prompt(StartChatPrompt(
                kind: StartChatPrompt.kind(for: failure),
                recipientName: appState.knownDisplayName(forAccountIdHex: accountIdHex),
                accountIdHex: accountIdHex,
                memberRef: memberRef,
                existingGroupIdHex: existingGroupIdHex,
                startsSeparateChat: startsSeparateChat
            ))
        case .ignored:
            return .ignored
        }
    }
}
