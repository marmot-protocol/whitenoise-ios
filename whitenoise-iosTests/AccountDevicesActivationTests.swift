import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct AccountDevicesActivationTests {
    @Test(.marmotRuntimeConcurrencyLimit)
    func rawGroupStateEventRefreshesActivationEvenWhenProjectedGroupRecordIsUnchanged() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("41"))
            let blocker = AccountDevicesBlockerFfi(accountIdHex: hex("b1"), block: .needsUpdate)
            var readiness = accountDevicesReadiness(
                .membersNeedUpdate,
                ownAccount: .needsUpdate,
                blockingAccounts: [blocker]
            )
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                return readiness
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .membersNeedUpdate)
            #expect(viewModel.accountDevicesReadiness?.ownAccount == .needsUpdate)
            #expect(viewModel.accountDevicesReadiness?.blockingAccounts == [blocker])

            // The last member rotates their leaf without changing AppGroupRecordFfi.
            readiness = accountDevicesReadiness(.eligible)
            await viewModel.handleGroupStateUpdated(using: appState)
            #expect(viewModel.group == target)
            #expect(viewModel.accountDevicesActivation == .eligible)
            #expect(viewModel.accountDevicesReadiness?.blockingAccounts.isEmpty == true)

            // Another admin enables linked devices without changing AppGroupRecordFfi.
            readiness = accountDevicesReadiness(.alreadyEnabled)
            await viewModel.handleGroupStateUpdated(using: appState)
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesAppliesMutationAndRefreshesActivation() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("42"))

            var activation: AccountDevicesActivationFfi = .eligible
            var failActivationRefresh = false
            var nextDisposition: SendAcceptDispositionFfi = .acceptedPending
            var nextPublished: UInt32 = 0
            var enableCalls = 0
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                if failActivationRefresh {
                    throw URLError(.cannotConnectToHost)
                }
                return accountDevicesReadiness(activation)
            }
            calls.enableAccountDevices = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                enableCalls += 1
                return Self.mutationResult(
                    group: target,
                    accountIdHex: primary.accountIdHex,
                    acceptDisposition: nextDisposition,
                    published: nextPublished
                )
            }

            let viewModel = ConversationViewModel(
                appState: appState,
                group: target,
                groupCalls: calls
            )

            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .eligible)

            // Queued commit with still-eligible activation reports pending warning.
            var notifiedGroupIds: [String] = []
            let pendingError = await viewModel.enableAccountDevices(
                prompter: GroupChangeAdvisoryPrompter(),
                onGroupChanged: { notifiedGroupIds.append($0.groupIdHex) }
            )
            #expect(pendingError == nil)
            #expect(viewModel.accountDevicesActivation == .eligible)
            let queuedToast = AccountDevicesActivationPresentation.EnableOutcome.queued.toast
            #expect(appState.activeToast?.style == queuedToast.style)
            #expect(appState.activeToast?.title == queuedToast.title)
            #expect(appState.activeToast?.message == queuedToast.message)

            // Published commit whose post-enable activation refresh fails stays awaiting confirmation.
            nextDisposition = .published
            nextPublished = 1
            failActivationRefresh = true
            let refreshFailedError = await viewModel.enableAccountDevices(
                prompter: GroupChangeAdvisoryPrompter(),
                onGroupChanged: { notifiedGroupIds.append($0.groupIdHex) }
            )
            #expect(refreshFailedError == nil)
            #expect(viewModel.accountDevicesActivation == nil)
            let awaitingToast = AccountDevicesActivationPresentation.EnableOutcome.awaitingConfirmation.toast
            #expect(appState.activeToast?.style == awaitingToast.style)
            #expect(appState.activeToast?.title == awaitingToast.title)
            #expect(appState.activeToast?.message == awaitingToast.message)

            // Once activation refresh confirms `.alreadyEnabled`, the view model reports success.
            failActivationRefresh = false
            activation = .alreadyEnabled
            let errorMessage = await viewModel.enableAccountDevices(
                prompter: GroupChangeAdvisoryPrompter(),
                onGroupChanged: { notifiedGroupIds.append($0.groupIdHex) }
            )

            #expect(errorMessage == nil)
            #expect(enableCalls == 3)
            #expect(notifiedGroupIds == [target.groupIdHex, target.groupIdHex, target.groupIdHex])
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
            let confirmedToast = AccountDevicesActivationPresentation.EnableOutcome.confirmed.toast
            #expect(appState.activeToast?.style == confirmedToast.style)
            #expect(appState.activeToast?.title == confirmedToast.title)
            #expect(appState.activeToast?.message == confirmedToast.message)
            #expect(!viewModel.isEnablingAccountDevices)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func accountDevicesActivationDecliningAdvisoryDoesNotToastError() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("43"))
            let prompter = GroupChangeAdvisoryPrompter()
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, _, _ in accountDevicesReadiness(.eligible) }
            calls.enableAccountDevices = { _, _, _ in
                throw MarmotKitError.GroupCatchingUp(groupIdHex: target.groupIdHex)
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            let enableTask = Task {
                await viewModel.enableAccountDevices(prompter: prompter)
            }
            try await eventually { prompter.prompt != nil }
            let pendingPrompt = try #require(prompter.prompt)
            prompter.resolve(id: pendingPrompt.id, approved: false)

            let message = await enableTask.value
            #expect(message == GroupChangeAdvisory.catchingUp.declinedMessage)
            #expect(appState.activeToast?.style != .error)
            #expect(!viewModel.isEnablingAccountDevices)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func accountDevicesActivationDropsStaleReadAfterProfileSwitch() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let secondary = accountSummary("secondary", byte: "a2")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("44"))
            let checkpoint = AsyncTestCheckpoint()
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, _, _ in
                await checkpoint.pause()
                return accountDevicesReadiness(.eligible)
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            let readTask = Task { await viewModel.refreshAccountDevicesActivation() }
            await checkpoint.waitUntilPaused()
            appState.activeAccountRef = secondary.label
            await checkpoint.release()
            await readTask.value

            #expect(viewModel.accountDevicesActivation == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func outOfOrderActivationReadDoesNotOverwriteNewerRefresh() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("45"))
            let firstReadCheckpoint = AsyncTestCheckpoint()
            var readCount = 0
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, _, _ in
                readCount += 1
                if readCount == 1 {
                    await firstReadCheckpoint.pause()
                    return accountDevicesReadiness(.eligible)
                }
                return accountDevicesReadiness(.alreadyEnabled)
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            let staleTask = Task { await viewModel.refreshAccountDevicesActivation() }
            await firstReadCheckpoint.waitUntilPaused()

            // A newer refresh completes while the older read is still in flight.
            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)

            // When the older read returns `.eligible`, it must be discarded.
            await firstReadCheckpoint.release()
            await staleTask.value
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesSkipsCrossAccountApplyWhenProfileSwitchesDuringCommit() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let secondary = accountSummary("secondary", byte: "a2")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary, secondary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("46"))
            let updated = group(name: "Design Team Updated", id: hex("46"))

            let commitCheckpoint = AsyncTestCheckpoint()
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, _, _ in accountDevicesReadiness(.alreadyEnabled) }
            calls.enableAccountDevices = { _, _, _ in
                await commitCheckpoint.pause()
                return Self.mutationResult(group: updated, accountIdHex: primary.accountIdHex)
            }

            let viewModel = ConversationViewModel(
                appState: appState,
                group: target,
                groupCalls: calls
            )
            var notifiedGroupIds: [String] = []
            let enableTask = Task {
                await viewModel.enableAccountDevices(
                    prompter: GroupChangeAdvisoryPrompter(),
                    onGroupChanged: { notifiedGroupIds.append($0.groupIdHex) }
                )
            }

            await commitCheckpoint.waitUntilPaused()
            appState.activeAccountRef = secondary.label
            appState.dismissToast()
            await commitCheckpoint.release()

            let message = await enableTask.value
            #expect(message == nil)
            #expect(notifiedGroupIds.isEmpty)
            #expect(viewModel.group.name == target.name)
            #expect(appState.activeToast == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesUsesOwnRefreshWhenConcurrentRefreshSupersedesSlot() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("47"))
            let enableRefreshPaused = AsyncTestCheckpoint()
            let concurrentRefreshPaused = AsyncTestCheckpoint()
            var readCount = 0
            var calls = ConversationGroupCalls.live
            calls.enableAccountDevices = { _, _, _ in
                Self.mutationResult(group: target, accountIdHex: primary.accountIdHex)
            }
            calls.accountDevicesActivation = { _, _, _ in
                readCount += 1
                switch readCount {
                case 1:
                    return accountDevicesReadiness(.eligible)
                case 2:
                    await enableRefreshPaused.pause()
                    return accountDevicesReadiness(.alreadyEnabled)
                default:
                    await concurrentRefreshPaused.pause()
                    return accountDevicesReadiness(.alreadyEnabled)
                }
            }

            let viewModel = ConversationViewModel(
                appState: appState,
                group: target,
                groupCalls: calls
            )
            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .eligible)

            let enableTask = Task {
                await viewModel.enableAccountDevices(prompter: GroupChangeAdvisoryPrompter())
            }
            await enableRefreshPaused.waitUntilPaused()

            // A concurrent refresh bumps activationReadSequence before enable's read finishes.
            let concurrentRefresh = Task {
                await viewModel.refreshAccountDevicesActivation()
            }
            await concurrentRefreshPaused.waitUntilPaused()

            await enableRefreshPaused.release()
            let message = await enableTask.value
            let expected = AccountDevicesActivationPresentation.EnableOutcome.confirmed.toast
            #expect(message == nil)
            #expect(appState.activeToast?.style == expected.style)
            #expect(appState.activeToast?.title == expected.title)
            #expect(appState.activeToast?.message == expected.message)

            await concurrentRefreshPaused.release()
            await concurrentRefresh.value
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
        }
    }

    @Test
    func enableOutcomeRequiresConfirmationBeforeReportingEnabled() {
        #expect(
            AccountDevicesActivationPresentation.enableOutcome(
                disposition: .published,
                refreshedActivation: .alreadyEnabled
            ) == .confirmed
        )
        // Missing, failed, or non-`.alreadyEnabled` activation refreshes must
        // never be mistaken for confirmed success, even after `.published`.
        for unconfirmed in [
            nil,
            AccountDevicesActivationFfi.eligible,
            .notAdmin,
            .membersNeedUpdate,
            .devicesNeedReplacement,
            .deviceLimitExceeded,
            .legacyGroup,
        ] {
            #expect(
                AccountDevicesActivationPresentation.enableOutcome(
                    disposition: .published,
                    refreshedActivation: unconfirmed
                ) == .awaitingConfirmation
            )
            #expect(
                AccountDevicesActivationPresentation.enableOutcome(
                    disposition: .completionUnknown,
                    refreshedActivation: unconfirmed
                ) == .awaitingConfirmation
            )
            #expect(
                AccountDevicesActivationPresentation.enableOutcome(
                    disposition: .acceptedPending,
                    refreshedActivation: unconfirmed
                ) == .queued
            )
        }
        #expect(
            AccountDevicesActivationPresentation.enableOutcome(
                disposition: .acceptedPending,
                refreshedActivation: .alreadyEnabled
            ) == .confirmed
        )
        #expect(
            AccountDevicesActivationPresentation.enableOutcome(
                disposition: .completionUnknown,
                refreshedActivation: .alreadyEnabled
            ) == .confirmed
        )
    }

    @Test
    func enableOutcomeToastsDistinguishConfirmedQueuedAndAwaitingConfirmation() {
        let confirmed = AccountDevicesActivationPresentation.EnableOutcome.confirmed.toast
        let queued = AccountDevicesActivationPresentation.EnableOutcome.queued.toast
        let awaiting = AccountDevicesActivationPresentation.EnableOutcome.awaitingConfirmation.toast

        #expect(confirmed.style == .success)
        #expect(queued.style == .warning)
        #expect(awaiting.style == .warning)
        #expect(queued.title != confirmed.title)
        #expect(awaiting.title != confirmed.title)
        #expect(queued.message != confirmed.message)
        #expect(awaiting.message != confirmed.message)
        #expect(queued.message != awaiting.message)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesSuppressesStaleToastWhenCancelledDuringRefresh() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("48"))
            let refreshCheckpoint = AsyncTestCheckpoint()
            var calls = ConversationGroupCalls.live
            calls.enableAccountDevices = { _, _, _ in
                Self.mutationResult(group: target, accountIdHex: primary.accountIdHex, acceptDisposition: .published)
            }
            calls.accountDevicesActivation = { _, _, _ in
                await refreshCheckpoint.pause()
                return accountDevicesReadiness(.alreadyEnabled)
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            let enableTask = Task {
                await viewModel.enableAccountDevices(prompter: GroupChangeAdvisoryPrompter())
            }
            await refreshCheckpoint.waitUntilPaused()
            appState.dismissToast()
            enableTask.cancel()
            await refreshCheckpoint.release()

            let message = await enableTask.value
            #expect(message == nil)
            #expect(appState.activeToast == nil)
            #expect(!viewModel.isEnablingAccountDevices)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesSuppressesStaleToastWhenRuntimeGenerationChangesDuringRefresh() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(
                client: client,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            // Onboarding owns a runtime without launching chat maintenance.
            appState.setPhase(.onboarding)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label
            let initialGeneration = appState.runtimeGeneration

            let target = group(name: "Design Team", id: hex("49"))
            let refreshCheckpoint = AsyncTestCheckpoint()
            var calls = ConversationGroupCalls.live
            calls.enableAccountDevices = { _, _, _ in
                Self.mutationResult(group: target, accountIdHex: primary.accountIdHex, acceptDisposition: .published)
            }
            calls.accountDevicesActivation = { _, _, _ in
                await refreshCheckpoint.pause()
                return accountDevicesReadiness(.alreadyEnabled)
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            let enableTask = Task {
                await viewModel.enableAccountDevices(prompter: GroupChangeAdvisoryPrompter())
            }
            await refreshCheckpoint.waitUntilPaused()
            appState.dismissToast()

            await appState.runtimeLifecycle.startRuntimeSuspension().value
            await appState.runtimeLifecycle.startForegroundActivation().value
            #expect(appState.runtimeGeneration > initialGeneration)
            // Restore the active profile so only runtimeGeneration distinguishes the stale refresh.
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            await refreshCheckpoint.release()
            let message = await enableTask.value
            #expect(message == nil)
            #expect(appState.activeToast == nil)
            #expect(!viewModel.isEnablingAccountDevices)
        }
    }

    private static func mutationResult(
        group: AppGroupRecordFfi,
        accountIdHex: String,
        acceptDisposition: SendAcceptDispositionFfi = .published,
        published: UInt32 = 1
    ) -> GroupMutationResultFfi {
        GroupMutationResultFfi(
            summary: SendSummaryFfi(
                published: published,
                messageIds: ["enable"],
                acceptDisposition: acceptDisposition,
                maintenanceDisposition: .ready
            ),
            details: GroupDetailsFfi(group: group, members: []),
            managementState: GroupManagementStateFfi(
                myAccountIdHex: accountIdHex,
                isSelfAdmin: true,
                isLastAdmin: true,
                canInvite: true,
                canLeave: false,
                requiresSelfDemoteBeforeLeave: false,
                leaveRequestPending: false,
                leaveRequestedAtMs: nil,
                leaveBlocked: false,
                canCancelLeave: false,
                lifecycleState: .stable,
                disbandingEnabled: false,
                disbanding: false,
                canEnableDisbanding: false,
                canDisband: false,
                disbandingBlockers: [],
                disbandRequest: nil,
                memberActions: []
            )
        )
    }
}
