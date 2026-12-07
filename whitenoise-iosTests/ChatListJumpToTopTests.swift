import MarmotKit
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

struct ChatListJumpToTopTests {
    @Test func visibilityFollowsShowAtFiveAndHideAtTwoHysteresis() {
        // Starts hidden at the top and stays hidden through the dead band when scrolling down.
        var visible = false
        for index in 0..<5 {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(!visible, "Expected hidden while descending at index \(index)")
        }

        // Crosses the show threshold at index 5.
        visible = ChatListJumpToTopPresentation.isVisible(
            previous: visible,
            firstVisibleIndex: 5,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 30
        )
        #expect(visible)

        // Remains visible inside the dead band (indices 4 and 3) when scrolling back up.
        for index in [4, 3] {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(visible, "Expected sticky visibility in dead band at index \(index)")
        }

        // Hides once back within the first two rows (index <= 2).
        visible = ChatListJumpToTopPresentation.isVisible(
            previous: visible,
            firstVisibleIndex: 2,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 30
        )
        #expect(!visible)

        // Remains hidden if nudging back into the dead band from the top.
        for index in [3, 4] {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(!visible, "Expected hidden when nudging into dead band from top at index \(index)")
        }
    }

    @Test func windowedListWithEarlierPagesShowsControlEvenAtLocalRowZero() {
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: 0,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 25
        ))
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: nil,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 25
        ))
    }

    @Test func selectionModeAndEmptyListAlwaysSuppressControl() {
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: 20,
            hasMoreBefore: true,
            selectionActive: true,
            rowCount: 50
        ))
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: 10,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 0
        ))
    }

    @Test func actionTargetsRealWindowTopOrShortDeepScrollSnapAndHonorsReduceMotion() {
        // Window paged past the top must ask MDK to return the window to top.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 1,
            hasMoreBefore: true,
            rowCount: 50,
            reduceMotion: false
        ) == .returnWindowToTop)

        // Deep local scroll snaps to index 10 before animating to row 0.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 25,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: false
        ) == .scrollToTop(snapIndex: ChatListJumpToTopPresentation.snapBeforeAnimateIndex, animated: true))

        // Shallow scroll animates directly without snapping.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 8,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: false
        ) == .scrollToTop(snapIndex: nil, animated: true))

        // Reduce Motion jumps straight to top without animation or intermediate snap.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 25,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: true
        ) == .scrollToTop(snapIndex: nil, animated: false))

        // Empty list produces no action.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: nil,
            hasMoreBefore: false,
            rowCount: 0,
            reduceMotion: false
        ) == .none)
    }

    @Test func firstVisibleIndexResolvesAnchorAcrossDisplayOrder() {
        let ids = ["pinned-1", "pinned-2", "chat-3", "chat-4", "chat-5", "chat-6"]
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "pinned-1", in: ids) == 0)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "chat-6", in: ids) == 5)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "missing", in: ids) == nil)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: nil, in: ids) == nil)
    }

    @MainActor @Test func jumpToTopButtonMeetsTapTargetAndRespectsDynamicTypeAndRTL() async throws {
        for (size, direction) in [
            (DynamicTypeSize.large, LayoutDirection.leftToRight),
            (DynamicTypeSize.accessibility5, LayoutDirection.leftToRight),
            (DynamicTypeSize.large, LayoutDirection.rightToLeft)
        ] {
            var tapped = false
            var buttonFrame = CGRect.zero
            let host = UIHostingController(rootView:
                ZStack {
                    Color.clear
                }
                .frame(width: 390, height: 600)
                .overlay(alignment: .bottomTrailing) {
                    WNIconButton(title: "Scroll to top", systemImage: "arrow.up") {
                        tapped = true
                    }
                    .accessibilityLabel(L10n.string("Scroll to top"))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { buttonFrame = $0 }
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                }
                .environment(\.dynamicTypeSize, size)
                .environment(\.layoutDirection, direction)
            )
            try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 390, height: 600)) { window in
                try await settleLayout(window) { buttonFrame.width > 0 && buttonFrame.height > 0 }
                // Accessible 44pt+ tap target (including at AX5 without unbounded explosion).
                #expect(buttonFrame.width >= 44)
                #expect(buttonFrame.height >= 44)
                #expect(buttonFrame.width <= 80)
                #expect(buttonFrame.minX >= 0 && buttonFrame.maxX <= 390)
                if direction == .leftToRight {
                    #expect(buttonFrame.midX > 200)
                } else {
                    #expect(buttonFrame.midX < 190)
                }
                #expect(!tapped)
            }
        }
    }

    @Test func postJumpReconciliationHandlesEvictionAndNewerTopRow() {
        // Still at the newest row with no earlier pages.
        #expect(ChatListJumpToTopPresentation.postJumpReconciliation(
            targetTopID: "chat-0",
            currentRowIDs: ["chat-0", "chat-1", "chat-2"],
            hasMoreBefore: false
        ) == .complete)

        // Concurrent forward page shifted the window and set hasMoreBefore == true:
        // must reload authoritative top window.
        #expect(ChatListJumpToTopPresentation.postJumpReconciliation(
            targetTopID: "chat-0",
            currentRowIDs: ["chat-50", "chat-51"],
            hasMoreBefore: true
        ) == .returnWindowToTop)

        // Live update inserted a newer chat at row 0 while jumping: re-aim to newest.
        #expect(ChatListJumpToTopPresentation.postJumpReconciliation(
            targetTopID: "chat-0",
            currentRowIDs: ["chat-new", "chat-0", "chat-1"],
            hasMoreBefore: false
        ) == .reaimTop("chat-new"))
    }

    @MainActor @Test func programmaticScrollTokenSuppressesWindowRestoreAndIsolatesCancellation() {
        let viewport = ChatListViewport()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        scrollView.contentSize = CGSize(width: 390, height: 2_400)
        scrollView.contentOffset = CGPoint(x: 0, y: 500)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.addSubview(scrollView)
        window.makeKeyAndVisible()

        let anchorView = ChatListAnchorView()
        anchorView.groupId = "chat-5"
        anchorView.sequence = 1
        anchorView.frame = CGRect(x: 0, y: 500, width: 390, height: 60)
        scrollView.addSubview(anchorView)
        viewport.register(anchorView)

        let token1 = viewport.beginProgrammaticScroll()
        #expect(viewport.isProgrammaticScrollActive)

        // A live snapshot arriving while programmatic scroll is active must be suppressed.
        let liveSnapshot = ChatListWindowSnapshotFfi(
            subscriptionGeneration: "window",
            sequence: 2,
            view: .chats,
            rows: presentedChatSnapshot([chatListRow(groupIdHex: "chat-5", title: "Chat 5")]).rows,
            hasMoreBefore: false,
            hasMoreAfter: false,
            anchor: .retained(groupIdHex: "chat-5", index: 0)
        )
        viewport.prepare(for: liveSnapshot)

        // Starting a second jump replaces token1; cancelling jump 1 must NOT clear token2.
        let token2 = viewport.beginProgrammaticScroll()
        viewport.endProgrammaticScroll(token1)
        #expect(viewport.isProgrammaticScrollActive)

        // Releasing token2 clears programmatic suppression.
        viewport.endProgrammaticScroll(token2)
        #expect(!viewport.isProgrammaticScrollActive)
    }

    @MainActor @Test func waitForPendingWindowCommandsReconcilesInFlightForwardPageBeforeChoosingAction() async throws {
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

        // Start a forward page that will evict chat-0 and set hasMoreBefore = true.
        let pagingTask = Task { @MainActor in
            await model.pageWindow(.forward)
        }
        try await pageStarted.wait()

        // Tapping jump-to-top while paging is in flight must reconcile the pending
        // page first rather than selecting a stale local scroll to chat-0.
        let jumpTask = Task { @MainActor in
            await model.waitForPendingWindowCommands()
            let hasMoreBefore = model.windowSnapshot?.hasMoreBefore == true
            let action = ChatListJumpToTopPresentation.action(
                firstVisibleIndex: 10,
                hasMoreBefore: hasMoreBefore,
                rowCount: model.items.count,
                reduceMotion: false
            )
            if action == .returnWindowToTop {
                await model.returnWindowToTop()
            }
            return action
        }

        pageRelease.signal()
        await pagingTask.value
        let chosenAction = await jumpTask.value

        #expect(chosenAction == .returnWindowToTop)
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
