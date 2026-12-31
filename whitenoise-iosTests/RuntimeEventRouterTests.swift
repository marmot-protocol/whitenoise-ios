import MarmotKit
import Testing
@testable import whitenoise_ios

/// What the app does with an event once it arrives. `GroupChangeNoticeTests`
/// covers the wording.
@MainActor
struct RuntimeEventRouterTests {
    private let router = RuntimeEventRouter()
    private let host = RuntimeEventHostDouble()
    private var me: AccountSummaryFfi { host.accounts[0] }

    private func groupEvent(_ kind: GroupEventKindFfi, group: String = "group", account: String? = nil) -> MarmotEventFfi {
        .groupEvent(accountIdHex: account ?? me.accountIdHex, accountLabel: "alice", groupIdHex: group, event: kind)
    }

    @Test func localMembershipEventsRefreshOnlyTheOpenConversation() throws {
        host.visibleChat = VisibleChatRoute(accountRef: me.label, groupIdHex: "group")

        router.handle(groupEvent(.localGroupCopyRestored, group: "other"), generation: 1, host: host)
        #expect(router.groupMembershipUpdate == nil)
        router.handle(groupEvent(.messageReceived(senderIdHex: hex("22"), epoch: 1)), generation: 1, host: host)
        #expect(router.groupMembershipUpdate == nil)

        router.handle(groupEvent(.localGroupCopyTerminated(voluntary: false)), generation: 1, host: host)
        let first = try #require(router.groupMembershipUpdate)
        #expect(first.groupID == "group" && first.accountID == me.accountIdHex)
        router.handle(groupEvent(.groupMemberLeavesRemoved(epoch: 3)), generation: 1, host: host)
        #expect(router.groupMembershipUpdate?.id != first.id)
    }

    @Test func aGroupChangeReachesTheOpenChatTheContactsAndTheSweep() {
        let change = MarmotEventFfi.groupStateUpdated(accountIdHex: me.accountIdHex, accountLabel: "alice", groupIdHex: "group")
        router.handle(change, generation: 1, host: host)
        #expect(router.groupRecoveryUpdate == nil)
        #expect(host.contactChanges == 1)
        #expect(host.sweeps == 1)

        host.visibleChat = VisibleChatRoute(accountRef: me.label, groupIdHex: "group")
        router.handle(change, generation: 1, host: host)
        #expect(router.groupRecoveryUpdate?.groupID == "group")
    }

    @Test func groupDetailsRecoveryRouteReceivesGroupStateUpdatesWhenChatTimelineIsHidden() {
        let change = MarmotEventFfi.groupStateUpdated(accountIdHex: me.accountIdHex, accountLabel: "alice", groupIdHex: "group")
        router.groupDetailsRecoveryRoute = .init(accountID: me.accountIdHex, groupID: "group")
        router.handle(change, generation: 1, host: host)
        #expect(router.groupRecoveryUpdate?.groupID == "group")
        let token = router.groupRecoveryUpdate?.id

        let other = MarmotEventFfi.groupStateUpdated(accountIdHex: me.accountIdHex, accountLabel: "alice", groupIdHex: "other")
        router.handle(other, generation: 1, host: host)
        #expect(router.groupRecoveryUpdate?.id == token)
        router.handle(change, generation: 0, host: host)
        #expect(router.groupRecoveryUpdate?.id == token)
    }

    /// The reports are a screen of their own, so the chat's timeline is gone.
    @Test func moderationRefreshSurvivesNavigationAwayFromTheVisibleTimeline() {
        router.moderationProjectionRoute = .init(accountID: me.accountIdHex, groupID: "group")
        func update(_ group: String) -> MarmotEventFfi {
            .projectionUpdated(update: RuntimeProjectionUpdateFfi(
                accountIdHex: me.accountIdHex, accountLabel: "alice",
                update: TimelineProjectionUpdateFfi(
                    groupIdHex: group, messages: [], changes: [], chatListRow: nil, chatListTrigger: .snapshotRefresh)))
        }
        router.handle(update("group"), generation: 1, host: host)
        #expect(router.groupProjectionUpdate?.groupID == "group")
        let token = router.groupProjectionUpdate?.id
        router.handle(update("other-group"), generation: 1, host: host)
        #expect(router.groupProjectionUpdate?.id == token)
        router.handle(update("group"), generation: 0, host: host)
        #expect(router.groupProjectionUpdate?.id == token)
    }

    @Test func noticesRespectAccountAndRuntimeOwnership() {
        func superseded(_ account: String) -> MarmotEventFfi {
            .groupChangeSuperseded(
                accountIdHex: account, accountLabel: "private", groupIdHex: "group", commitIdHex: "commit",
                kind: "invite", outcome: "reinvite_required", reason: "concurrent_change")
        }
        func rewind(_ account: String) -> MarmotEventFfi {
            groupEvent(.groupHydrationQuarantined(reason: .rewindRestoreFailed), account: account)
        }
        for event in [superseded, rewind] {
            router.handle(event(me.accountIdHex), generation: 0, host: host)
            #expect(host.toastState.activeToast == nil)
            router.handle(event("unavailable-account"), generation: 1, host: host)
            #expect(host.toastState.activeToast == nil)
            router.handle(event(me.accountIdHex), generation: 1, host: host)
            #expect(host.toastState.activeToast?.style == .warning)
            host.toastState.dismiss()
        }

        host.runtimeEventsGeneration = nil
        router.handle(superseded(me.accountIdHex), generation: 1, host: host)
        #expect(host.toastState.activeToast == nil)
    }
}
