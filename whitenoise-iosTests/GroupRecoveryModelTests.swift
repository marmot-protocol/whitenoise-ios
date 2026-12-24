import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// The open chat's recovery area for a chat MDK set aside because it couldn't
/// load it: MDK keeps new messages, and Retry asks it to load the chat again.
@MainActor
struct GroupRecoveryModelTests {
    private let groupID = hex("41")

    @Test(.marmotRuntimeConcurrencyLimit)
    func aSetAsideChatSaysSoAndOtherFailedReadsKeepTheGenericError() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)

            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.setAsideReason == .openMlsLoadFailed)
            #expect(model.errorMessage == nil)
            #expect(model.hasContent)

            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: hex("42"), reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            #expect(model.setAsideReason == nil)
            #expect(model.errorMessage != nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func retryClearsARepairedChatAndExplainsOneThatIsStillSetAside() async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .groupRecordLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)

            #expect(await !model.repair(using: appState, groupID: groupID))
            #expect(model.setAsideReason == .groupRecordLoadFailed)
            #expect(model.repairError != nil)

            mdk.repairs = true
            #expect(await model.repair(using: appState, groupID: groupID))
            #expect(model.setAsideReason == nil)
            #expect(model.repairError == nil)
            #expect(!model.hasContent)
            #expect(mdk.repairRequests == [groupID, groupID])
        }
    }

    /// The caller reloads the open chat after a repair, so the profile may
    /// change neither while MDK works nor while the status is read again.
    @Test(.marmotRuntimeConcurrencyLimit, arguments: [false, true])
    func aRepairThatEndsUnderAnotherProfileIsNotReported(whileReadingStatus: Bool) async throws {
        try await withTestClient { client in
            let appState = readyAppState(client: client)
            let mdk = SetAsideChatStub()
            let model = GroupRecoveryModel(calls: mdk.calls)
            mdk.setAside = [AppQuarantinedGroupFfi(groupIdHex: groupID, reason: .openMlsLoadFailed)]
            await model.refresh(using: appState, groupID: groupID)
            mdk.repairs = true
            let switchProfile = { appState.activeAccountRef = "another-account" }
            if whileReadingStatus { mdk.duringStatusRead = switchProfile } else { mdk.duringRepair = switchProfile }

            #expect(await !model.repair(using: appState, groupID: groupID))
        }
    }

    private func readyAppState(client: MarmotClient) -> AppState {
        let appState = AppState.test(client: client)
        let account = accountSummary("primary", byte: "a1")
        appState.accountStore.accounts = [account]
        appState.activeAccountRef = account.label
        appState.setPhase(.ready)
        return appState
    }
}

@MainActor
private final class SetAsideChatStub {
    /// What MDK lists as set aside. The status read fails until a repair works.
    var setAside: [AppQuarantinedGroupFfi] = []
    var repairs = false
    var duringRepair: @MainActor () -> Void = {}
    var duringStatusRead: @MainActor () -> Void = {}
    private(set) var repairRequests: [String] = []
    private var isRepaired = false

    var calls: GroupRecoveryCalls {
        GroupRecoveryCalls(
            status: { _, _, groupIdHex in
                self.duringStatusRead()
                guard self.isRepaired else { throw MarmotKitError.UnknownGroup(groupIdHex: groupIdHex) }
                return GroupRecoveryStatusFfi(
                    groupIdHex: groupIdHex, automaticRecoveryFailed: false, pendingReinvites: 0, failedReinvites: 0,
                    rejoinInvitations: [], historyMayBeIncomplete: false, historyNoticeIds: [])
            },
            setAsideChats: { _, _ in self.setAside },
            repair: { _, _, groupIdHex in
                self.repairRequests.append(groupIdHex)
                self.duringRepair()
                if self.repairs {
                    self.isRepaired = true
                    self.setAside = []
                }
                return self.repairs
            }
        )
    }
}
