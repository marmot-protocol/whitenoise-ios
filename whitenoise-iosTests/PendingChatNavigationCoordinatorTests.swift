import Foundation
import Testing
@testable import whitenoise_ios

struct PendingChatNavigationCoordinatorTests {
    private let clearBlockers = PendingChatNavigationBlockers(
        hasDismissingSheet: false,
        hasDiagnosticsPrompt: false,
        hasUnwindingNavigation: false
    )

    @Test func pushesImmediatelyWhenAtRootWithNoBlockers() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())

        let action = coordinator.begin(
            request,
            blockers: clearBlockers,
            hadNonEmptyStack: false
        )

        #expect(action == .push(request, confirmStickiness: false))
        #expect(coordinator.activeRequest == nil)
    }

    @Test func waitsForDismissingSheetAndPushesOnceWhenSheetDismisses() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())

        let beginAction = coordinator.begin(
            request,
            blockers: PendingChatNavigationBlockers(
                hasDismissingSheet: true,
                hasDiagnosticsPrompt: false,
                hasUnwindingNavigation: false
            ),
            hadNonEmptyStack: false
        )
        #expect(beginAction == .wait)
        #expect(coordinator.activeRequest == request)

        let dismissedAction = coordinator.blockersChanged(
            clearBlockers,
            currentRequest: request
        )
        #expect(dismissedAction == .push(request, confirmStickiness: false))
        #expect(coordinator.activeRequest == nil)

        // A later unrelated callback cannot re-push the completed request.
        #expect(coordinator.blockersChanged(clearBlockers, currentRequest: request) == .idle)
    }

    @Test func waitsForDiagnosticsPromptWithoutDismissingItAndResumesOnDismiss() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())
        let consentBlocking = PendingChatNavigationBlockers(
            hasDismissingSheet: false,
            hasDiagnosticsPrompt: true,
            hasUnwindingNavigation: false
        )

        #expect(coordinator.begin(request, blockers: consentBlocking, hadNonEmptyStack: false) == .wait)
        // Still blocked if another callback fires while the prompt remains open.
        #expect(coordinator.blockersChanged(consentBlocking, currentRequest: request) == .wait)

        // Once the user finishes with the prompt, navigation proceeds.
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request)
                == .push(request, confirmStickiness: false)
        )
    }

    @Test func waitsForBothStackUnwindAndSheetDismissalThenRequestsStickinessConfirmation() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-2", performanceID: UUID())
        let sheetBlocking = PendingChatNavigationBlockers(
            hasDismissingSheet: true,
            hasDiagnosticsPrompt: false,
            hasUnwindingNavigation: false
        )

        #expect(coordinator.begin(request, blockers: sheetBlocking, hadNonEmptyStack: true) == .wait)
        // Pop-to-root commits while sheet is still dismissing: keep waiting.
        #expect(
            coordinator.blockersChanged(sheetBlocking, currentRequest: request, unwindCommitted: true)
                == .wait
        )
        // Sheet finishes dismissing: now push with stickiness confirmation.
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request)
                == .push(request, confirmStickiness: true)
        )
    }

    @Test func deepStackUnwindWaitsForPathCommitEvenWithoutChatsOwnedSheet() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-2", performanceID: UUID())

        #expect(coordinator.begin(request, blockers: clearBlockers, hadNonEmptyStack: true) == .wait)
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request, unwindCommitted: false)
                == .wait
        )
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request, unwindCommitted: true)
                == .push(request, confirmStickiness: true)
        )
    }

    @Test func boundedTimeoutExpiresBlockedRequestInsteadOfStrandingIt() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())
        let blocked = PendingChatNavigationBlockers(
            hasDismissingSheet: false,
            hasDiagnosticsPrompt: true,
            hasUnwindingNavigation: false
        )

        #expect(coordinator.begin(request, blockers: blocked, hadNonEmptyStack: false) == .wait)
        #expect(coordinator.timeoutExpired(for: request, currentRequest: request) == .expire(request))
        #expect(coordinator.activeRequest == nil)

        // Later callbacks after expiry never push the stale request.
        #expect(coordinator.blockersChanged(clearBlockers, currentRequest: nil) == .idle)
    }

    @Test func replacementRequestSupersedesEarlierWaitingRequest() {
        var coordinator = PendingChatNavigationCoordinator()
        let first = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())
        let second = PendingChatNavigationRequest(groupIdHex: "chat-2", performanceID: UUID())
        let sheetBlocking = PendingChatNavigationBlockers(
            hasDismissingSheet: true,
            hasDiagnosticsPrompt: false,
            hasUnwindingNavigation: false
        )

        #expect(coordinator.begin(first, blockers: sheetBlocking, hadNonEmptyStack: false) == .wait)
        #expect(coordinator.begin(second, blockers: sheetBlocking, hadNonEmptyStack: false) == .wait)

        // A late timeout from the first request is ignored.
        #expect(coordinator.timeoutExpired(for: first, currentRequest: second) == .idle)
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: second)
                == .push(second, confirmStickiness: false)
        )
    }

    @Test func externallyClearedPendingRequestCancelsWaitWithoutExpiring() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())
        let sheetBlocking = PendingChatNavigationBlockers(
            hasDismissingSheet: true,
            hasDiagnosticsPrompt: false,
            hasUnwindingNavigation: false
        )

        #expect(coordinator.begin(request, blockers: sheetBlocking, hadNonEmptyStack: false) == .wait)
        #expect(coordinator.blockersChanged(clearBlockers, currentRequest: nil) == .idle)
        #expect(coordinator.activeRequest == nil)
    }

    @Test func conversationsOnlyStackWithoutBlockersReplacesDirectlyWithoutWaitingForUnwind() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-2", performanceID: UUID())

        let action = coordinator.begin(
            request,
            blockers: clearBlockers,
            hadNonEmptyStack: true,
            hasOnlyConversationsInStack: true,
            topConversationGroupIdHex: "chat-1"
        )

        #expect(action == .replace(request))
        #expect(coordinator.activeRequest == nil)
    }

    @Test func conversationsOnlyStackWithSameTopChatJumpsInPlaceWithoutUnwinding() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())

        let action = coordinator.begin(
            request,
            blockers: clearBlockers,
            hadNonEmptyStack: true,
            hasOnlyConversationsInStack: true,
            topConversationGroupIdHex: "chat-1"
        )

        #expect(action == .jumpInPlace(request))
        #expect(coordinator.activeRequest == nil)
    }

    @Test func conversationsOnlyStackWithSameTopChatReplacesWhenConsumerIsNotMounted() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())

        let action = coordinator.begin(
            request,
            blockers: clearBlockers,
            hadNonEmptyStack: true,
            hasOnlyConversationsInStack: true,
            topConversationGroupIdHex: "chat-1",
            canJumpInPlace: false
        )

        #expect(action == .replace(request))
        #expect(coordinator.activeRequest == nil)
    }

    @Test func sameTopChatWithPushedScreenAboveItWaitsForUnwindInsteadOfJumpingInPlace() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-1", performanceID: UUID())

        let action = coordinator.begin(
            request,
            blockers: clearBlockers,
            hadNonEmptyStack: true,
            hasOnlyConversationsInStack: false,
            topConversationGroupIdHex: "chat-1"
        )

        #expect(action == .wait)
        #expect(coordinator.activeRequest == request)
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request, unwindCommitted: true)
                == .push(request, confirmStickiness: true)
        )
    }

    @Test func conversationsOnlyStackWithBlockerWaitsForBothUnwindAndBlockerDismissal() {
        var coordinator = PendingChatNavigationCoordinator()
        let request = PendingChatNavigationRequest(groupIdHex: "chat-2", performanceID: UUID())
        let sheetBlocking = PendingChatNavigationBlockers(
            hasDismissingSheet: true,
            hasDiagnosticsPrompt: false,
            hasUnwindingNavigation: false
        )

        #expect(
            coordinator.begin(
                request,
                blockers: sheetBlocking,
                hadNonEmptyStack: true,
                hasOnlyConversationsInStack: true,
                topConversationGroupIdHex: "chat-1"
            ) == .wait
        )
        #expect(
            coordinator.blockersChanged(sheetBlocking, currentRequest: request, unwindCommitted: true)
                == .wait
        )
        #expect(
            coordinator.blockersChanged(clearBlockers, currentRequest: request)
                == .push(request, confirmStickiness: true)
        )
    }
}
