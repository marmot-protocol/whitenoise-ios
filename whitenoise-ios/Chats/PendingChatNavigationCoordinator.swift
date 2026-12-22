import Foundation

/// Identifies a pending chat navigation request owned by `AppState`.
nonisolated struct PendingChatNavigationRequest: Equatable, Sendable {
    let groupIdHex: String
    let performanceID: UUID?
}

/// SwiftUI-observable presentation and stack blockers in `ChatsListView`.
nonisolated struct PendingChatNavigationBlockers: Equatable, Sendable {
    var hasDismissingSheet: Bool
    var hasDiagnosticsPrompt: Bool
    var hasUnwindingNavigation: Bool

    var isBlocking: Bool {
        hasDismissingSheet || hasDiagnosticsPrompt || hasUnwindingNavigation
    }
}

/// Next step `ChatsListView` should take for its pending chat request.
nonisolated enum PendingChatNavigationAction: Equatable, Sendable {
    /// No active pending request to drive.
    case idle
    /// Wait for sheet `onDismiss` / navigation `onChange` callbacks up to the
    /// bounded fallback timeout.
    case wait
    /// All known blockers have cleared; push the target chat.
    ///
    /// When `confirmStickiness` is `true`, the request unwound a non-empty
    /// pushed stack whose child views may still be finishing their own sheet
    /// cascades, so the caller verifies the push stays in `path` within the
    /// bounded deadline before clearing `AppState.pendingChatId`.
    case push(PendingChatNavigationRequest, confirmStickiness: Bool)
    /// The stack holds only conversations with no blockers; replace `path` with `[target]`
    /// in one transaction without popping to the root first.
    case replace(PendingChatNavigationRequest)
    /// The target conversation is already on top of the stack with no pushed screen or
    /// blocker above it; keep the stack and jump to the requested message in place.
    case jumpInPlace(PendingChatNavigationRequest)
    /// The bounded fallback expired while blockers remained active; finish the
    /// open-performance measurement as `.cancelled` and clear `pendingChatId`.
    case expire(PendingChatNavigationRequest)
}

/// Pure decision state for coordinating `ChatsListView.consumePendingChat()`
/// with SwiftUI's sheet `onDismiss` and navigation-unwind callbacks.
///
/// Guarantees every pending chat request reaches a terminal outcome (`.push`,
/// `.replace`, `.jumpInPlace`, or bounded `.expire`) rather than remaining
/// stranded in `AppState.pendingChatId`.
nonisolated struct PendingChatNavigationCoordinator: Equatable, Sendable {
    static let defaultTimeout: Duration = .seconds(3)
    static let postUnwindConfirmationDelay: Duration = .milliseconds(300)

    private(set) var activeRequest: PendingChatNavigationRequest?
    private(set) var awaitingUnwindCommit = false
    private(set) var needsPostUnwindConfirmation = false

    /// Begins (or replaces) coordination for `request`.
    ///
    /// When `hasOnlyConversationsInStack` is `true` and `blockers` are clear,
    /// `ChatsListView` skips popping `path` to root: it jumps in place when
    /// `topConversationGroupIdHex == request.groupIdHex` and `canJumpInPlace` is
    /// `true`, or replaces `path` in one transaction otherwise.
    ///
    /// In all other cases, `ChatsListView` unwinds open sheets/stacks first
    /// and waits for SwiftUI's `onDismiss` and navigation-unwind callbacks.
    mutating func begin(
        _ request: PendingChatNavigationRequest,
        blockers: PendingChatNavigationBlockers,
        hadNonEmptyStack: Bool,
        hasOnlyConversationsInStack: Bool = false,
        topConversationGroupIdHex: String? = nil,
        canJumpInPlace: Bool = true
    ) -> PendingChatNavigationAction {
        if hasOnlyConversationsInStack, !blockers.isBlocking {
            reset()
            if topConversationGroupIdHex == request.groupIdHex, canJumpInPlace {
                return .jumpInPlace(request)
            }
            return .replace(request)
        }
        activeRequest = request
        awaitingUnwindCommit = hadNonEmptyStack
        needsPostUnwindConfirmation = hadNonEmptyStack
        return evaluate(blockers: blockers)
    }

    /// Re-evaluates the active request when a sheet `onDismiss` or navigation
    /// `onChange` callback fires.
    mutating func blockersChanged(
        _ blockers: PendingChatNavigationBlockers,
        currentRequest: PendingChatNavigationRequest?,
        unwindCommitted: Bool = false
    ) -> PendingChatNavigationAction {
        guard let activeRequest, activeRequest == currentRequest else {
            reset()
            return .idle
        }
        if unwindCommitted {
            awaitingUnwindCommit = false
        }
        return evaluate(blockers: blockers)
    }

    /// Expires `request` when the bounded fallback deadline elapses.
    mutating func timeoutExpired(
        for request: PendingChatNavigationRequest,
        currentRequest: PendingChatNavigationRequest?
    ) -> PendingChatNavigationAction {
        guard activeRequest == request else {
            return .idle
        }
        reset()
        guard currentRequest == request else {
            return .idle
        }
        return .expire(request)
    }

    mutating func reset() {
        activeRequest = nil
        awaitingUnwindCommit = false
        needsPostUnwindConfirmation = false
    }

    private mutating func evaluate(
        blockers: PendingChatNavigationBlockers
    ) -> PendingChatNavigationAction {
        guard let request = activeRequest else { return .idle }
        guard !blockers.isBlocking, !awaitingUnwindCommit else {
            return .wait
        }
        let confirmStickiness = needsPostUnwindConfirmation
        reset()
        return .push(request, confirmStickiness: confirmStickiness)
    }
}
