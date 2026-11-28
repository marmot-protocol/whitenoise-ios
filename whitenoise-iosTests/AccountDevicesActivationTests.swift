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
            var activation: AccountDevicesActivationFfi = .membersNeedUpdate
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                return activation
            }

            let viewModel = ConversationViewModel(appState: appState, group: target, groupCalls: calls)
            await viewModel.refreshAccountDevicesActivation()
            #expect(viewModel.accountDevicesActivation == .membersNeedUpdate)

            // The last member rotates their leaf without changing AppGroupRecordFfi.
            activation = .eligible
            await viewModel.handleGroupStateUpdated(using: appState)
            #expect(viewModel.group == target)
            #expect(viewModel.accountDevicesActivation == .eligible)

            // Another admin enables linked devices without changing AppGroupRecordFfi.
            activation = .alreadyEnabled
            await viewModel.handleGroupStateUpdated(using: appState)
            #expect(viewModel.accountDevicesActivation == .alreadyEnabled)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func enableAccountDevicesAppliesMutationClearsCooldownAndRefreshesActivation() async throws {
        let suiteName = "AccountDevicesActivationTests.enable.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let appState = AppState.test(client: client)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let target = group(name: "Design Team", id: hex("42"))
            AccountDevicesNudgeCooldown.dismiss(
                accountIdHex: primary.accountIdHex,
                groupIdHex: target.groupIdHex,
                defaults: defaults
            )
            #expect(AccountDevicesNudgeCooldown.isCoolingDown(
                accountIdHex: primary.accountIdHex,
                groupIdHex: target.groupIdHex,
                defaults: defaults
            ))

            var activation: AccountDevicesActivationFfi = .eligible
            var enableCalls = 0
            var calls = ConversationGroupCalls.live
            calls.accountDevicesActivation = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                return activation
            }
            calls.enableAccountDevices = { _, accountRef, groupIdHex in
                #expect(accountRef == primary.label)
                #expect(groupIdHex == target.groupIdHex)
                enableCalls += 1
                activation = .alreadyEnabled
                return GroupMutationResultFfi(
                    summary: SendSummaryFfi(published: 1, messageIds: ["enable"]),
                    details: GroupDetailsFfi(group: target, members: []),
                    managementState: GroupManagementStateFfi(
                        myAccountIdHex: primary.accountIdHex,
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

            let viewModel = ConversationViewModel(
                appState: appState,
                group: target,
                groupCalls: calls,
                defaults: defaults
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
            #expect(!AccountDevicesNudgeCooldown.isCoolingDown(
                accountIdHex: primary.accountIdHex,
                groupIdHex: target.groupIdHex,
                defaults: defaults
            ))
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
            calls.accountDevicesActivation = { _, _, _ in .eligible }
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
                return .eligible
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
}
