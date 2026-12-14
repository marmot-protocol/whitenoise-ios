import Testing
@testable import whitenoise_ios

struct DeviceLinkOwnershipPolicyTests {
    @Test func emojiStayHiddenUntilTheUserSaysTheDeviceIsWithThem() {
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: nil, authenticated: false))
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: nil, authenticated: true))
    }

    @Test func emojiStayHiddenUntilDeviceAuthenticationSucceeds() {
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: .newDeviceIsWithMe, authenticated: false))
    }

    @Test func refusingAnswersNeverRevealTheEmoji() {
        for answer in [DeviceLinkOwnershipAnswer.didNotStartThis, .someoneAskedMe] {
            #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: answer, authenticated: true))
        }
    }

    @Test func emojiAppearOnlyAfterTheAnswerAndAuthentication() {
        #expect(DeviceLinkOwnershipPolicy.revealsCode(answer: .newDeviceIsWithMe, authenticated: true))
    }

    @Test func confirmationDelayUsesThreeSecondsOffCallAndTenSecondsOnCall() {
        let offCallDelay = DeviceLinkOwnershipPolicy.confirmationDelay(isOnCall: false)
        let onCallDelay = DeviceLinkOwnershipPolicy.confirmationDelay(isOnCall: true)
        #expect(offCallDelay == .seconds(3))
        #expect(onCallDelay == .seconds(10))
        #expect(onCallDelay > offCallDelay)
    }

    @Test func scopeChangeInvalidatesOwnershipAuthAndDelays() {
        let initial = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        let initialConfirmationKey = DeviceLinkConfirmationKey(scope: initial, isOnCall: false)
        let codeKey = DeviceLinkApprovalCodeKey(scope: initial, codeKey: "🍎🍐🍊🍋🍌🍉🍇")
        var state = DeviceLinkApprovalGateState()

        state.reset(to: initial)
        state.unlockConfirmation(capturedKey: initialConfirmationKey, currentKey: initialConfirmationKey)
        state.setOwnershipAnswer(.newDeviceIsWithMe, for: initial)
        let needsPasscodeError = state.applyAuthenticationResult(
            .succeeded, capturedScope: initial, currentScope: initial
        )
        #expect(!needsPasscodeError)
        state.markLinkReady(capturedKey: codeKey, currentKey: codeKey)

        #expect(state.isConfirmationUnlocked(for: initialConfirmationKey))
        #expect(state.revealsCode(for: initial))
        #expect(state.isLinkReady(for: codeKey))

        let changedScopes = [
            DeviceLinkApprovalScope(promptID: "p2", accountRef: "alice", runtimeGeneration: 1),
            DeviceLinkApprovalScope(promptID: "p1", accountRef: "bob", runtimeGeneration: 1),
            DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 2),
        ]

        for next in changedScopes {
            let nextConfirmationKey = DeviceLinkConfirmationKey(scope: next, isOnCall: false)
            let nextCodeKey = DeviceLinkApprovalCodeKey(scope: next, codeKey: codeKey.codeKey)
            // Even before reset(to:) runs, reads for any other scope fail closed.
            #expect(state.ownershipAnswer(for: next) == nil)
            #expect(!state.isAuthenticated(for: next))
            #expect(!state.revealsCode(for: next))
            #expect(!state.isConfirmationUnlocked(for: nextConfirmationKey))
            #expect(!state.isLinkReady(for: nextCodeKey))

            var resetCopy = state
            resetCopy.reset(to: next)
            #expect(resetCopy.ownershipAnswer(for: initial) == nil)
            #expect(!resetCopy.revealsCode(for: initial))
            #expect(!resetCopy.isConfirmationUnlocked(for: initialConfirmationKey))
            #expect(!resetCopy.isLinkReady(for: codeKey))
        }
    }

    @Test func staleAuthenticationResultIsIgnoredWhenScopeChanges() {
        let first = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        let second = DeviceLinkApprovalScope(promptID: "p2", accountRef: "alice", runtimeGeneration: 1)
        var state = DeviceLinkApprovalGateState()

        state.reset(to: first)
        state.setOwnershipAnswer(.newDeviceIsWithMe, for: first)

        // Prompt switched while Face ID was in flight.
        state.reset(to: second)
        state.setOwnershipAnswer(.newDeviceIsWithMe, for: second)

        let staleSucceededError = state.applyAuthenticationResult(
            .succeeded, capturedScope: first, currentScope: second
        )
        #expect(!staleSucceededError)
        #expect(!state.isAuthenticated(for: second))
        #expect(!state.revealsCode(for: second))

        let staleUnavailableError = state.applyAuthenticationResult(
            .unavailable, capturedScope: first, currentScope: second
        )
        #expect(!staleUnavailableError)
    }

    @Test func unavailableAuthenticationReportsErrorWithoutRevealingCode() {
        let scope = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        var state = DeviceLinkApprovalGateState()
        state.reset(to: scope)

        // Ignored before the user confirms the device is with them.
        let ignoredBeforeAnswer = state.applyAuthenticationResult(
            .succeeded, capturedScope: scope, currentScope: scope
        )
        #expect(!ignoredBeforeAnswer)
        #expect(!state.revealsCode(for: scope))

        state.setOwnershipAnswer(.newDeviceIsWithMe, for: scope)
        let unavailableShowsError = state.applyAuthenticationResult(
            .unavailable, capturedScope: scope, currentScope: scope
        )
        #expect(unavailableShowsError)
        #expect(!state.revealsCode(for: scope))
        let failedShowsError = state.applyAuthenticationResult(
            .failed, capturedScope: scope, currentScope: scope
        )
        #expect(!failedShowsError)
        #expect(!state.revealsCode(for: scope))
    }

    @Test func midPromptCallReLocksUnlockedConfirmationAndRequiresOnCallCooldown() {
        let scope = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        let offCallKey = DeviceLinkConfirmationKey(scope: scope, isOnCall: false)
        let onCallKey = DeviceLinkConfirmationKey(scope: scope, isOnCall: true)
        var state = DeviceLinkApprovalGateState()
        state.reset(to: scope)

        // User was not on a call, so the 3-second cooldown unlocks confirmation.
        state.unlockConfirmation(capturedKey: offCallKey, currentKey: offCallKey)
        #expect(state.isConfirmationUnlocked(for: offCallKey))

        // A call starts while still on the ownership step: reads fail closed immediately
        // even before handleCallStateChange clears the prior non-call unlock.
        #expect(!state.isConfirmationUnlocked(for: onCallKey))

        state.handleCallStateChange(isOnCall: true, for: scope)
        #expect(!state.isConfirmationUnlocked(for: onCallKey))
        #expect(!state.isConfirmationUnlocked(for: offCallKey))

        // A stale 3-second completion cannot unlock while on a call.
        state.unlockConfirmation(capturedKey: offCallKey, currentKey: onCallKey)
        #expect(!state.isConfirmationUnlocked(for: onCallKey))

        // Completing the 10-second on-call cooldown unlocks confirmation, and
        // redundant active-call updates do not re-lock it.
        state.unlockConfirmation(capturedKey: onCallKey, currentKey: onCallKey)
        #expect(state.isConfirmationUnlocked(for: onCallKey))
        state.handleCallStateChange(isOnCall: true, for: scope)
        #expect(state.isConfirmationUnlocked(for: onCallKey))
    }

    @Test func callStartingDuringCountdownRejectsStaleNonCallCompletion() {
        let scope = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        let offCallKey = DeviceLinkConfirmationKey(scope: scope, isOnCall: false)
        let onCallKey = DeviceLinkConfirmationKey(scope: scope, isOnCall: true)
        var state = DeviceLinkApprovalGateState()
        state.reset(to: scope)

        // Call begins before the 3-second timer completes.
        state.handleCallStateChange(isOnCall: true, for: scope)
        state.unlockConfirmation(capturedKey: offCallKey, currentKey: onCallKey)
        #expect(!state.isConfirmationUnlocked(for: onCallKey))
        #expect(!state.isConfirmationUnlocked(for: offCallKey))

        // Only the 10-second on-call completion unlocks the button.
        state.unlockConfirmation(capturedKey: onCallKey, currentKey: onCallKey)
        #expect(state.isConfirmationUnlocked(for: onCallKey))
    }

    @Test func delayCompletionsRejectStaleScopeOrChangedCode() {
        let first = DeviceLinkApprovalScope(promptID: "p1", accountRef: "alice", runtimeGeneration: 1)
        let second = DeviceLinkApprovalScope(promptID: "p2", accountRef: "alice", runtimeGeneration: 1)
        let firstConfirmationKey = DeviceLinkConfirmationKey(scope: first, isOnCall: false)
        let secondConfirmationKey = DeviceLinkConfirmationKey(scope: second, isOnCall: false)
        var state = DeviceLinkApprovalGateState()
        state.reset(to: second)

        state.unlockConfirmation(capturedKey: firstConfirmationKey, currentKey: secondConfirmationKey)
        #expect(!state.isConfirmationUnlocked(for: secondConfirmationKey))

        let codeA = DeviceLinkApprovalCodeKey(scope: second, codeKey: "🍎🍐🍊🍋🍌🍉🍇")
        let codeB = DeviceLinkApprovalCodeKey(scope: second, codeKey: "🐶🐱🐭🐹🐰🦊🐻")

        // Link cannot become ready before code is revealed.
        state.markLinkReady(capturedKey: codeA, currentKey: codeA)
        #expect(!state.isLinkReady(for: codeA))

        state.setOwnershipAnswer(.newDeviceIsWithMe, for: second)
        state.applyAuthenticationResult(.succeeded, capturedScope: second, currentScope: second)

        // Stale code completion is ignored.
        state.markLinkReady(capturedKey: codeA, currentKey: codeB)
        #expect(!state.isLinkReady(for: codeB))

        // Matching completion enables link; clearing disables it again.
        state.markLinkReady(capturedKey: codeB, currentKey: codeB)
        #expect(state.isLinkReady(for: codeB))
        state.clearLinkReady()
        #expect(!state.isLinkReady(for: codeB))
    }
}
