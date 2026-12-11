import Foundation
import MarmotKit
import Synchronization
import Testing
@testable import whitenoise_ios

struct ChatListJumpToTopTests {
    @Test func hysteresisShowsAtFivePreservesDeadBandAndHidesAtTwo() {
        // Hidden while near the top (indices 0...4).
        for index in 0..<5 {
            #expect(!ChatListJumpToTopPresentation.isVisible(
                previous: false,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 20
            ))
        }

        // Shows once scrolled five or more rows down.
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: 5,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 20
        ))

        // Dead band (indices 3...4) preserves previous visibility to prevent flicker.
        for index in [4, 3] {
            #expect(ChatListJumpToTopPresentation.isVisible(
                previous: true,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 20
            ))
            #expect(!ChatListJumpToTopPresentation.isVisible(
                previous: false,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 20
            ))
        }

        // Hides when returning within the first two rows (indices 0...2).
        for index in [2, 1, 0] {
            #expect(!ChatListJumpToTopPresentation.isVisible(
                previous: true,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 20
            ))
        }
    }

    @Test func showsWheneverWindowHasEarlierPagesAndHidesInSelectionOrEmptyList() {
        // Even at row 0 of a paged window, hasMoreBefore means real top is above.
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: 0,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 50
        ))

        // Multi-selection always suppresses the jump-to-top button.
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: 25,
            hasMoreBefore: true,
            selectionActive: true,
            rowCount: 50
        ))

        // Empty list always suppresses the jump-to-top button.
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: nil,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 0
        ))

        // Missing anchor preserves prior visibility when no earlier page exists.
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: nil,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 20
        ))
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: nil,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 20
        ))
    }

    @MainActor @Test func returnWindowToTopIssuedDuringForwardPageLandsAtRealTop() async throws {
        let appState = AppState.test()
        let account = AccountSummaryFfi(
            label: "account",
            accountIdHex: "owner",
            localSigning: true,
            signedOut: false,
            running: true
        )
        appState.accountStore.accounts = [account]

        func makeSnapshot(_ range: Range<Int>, sequence: UInt64) -> ChatListWindowSnapshotFfi {
            ChatListWindowSnapshotFfi(
                subscriptionGeneration: "window",
                sequence: sequence,
                view: .chats,
                rows: presentedChatSnapshot(range.map { chatListRow(groupIdHex: "chat-\($0)", title: "Chat \($0)") }).rows,
                hasMoreBefore: range.lowerBound > 0,
                hasMoreAfter: true,
                anchor: range.lowerBound == 0 ? .top : .retained(groupIdHex: "chat-\(range.lowerBound)", index: 0)
            )
        }

        let initialSnapshot = makeSnapshot(0..<200, sequence: 0)
        let pagedSnapshot = makeSnapshot(50..<250, sequence: 1)
        let topSnapshot = makeSnapshot(0..<200, sequence: 2)

        let pageStarted = TestLatch()
        let pageRelease = TestLatch()
        let feed = GatedPagingWindowFeed(
            initial: initialSnapshot,
            onPage: {
                pageStarted.signal()
                try await pageRelease.wait()
                return pagedSnapshot
            },
            onReturnToTop: {
                topSnapshot
            }
        )
        let projection = ChatListProjectionDouble()
        projection.openWindow = { _, _ in feed }

        let model = ChatsListViewModel(appState: appState, projectionClient: { _ in projection })
        appState.setAppSceneActive(true)
        await model.bind(accountRef: "owner", mode: .window(.chats))
        try await eventually { model.windowSnapshot?.rows.count == 200 }
        #expect(model.windowSnapshot?.hasMoreBefore == false)

        // Start a forward page that evicts chat-0 and sets hasMoreBefore = true.
        let pagingTask = Task { @MainActor in
            await model.pageWindow(.forward)
        }
        try await pageStarted.wait()

        // Calling returnWindowToTop() while the forward page is in flight queues
        // behind the page command and restores the real top (chat-0, hasMoreBefore == false).
        let returnTopTask = Task { @MainActor in
            await model.returnWindowToTop()
        }

        pageRelease.signal()
        await pagingTask.value
        await returnTopTask.value

        #expect(model.windowSnapshot?.hasMoreBefore == false)
        #expect(model.items.first?.id == "chat-0")

        await model.bind(accountRef: nil)
    }
}

private final class GatedPagingWindowFeed: ChatListWindowFeed, Sendable {
    private let initial: ChatListWindowSnapshotFfi
    private let onPage: @Sendable () async throws -> ChatListWindowSnapshotFfi
    private let onReturnToTop: @Sendable () async throws -> ChatListWindowSnapshotFfi
    private let reader = Mutex<CheckedContinuation<ChatListWindowSnapshotFfi?, any Error>?>(nil)

    init(
        initial: ChatListWindowSnapshotFfi,
        onPage: @escaping @Sendable () async throws -> ChatListWindowSnapshotFfi,
        onReturnToTop: @escaping @Sendable () async throws -> ChatListWindowSnapshotFfi
    ) {
        self.initial = initial
        self.onPage = onPage
        self.onReturnToTop = onReturnToTop
    }

    func snapshot() -> ChatListWindowSnapshotFfi? { initial }

    func nextCancellable() async throws -> ChatListWindowSnapshotFfi? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyCancelled = Task.isCancelled
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    reader.withLock { $0 = continuation }
                }
            }
        } onCancel: {
            let pending = reader.withLock { current -> CheckedContinuation<ChatListWindowSnapshotFfi?, any Error>? in
                defer { current = nil }
                return current
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    func setVisibleAnchor(sequence: UInt64, groupIdHex: String) async throws -> ChatListWindowSnapshotFfi {
        initial
    }

    func page(sequence: UInt64, direction: ChatListPageDirectionFfi, count: UInt32) async throws -> ChatListWindowSnapshotFfi {
        try await onPage()
    }

    func returnToTop(sequence: UInt64) async throws -> ChatListWindowSnapshotFfi {
        try await onReturnToTop()
    }

    func close() {
        let pending = reader.withLock { current -> CheckedContinuation<ChatListWindowSnapshotFfi?, any Error>? in
            defer { current = nil }
            return current
        }
        pending?.resume(returning: nil)
    }
}
