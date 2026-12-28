import MarmotKit
@testable import whitenoise_ios

/// The app as `RuntimeEventRouter` sees it: one signed-in profile, and no MDK.
@MainActor
final class RuntimeEventHostDouble: RuntimeEventHost {
    let accounts: [AccountSummaryFfi]
    let toastState: ToastState
    var runtimeEventsGeneration: Int? = 1
    var visibleChat: VisibleChatRoute?
    private(set) var contactChanges = 0
    private(set) var sweeps = 0

    init(account: AccountSummaryFfi = accountSummary("alice", byte: "11"), toastState: ToastState = ToastState()) {
        accounts = [account]
        self.toastState = toastState
    }

    var client: MarmotClient? { nil }
    var activeAccount: AccountSummaryFfi? { accounts.first }

    func currentMarmotClient() throws -> MarmotClient { throw ForegroundRuntimeMutationError.runtimeUnavailable }
    func contactsMayHaveChanged() { contactChanges += 1 }
    func rescheduleRetentionSweep() { sweeps += 1 }
    func updateAccountStores(for event: MarmotEventFfi) {}
}
