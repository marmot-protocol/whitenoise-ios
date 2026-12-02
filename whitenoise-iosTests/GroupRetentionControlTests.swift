import Foundation
import MarmotKit
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct GroupRetentionControlTests {

    @Test func nonAdminCannotOpenRetentionEditorOrTriggerUpdate() async {
        let appState = makeAppState()
        let conversation = makeGroupConversation(
            appState: appState,
            isAdmin: false,
            disappearingSecs: 86_400
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation

        #expect(!model.canEditRetention)
        #expect(!model.openRetentionEditor())
        #expect(!model.showRetentionEditor)

        let updated = await model.updateRetention(seconds: 300, using: appState)
        #expect(!updated)
        #expect(!model.showRetentionEditor)
        #expect(!model.membershipActionInFlight)
        #expect(appState.activeToast == nil)
    }

    @Test func disbandedGroupRejectsRetentionEditorAndUpdateEvenForAdmin() async {
        let appState = makeAppState()
        let conversation = makeGroupConversation(
            appState: appState,
            isAdmin: true,
            disappearingSecs: 86_400,
            disbanded: true
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation

        #expect(!model.canEditRetention)
        #expect(!model.openRetentionEditor())
        #expect(!model.showRetentionEditor)

        let updated = await model.updateRetention(seconds: 0, using: appState)
        #expect(!updated)
        #expect(!model.membershipActionInFlight)
        #expect(appState.activeToast == nil)
    }

    @Test func liveDemotionClosesOpenEditorAndBlocksStaleSubmission() async {
        let appState = makeAppState()
        let conversation = makeGroupConversation(
            appState: appState,
            isAdmin: true,
            disappearingSecs: 86_400
        )
        let marmot = GroupDetailsMarmotDouble()
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation

        #expect(model.canEditRetention)
        #expect(model.openRetentionEditor())
        #expect(model.showRetentionEditor)

        // Simulate a live admin demotion arriving while the editor sheet is open.
        applyRole(to: conversation, isAdmin: false)

        #expect(!model.canEditRetention)
        #expect(!model.openRetentionEditor())

        let updated = await model.updateRetention(seconds: 300, using: appState)
        #expect(!updated)
        #expect(!model.showRetentionEditor)
        #expect(!model.membershipActionInFlight)
        #expect(appState.activeToast == nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit) func livePromotionEnablesRetentionEditorAndAdminUpdate() async throws {
        try await withTestClient { client in
            let appState = makeAppState(client: client)
            let conversation = makeGroupConversation(
                appState: appState,
                isAdmin: false,
                disappearingSecs: 86_400
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let probe = GroupRetentionPublishProbe()
            model.conversation = conversation
            marmot.updateMessageRetention = { accountRef, groupIdHex, seconds in
                try await probe.publish(accountRef: accountRef, groupIdHex: groupIdHex, seconds: seconds)
            }

            #expect(!model.canEditRetention)
            #expect(!model.openRetentionEditor())

            // Simulate a live promotion to admin while Group Details remains open.
            applyRole(to: conversation, isAdmin: true)

            #expect(model.canEditRetention)
            #expect(model.openRetentionEditor())
            #expect(model.showRetentionEditor)

            let updateTask = Task { @MainActor in
                await model.updateRetention(seconds: 300, using: appState)
            }
            await probe.waitUntilStarted()
            #expect(model.membershipActionInFlight)

            probe.completeFirst()
            let updated = await updateTask.value

            #expect(updated)
            #expect(!model.membershipActionInFlight)
            #expect(probe.requests == [
                GroupRetentionPublishProbe.Request(
                    accountRef: "self-account",
                    groupIdHex: hex("aa"),
                    seconds: 300
                ),
            ])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit) func adminInFlightBlocksOpeningEditorAndConcurrentUpdate() async throws {
        try await withTestClient { client in
            let appState = makeAppState(client: client)
            let conversation = makeGroupConversation(
                appState: appState,
                isAdmin: true,
                disappearingSecs: 86_400
            )
            let marmot = GroupDetailsMarmotDouble()
            let model = groupDetailsModel(marmot: marmot)
            let probe = GroupRetentionPublishProbe()
            model.conversation = conversation
            marmot.updateMessageRetention = { accountRef, groupIdHex, seconds in
                try await probe.publish(accountRef: accountRef, groupIdHex: groupIdHex, seconds: seconds)
            }

            let first = Task { @MainActor in
                await model.updateRetention(seconds: 3_600, using: appState)
            }
            await probe.waitUntilStarted()

            #expect(model.membershipActionInFlight)
            #expect(!model.openRetentionEditor())
            #expect(!model.showRetentionEditor)

            let second = Task { @MainActor in
                await model.updateRetention(seconds: 0, using: appState)
            }
            let secondResult = await second.value
            #expect(!secondResult)
            #expect(probe.requests == [
                GroupRetentionPublishProbe.Request(
                    accountRef: "self-account",
                    groupIdHex: hex("aa"),
                    seconds: 3_600
                ),
            ])

            probe.completeFirst()
            let firstResult = await first.value
            #expect(firstResult)
            #expect(!model.membershipActionInFlight)
        }
    }

    @Test func directMessagePreservesEditableRetentionControls() {
        let appState = makeAppState()
        let selfHex = hex("11")
        let peerHex = hex("22")
        var record = group(name: "", id: hex("bb"), admins: [selfHex, peerHex])
        record.disappearingMessageSecs = 86_400
        let conversation = ConversationViewModel(appState: appState, group: record)
        let members = [
            GroupMemberDetailsFfi(
                memberIdHex: selfHex,
                account: selfHex,
                local: true,
                isAdmin: true,
                isSelf: true,
                npub: "npub1self",
                displayName: "You"
            ),
            GroupMemberDetailsFfi(
                memberIdHex: peerHex,
                account: peerHex,
                local: false,
                isAdmin: true,
                isSelf: false,
                npub: "npub1peer",
                displayName: "Alice"
            ),
        ]
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(group: record, members: members),
            managementState: managementState(isSelfAdmin: true, isLastAdmin: false)
        ))

        let model = groupDetailsModel(marmot: GroupDetailsMarmotDouble())
        model.conversation = conversation
        let presentation = GroupRetentionControlPresentation.resolve(
            canEditGroup: conversation.canEditGroup,
            isGroupDisbandingOrDisbanded: conversation.isGroupDisbandingOrDisbanded,
            membershipActionInFlight: model.membershipActionInFlight,
            disappearingMessageSecs: conversation.group.disappearingMessageSecs,
            locale: Locale(identifier: "en_US")
        )

        #expect(conversation.groupDisplay.isDirectMessage)
        #expect(model.canEditRetention)
        #expect(model.openRetentionEditor())
        #expect(model.showRetentionEditor)
        #expect(presentation.header == .actionButton(isEnabled: true))
        #expect(presentation.showsSettingsDisclosure)
        #expect(presentation.readOnlyReason == nil)
    }

    @Test func hostedGroupDetailsRendersAcrossLiveRoleTransitions() async throws {
        let appState = makeAppState()
        let conversation = makeGroupConversation(
            appState: appState,
            isAdmin: false,
            disappearingSecs: 86_400
        )
        let host = UIHostingController(
            rootView: NavigationStack {
                GroupDetailsView(viewModel: conversation)
            }
            .environment(appState)
        )

        try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 393, height: 852)) { window in
            try await settleLayout(window) { window.subviews.count }
            #expect(!conversation.canEditGroup)

            applyRole(to: conversation, isAdmin: true)
            try await settleLayout(window) { conversation.canEditGroup }
            #expect(conversation.canEditGroup)

            applyRole(to: conversation, isAdmin: false)
            try await settleLayout(window) { conversation.canEditGroup }
            #expect(!conversation.canEditGroup)
        }
    }

    // MARK: - Helpers

    private func makeAppState(client: MarmotClient? = nil) -> AppState {
        let appState = AppState.test(client: client)
        let selfAccount = accountSummary("self-account", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label
        return appState
    }

    private func makeGroupConversation(
        appState: AppState,
        isAdmin: Bool,
        disappearingSecs: UInt64,
        disbanded: Bool = false
    ) -> ConversationViewModel {
        let selfHex = hex("11")
        let adminHex = hex("22")
        var record = group(
            name: "Design Critique",
            id: hex("aa"),
            admins: isAdmin ? [selfHex, adminHex] : [adminHex],
            disbanded: disbanded
        )
        record.disappearingMessageSecs = disappearingSecs
        let conversation = ConversationViewModel(appState: appState, group: record)
        applyRole(to: conversation, isAdmin: isAdmin, disbanded: disbanded)
        return conversation
    }

    private func applyRole(
        to conversation: ConversationViewModel,
        isAdmin: Bool,
        disbanded: Bool = false
    ) {
        let selfHex = hex("11")
        let adminHex = hex("22")
        let memberHex = hex("33")
        var record = conversation.group
        record.admins = isAdmin ? [selfHex, adminHex] : [adminHex]
        record.disbanded = disbanded
        let members = [
            GroupMemberDetailsFfi(
                memberIdHex: adminHex,
                account: adminHex,
                local: false,
                isAdmin: true,
                isSelf: false,
                npub: "npub1admin",
                displayName: "Alice"
            ),
            GroupMemberDetailsFfi(
                memberIdHex: selfHex,
                account: selfHex,
                local: true,
                isAdmin: isAdmin,
                isSelf: true,
                npub: "npub1self",
                displayName: "You"
            ),
            GroupMemberDetailsFfi(
                memberIdHex: memberHex,
                account: memberHex,
                local: false,
                isAdmin: false,
                isSelf: false,
                npub: "npub1member",
                displayName: "Bob"
            ),
        ]
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(group: record, members: members),
            managementState: managementState(isSelfAdmin: isAdmin, isLastAdmin: false)
        ))
    }
}

@MainActor
private final class GroupRetentionPublishProbe {
    struct Request: Equatable {
        let accountRef: String
        let groupIdHex: String
        let seconds: UInt64
    }

    private(set) var requests: [Request] = []
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingCalls: [CheckedContinuation<SendSummaryFfi, Error>] = []

    func publish(accountRef: String, groupIdHex: String, seconds: UInt64) async throws -> SendSummaryFfi {
        requests.append(Request(accountRef: accountRef, groupIdHex: groupIdHex, seconds: seconds))
        let waiters = startedWaiters
        startedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingCalls.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard requests.isEmpty else { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func completeFirst(published: UInt32 = 1) {
        guard !pendingCalls.isEmpty else { return }
        let continuation = pendingCalls.removeFirst()
        continuation.resume(returning: SendSummaryFfi(published: published, messageIds: []))
    }
}
