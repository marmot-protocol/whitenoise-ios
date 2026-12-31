import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct GroupChangeAdvisoryTests {
    private let group = String(repeating: "a", count: 64)

    @Test func mapsOnlyTheTwoAdvisoryRefusals() {
        #expect(GroupChangeAdvisory(error: MarmotKitError.GroupCatchingUp(groupIdHex: group)) == .catchingUp)
        #expect(GroupChangeAdvisory(error: MarmotKitError.GroupCommitUndelivered(groupIdHex: group)) == .commitUndelivered)
        #expect(GroupChangeAdvisory(error: MarmotKitError.NotGroupAdmin(groupIdHex: group)) == nil)
        #expect(GroupChangeAdvisory(error: CancellationError()) == nil)
    }

    @Test func invitesGetTheStrongestCatchingUpWarning() {
        let invite = GroupChangeAdvisory.catchingUp.message(isInvite: true)
        let change = GroupChangeAdvisory.catchingUp.message(isInvite: false)
        #expect(invite != change)
        #expect(invite.contains("invitation"))
        #expect(change.contains("split"))
    }

    @Test func acceptedRefusalIsAcknowledgedThenRetriedOnce() async throws {
        var attempts = 0
        var asked: [GroupChangeAdvisory] = []
        var acknowledged: [GroupChangeAdvisory] = []
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, consent: { asked.append($0); return true }, acknowledge: { acknowledged.append($0) })

        #expect(result == "published")
        #expect(attempts == 2)
        #expect(asked == [.catchingUp])
        #expect(acknowledged == [.catchingUp])
    }

    @Test func aChangeCanNeedBothAcknowledgementsInTurn() async throws {
        var refusals: [MarmotKitError] = [
            .GroupCatchingUp(groupIdHex: group), .GroupCommitUndelivered(groupIdHex: group)
        ]
        var acknowledged: [GroupChangeAdvisory] = []
        try await GroupChangeAdvisoryRetry.perform({
            if !refusals.isEmpty { throw refusals.removeFirst() }
        }, consent: { _ in true }, acknowledge: { acknowledged.append($0) })

        #expect(acknowledged == [.catchingUp, .commitUndelivered])
    }

    @Test func waitingThrowsDeclinedWithoutAcknowledging() async {
        var attempts = 0
        var acknowledged = false
        await #expect(throws: GroupChangeAdvisoryDeclined(advisory: .commitUndelivered)) {
            try await GroupChangeAdvisoryRetry.perform({
                attempts += 1
                throw MarmotKitError.GroupCommitUndelivered(groupIdHex: group)
            }, consent: { _ in false }, acknowledge: { _ in acknowledged = true })
        }
        #expect(attempts == 1)
        #expect(!acknowledged)
    }

    @Test func aRefusalThatRecursAfterItsAcknowledgementIsNotAskedAgain() async {
        var asked = 0
        await #expect(throws: MarmotKitError.GroupCatchingUp(groupIdHex: group)) {
            try await GroupChangeAdvisoryRetry.perform({
                throw MarmotKitError.GroupCatchingUp(groupIdHex: group)
            }, consent: { _ in asked += 1; return true }, acknowledge: { _ in })
        }
        #expect(asked == 1)
    }

    @Test func otherFailuresPassThroughWithoutAsking() async {
        var asked = false
        await #expect(throws: MarmotKitError.NotGroupAdmin(groupIdHex: group)) {
            try await GroupChangeAdvisoryRetry.perform({
                throw MarmotKitError.NotGroupAdmin(groupIdHex: group)
            }, consent: { _ in asked = true; return true }, acknowledge: { _ in })
        }
        #expect(!asked)
    }

    @Test func declinedChangeExplainsThatNothingChanged() {
        let error: Error = GroupChangeAdvisoryDeclined(advisory: .catchingUp)
        #expect(UserFacingError.message(for: error) == GroupChangeAdvisory.catchingUp.declinedMessage)
    }

    @Test func prompterAnswersTheShownPromptOnly() async throws {
        let prompter = GroupChangeAdvisoryPrompter()
        let answer = Task { await prompter.requestConsent(for: .catchingUp, isInvite: true) }
        let prompt = try await shownPrompt(prompter)
        #expect(prompt.advisory == .catchingUp)
        #expect(prompt.isInvite)

        prompter.resolve(id: UUID(), approved: false)
        #expect(prompter.prompt == prompt)

        prompter.resolve(id: prompt.id, approved: true)
        #expect(await answer.value)
        #expect(prompter.prompt == nil)
    }

    @Test func aNewerRequestDeclinesTheOlderOne() async throws {
        let prompter = GroupChangeAdvisoryPrompter()
        let first = Task { await prompter.requestConsent(for: .catchingUp, isInvite: false) }
        let firstPrompt = try await shownPrompt(prompter)
        let second = Task { await prompter.requestConsent(for: .commitUndelivered, isInvite: false) }
        #expect(await first.value == false)

        let secondPrompt = try await shownPrompt(prompter)
        #expect(secondPrompt.id != firstPrompt.id)
        prompter.cancelPending()
        #expect(await second.value == false)
    }

    @Test func cancellingTheWaitingChangeDeclines() async throws {
        let prompter = GroupChangeAdvisoryPrompter()
        let answer = Task { await prompter.requestConsent(for: .catchingUp, isInvite: false) }
        _ = try await shownPrompt(prompter)
        answer.cancel()
        #expect(await answer.value == false)
    }

    /// An advisory that arrives after its screen cancelled the change has no one
    /// to answer it, so it declines instead of waiting.
    @Test func anAdvisoryForAnAlreadyCancelledChangeDeclines() async {
        let prompter = GroupChangeAdvisoryPrompter()
        let answer = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await prompter.requestConsent(for: .catchingUp, isInvite: false)
        }
        #expect(await answer.value == false)
        #expect(prompter.prompt == nil)
    }

    @Test(arguments: [GroupCatchUpOutcomeFfi.caughtUp, .notBehind])
    func catchingUpRetriesOnceWithoutPromptingWhenRecovered(outcome: GroupCatchUpOutcomeFfi) async throws {
        var attempts = 0
        var catchUpCalls = 0
        var asked = 0
        var acknowledged = 0
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, catchUp: {
            catchUpCalls += 1
            return outcome
        }, consent: { _ in
            asked += 1
            return true
        }, acknowledge: { _ in
            acknowledged += 1
        })

        #expect(result == "published")
        #expect(attempts == 2)
        #expect(catchUpCalls == 1)
        #expect(asked == 0)
        #expect(acknowledged == 0)
    }

    @Test(arguments: [GroupCatchUpOutcomeFfi.stillBehind, .timedOut])
    func catchingUpFallsThroughToConsentWithoutExtraRetryWhenNotRecovered(outcome: GroupCatchUpOutcomeFfi) async throws {
        var attempts = 0
        var catchUpCalls = 0
        var asked: [GroupChangeAdvisory] = []
        var acknowledged: [GroupChangeAdvisory] = []
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, catchUp: {
            catchUpCalls += 1
            return outcome
        }, consent: {
            asked.append($0)
            return true
        }, acknowledge: {
            acknowledged.append($0)
        })

        #expect(result == "published")
        #expect(attempts == 2)
        #expect(catchUpCalls == 1)
        #expect(asked == [.catchingUp])
        #expect(acknowledged == [.catchingUp])
    }

    @Test func recurringGroupCatchingUpAfterRecoveryNeverLoopsCatchUp() async throws {
        var attempts = 0
        var catchUpCalls = 0
        var asked = 0
        var acknowledged = 0
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts <= 2 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, catchUp: {
            catchUpCalls += 1
            return .caughtUp
        }, consent: { _ in
            asked += 1
            return true
        }, acknowledge: { _ in
            acknowledged += 1
        })

        #expect(result == "published")
        #expect(attempts == 3)
        #expect(catchUpCalls == 1)
        #expect(asked == 1)
        #expect(acknowledged == 1)
    }

    @Test func catchUpFailureFallsThroughToConsentWithoutLooping() async throws {
        var attempts = 0
        var catchUpCalls = 0
        var asked = 0
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, catchUp: {
            catchUpCalls += 1
            throw MarmotKitError.Runtime(details: "relay offline")
        }, consent: { _ in
            asked += 1
            return true
        }, acknowledge: { _ in })

        #expect(result == "published")
        #expect(attempts == 2)
        #expect(catchUpCalls == 1)
        #expect(asked == 1)
    }

    @Test func cancelledCatchUpOrAccountSwitchStopsWithoutRetryingOrPrompting() async {
        var attempts = 0
        var asked = 0
        await #expect(throws: CancellationError.self) {
            try await GroupChangeAdvisoryRetry.perform({
                attempts += 1
                throw MarmotKitError.GroupCatchingUp(groupIdHex: group)
            }, catchUp: {
                .cancelled
            }, consent: { _ in
                asked += 1
                return true
            }, acknowledge: { _ in })
        }
        #expect(attempts == 1)
        #expect(asked == 0)

        var current = true
        var switchedAttempts = 0
        var switchedAsked = 0
        await #expect(throws: CancellationError.self) {
            try await GroupChangeAdvisoryRetry.perform({
                switchedAttempts += 1
                throw MarmotKitError.GroupCatchingUp(groupIdHex: group)
            }, catchUp: {
                current = false
                return .caughtUp
            }, isCurrent: {
                current
            }, consent: { _ in
                switchedAsked += 1
                return true
            }, acknowledge: { _ in })
        }
        #expect(switchedAttempts == 1)
        #expect(switchedAsked == 0)
    }

    @Test func commitUndeliveredNeverCallsCatchUp() async throws {
        var attempts = 0
        var catchUpCalls = 0
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCommitUndelivered(groupIdHex: group) }
            return "ok"
        }, catchUp: {
            catchUpCalls += 1
            return .caughtUp
        }, consent: { _ in true }, acknowledge: { _ in })

        #expect(result == "ok")
        #expect(attempts == 2)
        #expect(catchUpCalls == 0)
    }

    @Test func runtimeTeardownThrowingDuringCatchUpNeverPrompts() async {
        var generation = 1
        var asked = 0
        await #expect(throws: CancellationError.self) {
            try await GroupChangeAdvisoryRetry.perform({
                throw MarmotKitError.GroupCatchingUp(groupIdHex: group)
            }, catchUp: {
                generation = 2
                throw MarmotKitError.StorageClosed(details: "closed")
            }, runtimeGeneration: {
                generation
            }, consent: { _ in
                asked += 1
                return true
            }, acknowledge: { _ in })
        }
        #expect(asked == 0)
    }

    @Test func runtimeRestartWhileConsentIsPendingStillAcknowledgesAndRetries() async throws {
        var generation = 1
        var attempts = 0
        var acknowledged = 0
        let result = try await GroupChangeAdvisoryRetry.perform({
            attempts += 1
            if attempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: group) }
            return "published"
        }, catchUp: {
            .stillBehind
        }, runtimeGeneration: {
            generation
        }, consent: { _ in
            generation = 2
            return true
        }, acknowledge: { _ in
            acknowledged += 1
        })

        #expect(result == "published")
        #expect(attempts == 2)
        #expect(acknowledged == 1)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func addToGroupInviteRunsCatchUpBeforePromptingAndAbortsOnTeardown() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(
                client: client,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            appState.setPhase(.onboarding)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label
            let prompter = GroupChangeAdvisoryPrompter()
            let summary = SendSummaryFfi(published: 1, messageIds: [hex("11")])
            let groupRecord = whitenoise_iosTests.group(name: "Group", id: group)
            let inviteResult = GroupInviteResultFfi(
                invite: InviteMembersResultFfi(
                    summary: summary,
                    memberOutcomes: []
                ),
                details: GroupDetailsFfi(group: groupRecord, members: []),
                managementState: managementState(isSelfAdmin: true, isLastAdmin: false)
            )
            var inviteAttempts = 0
            var catchUpCalls = 0
            let calls = AddToGroupInviteCalls(
                canInvite: { _, _, _ in true },
                invite: { _, _, _, _, _ in
                    inviteAttempts += 1
                    if inviteAttempts == 1 { throw MarmotKitError.GroupCatchingUp(groupIdHex: self.group) }
                    return inviteResult
                },
                catchUp: { _, _, _ in
                    catchUpCalls += 1
                    return .caughtUp
                }
            )

            let result = try await AddToGroupInviteCalls.perform(
                accountRef: primary.label,
                groupIdHex: group,
                contactNpub: "npub1contact",
                role: .member,
                prompter: prompter,
                using: appState,
                calls: calls
            )
            #expect(result == summary)
            #expect(inviteAttempts == 2)
            #expect(catchUpCalls == 1)
            #expect(prompter.prompt == nil)

            let initialGeneration = appState.runtimeGeneration
            let teardownCalls = AddToGroupInviteCalls(
                canInvite: { _, _, _ in true },
                invite: { _, _, _, _, _ in throw MarmotKitError.GroupCatchingUp(groupIdHex: self.group) },
                catchUp: { state, _, _ in
                    await state.runtimeLifecycle.startRuntimeSuspension().value
                    await state.runtimeLifecycle.startForegroundActivation().value
                    state.accountStore.accounts = [primary]
                    state.activeAccountRef = primary.label
                    throw MarmotKitError.StorageClosed(details: "closed")
                }
            )
            await #expect(throws: CancellationError.self) {
                _ = try await AddToGroupInviteCalls.perform(
                    accountRef: primary.label,
                    groupIdHex: group,
                    contactNpub: "npub1contact",
                    role: .member,
                    prompter: prompter,
                    using: appState,
                    calls: teardownCalls
                )
            }
            #expect(appState.runtimeGeneration > initialGeneration)
            #expect(prompter.prompt == nil)
        }
    }

    private func shownPrompt(_ prompter: GroupChangeAdvisoryPrompter) async throws -> GroupChangeAdvisoryPrompter.Prompt {
        for _ in 0..<1_000 {
            if let prompt = prompter.prompt { return prompt }
            await Task.yield()
        }
        throw CancellationError()
    }
}
