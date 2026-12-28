@testable import whitenoise_ios
import MarmotKit
import Synchronization
import Testing

/// Stands in for Marmot behind a `ChatsListViewModel`'s windowed list and row
/// refresh. Tests replace either read at any point; a read the test didn't set
/// records an issue.
@MainActor
final class ChatListProjectionDouble: ChatListProjectionClient {
    var presentedRow: @MainActor (_ accountRef: String, _ groupIdHex: String) async throws -> PresentedChatRowFfi? = { _, _ in
        Issue.record("unexpected presented row read")
        return nil
    }

    var presentedList: @MainActor (_ accountRef: String, _ includeArchived: Bool) async throws -> PresentedChatListSnapshotFfi = { _, _ in
        Issue.record("unexpected complete chat list read")
        throw CancellationError()
    }

    var openWindow: @MainActor (_ accountRef: String, _ view: ChatListViewFfi) async throws -> any ChatListWindowFeed = { _, _ in
        Issue.record("unexpected chat-list window open")
        throw CancellationError()
    }

    var setManuallyUnread: @MainActor (_ accountRef: String, _ groupIdHex: String, _ manuallyUnread: Bool) async throws
        -> ChatListRowFfi? = { _, _, _ in
            Issue.record("unexpected manual unread change")
            return nil
        }

    func setChatManuallyUnread(accountRef: String, groupIdHex: String, manuallyUnread: Bool) async throws -> ChatListRowFfi? {
        try await setManuallyUnread(accountRef, groupIdHex, manuallyUnread)
    }

    func presentedChatListRow(accountRef: String, groupIdHex: String) async throws -> PresentedChatRowFfi? {
        try await presentedRow(accountRef, groupIdHex)
    }

    func presentedChatList(accountRef: String, includeArchived: Bool) async throws -> PresentedChatListSnapshotFfi {
        try await presentedList(accountRef, includeArchived)
    }

    func openChatListWindowFeed(accountRef: String, view: ChatListViewFfi) async throws -> any ChatListWindowFeed {
        try await openWindow(accountRef, view)
    }
}

/// A chat list bound to a window feed that starts with `rows`. The view model holds
/// AppState weakly, so callers keep the returned appState alive for the whole test.
@MainActor
func boundChatList(rows: [ChatListRowFfi], account: String = "owner") async throws
    -> (model: ChatsListViewModel, projection: ChatListProjectionDouble, appState: AppState)
{
    let appState = AppState.test()
    let feed = ChatListWindowFeedDouble(initial: ChatListWindowSnapshotFfi(
        subscriptionGeneration: "window", sequence: 0, view: .chats,
        rows: presentedChatSnapshot(rows).rows,
        hasMoreBefore: false, hasMoreAfter: false, anchor: .top
    ))
    let projection = ChatListProjectionDouble()
    projection.openWindow = { _, _ in feed }
    let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
    appState.setAppSceneActive(true)
    await model.bind(accountRef: account, mode: .window(.chats))
    try await eventually {
        rows.allSatisfy { row in
            model.item(groupIdHex: row.groupIdHex) != nil
                && model.item(groupIdHex: row.groupIdHex)?.row.manuallyMarkedUnread == row.manuallyMarkedUnread
        }
    }
    return (model, projection, appState)
}

/// An open chat-list window whose updates and command results the test supplies.
final class ChatListWindowFeedDouble: ChatListWindowFeed {
    private struct State {
        var updates: [ChatListWindowSnapshotFfi] = []
        var reader: CheckedContinuation<ChatListWindowSnapshotFfi?, any Error>?
        var commandResults: [ChatListWindowSnapshotFfi] = []
    }

    private let initial: ChatListWindowSnapshotFfi
    private let state = Mutex(State())

    init(initial: ChatListWindowSnapshotFfi) {
        self.initial = initial
    }

    /// Delivers `update` to the view model's update loop.
    func send(_ update: ChatListWindowSnapshotFfi) {
        let reader = state.withLock { state in
            guard let reader = state.reader else {
                state.updates.append(update)
                return nil as CheckedContinuation<ChatListWindowSnapshotFfi?, any Error>?
            }
            state.reader = nil
            return reader
        }
        reader?.resume(returning: update)
    }

    /// Makes the next window command (anchor, page or return to top) return `result`.
    func enqueueCommandResult(_ result: ChatListWindowSnapshotFfi) {
        state.withLock { $0.commandResults.append(result) }
    }

    /// Command results queued with `enqueueCommandResult` that no command has used yet.
    var unusedCommandResults: Int {
        state.withLock { $0.commandResults.count }
    }

    func snapshot() -> ChatListWindowSnapshotFfi? {
        initial
    }

    func nextCancellable() async throws -> ChatListWindowSnapshotFfi? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready: Result<ChatListWindowSnapshotFfi?, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if !state.updates.isEmpty { return .success(state.updates.removeFirst()) }
                    state.reader = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let reader = state.withLock { state in
                defer { state.reader = nil }
                return state.reader
            }
            reader?.resume(throwing: CancellationError())
        }
    }

    func setVisibleAnchor(sequence: UInt64, groupIdHex: String) async throws -> ChatListWindowSnapshotFfi {
        try nextCommandResult()
    }

    func page(sequence: UInt64, direction: ChatListPageDirectionFfi, count: UInt32) async throws
        -> ChatListWindowSnapshotFfi
    {
        try nextCommandResult()
    }

    func returnToTop(sequence: UInt64) async throws -> ChatListWindowSnapshotFfi {
        try nextCommandResult()
    }

    private func nextCommandResult() throws -> ChatListWindowSnapshotFfi {
        guard let result = state.withLock({ $0.commandResults.isEmpty ? nil : $0.commandResults.removeFirst() }) else {
            Issue.record("unexpected chat-list window command")
            throw CancellationError()
        }
        return result
    }
}
