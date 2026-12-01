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
    func windowEpochChangeRefreshesReadinessWithoutRefreshingSameEpoch() async throws {
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("40"))
            var readiness = accountDevicesReadiness(.eligible)
            var reads = 0
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                reads += 1
                return readiness
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            // First snapshot seeds the epoch without triggering an extra read.
            viewModel.installConversationWindow(conversationWindowSnapshot(groupIdHex: target.groupIdHex, epoch: 5))
            #expect(!ConversationViewModel.isAccountDevicesEpochChange(previousEpoch: nil, nextEpoch: 5))
            #expect(!ConversationViewModel.isAccountDevicesEpochChange(previousEpoch: 5, nextEpoch: 5))
            #expect(ConversationViewModel.isAccountDevicesEpochChange(previousEpoch: 5, nextEpoch: 6))

            // Same epoch does not re-read readiness.
            viewModel.installConversationWindow(conversationWindowSnapshot(groupIdHex: target.groupIdHex, epoch: 5))
            await Task.yield()
            #expect(reads == 0)

            // Advancing the epoch (for example, MDK's automatic activation commit) refreshes readiness.
            readiness = accountDevicesReadiness(.alreadyEnabled)
            viewModel.installConversationWindow(conversationWindowSnapshot(groupIdHex: target.groupIdHex, epoch: 6))
            try await eventually { viewModel.accountDevicesActivation == .alreadyEnabled }
            #expect(reads == 1)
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
            var enableCalls = 0
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                return accountDevicesReadiness(activation)
            }
            calls.enableAccountDevices = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                enableCalls += 1
                activation = .alreadyEnabled
                return Self.mutationResult(group: target, accountIdHex: primary.accountIdHex)
            }

            let viewModel = ConversationViewModel(
                appState: appState,
                group: target,
                groupCalls: calls
            )

            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .eligible)

            var notifiedGroupIds: [String] = []
            let errorMessage = await viewModel.enableAccountDevices(
                prompter: GroupChangeAdvisoryPrompter(),
                onGroupChanged: { notifiedGroupIds.append($0.groupIdHex) }
            )

            #expect(errorMessage == nil)
            #expect(enableCalls == 1)
            #expect(notifiedGroupIds == [target.groupIdHex])
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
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

    private static func mutationResult(group: AppGroupRecordFfi, accountIdHex: String) -> GroupMutationResultFfi {
        GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 1, messageIds: ["enable"]),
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
