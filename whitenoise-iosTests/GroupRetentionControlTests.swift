import Foundation
import MarmotKit
import Testing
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
        #expect(model.retentionPresentation.readOnlyReason == L10n.string("Only admins can change this."))
        model.reconcileRetentionEditorAccess()
        #expect(!model.showRetentionEditor)
        #expect(!model.openRetentionEditor())

        let updated = await model.updateRetention(seconds: 300, using: appState)
        #expect(!updated)
        #expect(!model.showRetentionEditor)
        #expect(!model.membershipActionInFlight)
        #expect(appState.activeToast == nil)
    }

    @Test func livePromotionEnablesRetentionEditorAndAdminUpdate() async throws {
        let appState = makeAppState()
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
        defer { probe.release() }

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
        try await probe.waitUntilStarted()
        #expect(model.membershipActionInFlight)

        probe.release()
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

    @Test func adminInFlightBlocksOpeningEditorAndConcurrentUpdate() async throws {
        let appState = makeAppState()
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
        defer { probe.release() }

        let first = Task { @MainActor in
            await model.updateRetention(seconds: 3_600, using: appState)
        }
        try await probe.waitUntilStarted()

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

        probe.release()
        let firstResult = await first.value
        #expect(firstResult)
        #expect(!model.membershipActionInFlight)
    }

    @Test func directMessagePreservesEditableRetentionControls() {
        let appState = makeAppState()
        let selfHex = hex("11")
        let peerHex = hex("22")
        var record = group(name: "", id: hex("bb"), admins: [selfHex, peerHex])
        record.disappearingMessageSecs = 86_400
        let conversation = ConversationViewModel(appState: appState, group: record)
        let members = [
            groupMember(memberIdHex: selfHex, isAdmin: true, isSelf: true),
            groupMember(memberIdHex: peerHex, isAdmin: true, isSelf: false),
        ]
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(group: record, members: members),
            managementState: managementState(isSelfAdmin: true, isLastAdmin: false)
        ))

        let model = groupDetailsModel(marmot: GroupDetailsMarmotDouble())
        model.conversation = conversation
        let presentation = model.retentionPresentation

        #expect(conversation.groupDisplay.isDirectMessage)
        #expect(model.canEditRetention)
        #expect(model.openRetentionEditor())
        #expect(model.showRetentionEditor)
        #expect(presentation.header == .actionButton(isEnabled: true))
        #expect(presentation.canEdit)
        #expect(presentation.readOnlyReason == nil)
    }

    // MARK: - Helpers

    private func makeAppState() -> AppState {
        let appState = AppState.test()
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
            groupMember(memberIdHex: adminHex, isAdmin: true, isSelf: false),
            groupMember(memberIdHex: selfHex, isAdmin: isAdmin, isSelf: true),
            groupMember(memberIdHex: memberHex, isAdmin: false, isSelf: false),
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
    private let started = TestLatch()
    private let completion = TestLatch()

    func publish(accountRef: String, groupIdHex: String, seconds: UInt64) async throws -> SendSummaryFfi {
        requests.append(Request(accountRef: accountRef, groupIdHex: groupIdHex, seconds: seconds))
        started.signal()
        await completion.hold()
        return SendSummaryFfi(published: 1, messageIds: [])
    }

    func waitUntilStarted(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await started.wait(sourceLocation: sourceLocation)
    }

    func release() {
        completion.signal()
    }
}
