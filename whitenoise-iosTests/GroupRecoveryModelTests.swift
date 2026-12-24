import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// The open chat's recovery area for a chat MDK set aside because it couldn't
/// load it: MDK keeps new messages, and Retry asks it to load the chat again.
@MainActor
struct GroupRecoveryModelTests {
    @Test(.marmotRuntimeConcurrencyLimit)
    func aSetAsideChatSaysSoAndOtherFailedReadsKeepTheGenericError() async throws {
        try await withTestClient { client in
            let fixture = SetAsideChatFixture(client: client)
            fixture.setAside = [AppQuarantinedGroupFfi(groupIdHex: fixture.groupID, reason: .openMlsLoadFailed)]

            await fixture.model.refresh(using: fixture.appState, groupID: fixture.groupID)
            #expect(fixture.model.setAsideReason == .openMlsLoadFailed)
            #expect(fixture.model.errorMessage == nil)
            #expect(fixture.model.hasContent)

            fixture.setAside = [AppQuarantinedGroupFfi(groupIdHex: hex("42"), reason: .openMlsLoadFailed)]
            await fixture.model.refresh(using: fixture.appState, groupID: fixture.groupID)
            #expect(fixture.model.setAsideReason == nil)
            #expect(fixture.model.errorMessage != nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func retryClearsARepairedChatAndExplainsOneThatIsStillSetAside() async throws {
        try await withTestClient { client in
            let fixture = SetAsideChatFixture(client: client)
            fixture.setAside = [AppQuarantinedGroupFfi(groupIdHex: fixture.groupID, reason: .groupRecordLoadFailed)]
            await fixture.model.refresh(using: fixture.appState, groupID: fixture.groupID)

            #expect(await !fixture.model.repair(using: fixture.appState, groupID: fixture.groupID))
            #expect(fixture.model.setAsideReason == .groupRecordLoadFailed)
            #expect(fixture.model.repairError != nil)

            fixture.repairs = true
            #expect(await fixture.model.repair(using: fixture.appState, groupID: fixture.groupID))
            #expect(fixture.model.setAsideReason == nil)
            #expect(fixture.model.repairError == nil)
            #expect(!fixture.model.hasContent)
            #expect(fixture.repairRequests == [fixture.groupID, fixture.groupID])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func aRepairThatFinishesUnderAnotherProfileIsIgnored() async throws {
        try await withTestClient { client in
            let fixture = SetAsideChatFixture(client: client)
            fixture.setAside = [AppQuarantinedGroupFfi(groupIdHex: fixture.groupID, reason: .openMlsLoadFailed)]
            await fixture.model.refresh(using: fixture.appState, groupID: fixture.groupID)
            fixture.duringRepair = { fixture.appState.activeAccountRef = "another-account" }
            fixture.repairs = true

            #expect(await !fixture.model.repair(using: fixture.appState, groupID: fixture.groupID))
            #expect(fixture.model.repairError == nil)
        }
    }
}

@MainActor
private final class SetAsideChatFixture {
    let appState: AppState
    let groupID = hex("41")
    /// What MDK lists as set aside; the status read fails for those chats.
    var setAside: [AppQuarantinedGroupFfi] = []
    var repairs = false
    var duringRepair: @MainActor () -> Void = {}
    private(set) var repairRequests: [String] = []
    private var isRepaired = false

    private(set) lazy var model = GroupRecoveryModel(calls: GroupRecoveryCalls(
        status: { [unowned self] _, _, groupIdHex in
            guard isRepaired else { throw MarmotKitError.UnknownGroup(groupIdHex: groupIdHex) }
            return GroupRecoveryStatusFfi(
                groupIdHex: groupIdHex, automaticRecoveryFailed: false, pendingReinvites: 0, failedReinvites: 0,
                rejoinInvitations: [], historyMayBeIncomplete: false, historyNoticeIds: [])
        },
        setAsideChats: { [unowned self] _, _ in setAside },
        repair: { [unowned self] _, _, groupIdHex in
            repairRequests.append(groupIdHex)
            duringRepair()
            if repairs {
                isRepaired = true
                setAside = []
            }
            return repairs
        }
    ))

    init(client: MarmotClient) {
        appState = AppState.test(client: client)
        let account = accountSummary("primary", byte: "a1")
        appState.accountStore.accounts = [account]
        appState.activeAccountRef = account.label
        appState.setPhase(.ready)
    }
}
