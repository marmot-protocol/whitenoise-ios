import Foundation
import SwiftUI

/// Pure visibility, scroll-action, and post-jump reconciliation policy for the
/// chat-list jump-to-top button (#805). Mirrors Android's show-at-5 / hide-at-2
/// hysteresis (`ChatsScreen.kt`, Android #413) and short-motion deep-scroll snap
/// while honoring windowed MDK chat lists and concurrent paging.
nonisolated enum ChatListJumpToTopPresentation {
    static let showThresholdIndex = 5
    static let hideThresholdIndex = 2
    static let snapBeforeAnimateIndex = 10

    enum Action: Equatable, Sendable {
        case none
        case returnWindowToTop
        case scrollToTop(snapIndex: Int?, animated: Bool)
    }

    enum PostJumpReconciliation: Equatable, Sendable {
        /// The jumped-to row is still at the top of the newest window.
        case complete
        /// Concurrent pagination shifted the window so earlier pages exist
        /// (`hasMoreBefore == true`); reload the authoritative top window.
        case returnWindowToTop
        /// A newer chat arrived at the top of the current window during the
        /// jump; re-aim to that row.
        case reaimTop(String)
    }

    static func isVisible(
        previous: Bool,
        firstVisibleIndex: Int?,
        hasMoreBefore: Bool,
        selectionActive: Bool,
        rowCount: Int
    ) -> Bool {
        guard !selectionActive, rowCount > 0 else { return false }
        if hasMoreBefore { return true }
        guard let firstVisibleIndex else { return previous }
        if firstVisibleIndex >= showThresholdIndex { return true }
        if firstVisibleIndex <= hideThresholdIndex { return false }
        return previous
    }

    static func action(
        firstVisibleIndex: Int?,
        hasMoreBefore: Bool,
        rowCount: Int,
        reduceMotion: Bool
    ) -> Action {
        guard rowCount > 0 else { return .none }
        if hasMoreBefore { return .returnWindowToTop }
        guard !reduceMotion else {
            return .scrollToTop(snapIndex: nil, animated: false)
        }
        let shouldSnap = (firstVisibleIndex ?? 0) > snapBeforeAnimateIndex
            && rowCount > snapBeforeAnimateIndex
        return .scrollToTop(
            snapIndex: shouldSnap ? snapBeforeAnimateIndex : nil,
            animated: true
        )
    }

    static func firstVisibleIndex(anchorID: String?, in rowIDs: [String]) -> Int? {
        guard let anchorID else { return nil }
        return rowIDs.firstIndex(of: anchorID)
    }

    /// Reconciles the list state after a local jump completes so concurrent
    /// paging or live snapshot updates cannot strand the reader below the
    /// newest chat.
    static func postJumpReconciliation(
        targetTopID: String,
        currentRowIDs: [String],
        hasMoreBefore: Bool
    ) -> PostJumpReconciliation {
        if hasMoreBefore {
            return .returnWindowToTop
        }
        guard let currentTopID = currentRowIDs.first else {
            return .complete
        }
        if currentTopID != targetTopID {
            return .reaimTop(currentTopID)
        }
        return .complete
    }
}

/// Awaits SwiftUI scroll animation or layout commit completion while keeping
/// programmatic-scroll suppression active on `ChatListViewport`, with
/// cancellation and bounded safety fallback.
@MainActor
enum ChatListProgrammaticScrollRunner {
    private final class CompletionState {
        private var continuation: CheckedContinuation<Void, Never>?

        func install(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// Runs `scroll` inside a smooth SwiftUI animation and awaits its
    /// completion callback (or task cancellation / bounded safety timeout).
    static func runAnimated(
        duration: TimeInterval = 0.25,
        safetyMargin: TimeInterval = 0.5,
        _ scroll: @MainActor () -> Void
    ) async {
        let state = CompletionState()
        let safetyTimeout = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int((duration + safetyMargin) * 1_000)))
            state.resume()
        }
        defer { safetyTimeout.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                state.install(continuation)
                if Task.isCancelled {
                    state.resume()
                    return
                }
                withAnimation(.smooth(duration: duration), completionCriteria: .removed) {
                    scroll()
                } completion: {
                    state.resume()
                }
            }
        } onCancel: {
            safetyTimeout.cancel()
            Task { @MainActor in
                state.resume()
            }
        }
    }

    /// Runs a non-animated `scroll` transaction and awaits the next main-queue
    /// Core Animation flush so layout finishes before the caller releases the
    /// viewport's programmatic-scroll token.
    static func runImmediate(_ scroll: @MainActor () -> Void) async {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scroll()
        }
        let state = CompletionState()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                state.install(continuation)
                if Task.isCancelled {
                    state.resume()
                    return
                }
                DispatchQueue.main.async {
                    CATransaction.flush()
                    state.resume()
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.resume()
            }
        }
    }
}
