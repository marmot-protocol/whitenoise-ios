import Testing
@testable import whitenoise_ios
import MarmotKit

struct AccountDevicesActivationOutcomeTests {

    @Test(arguments: [AccountDevicesActivationFfi.eligible, .notAdmin, .alreadyEnabled, .legacyGroup])
    func publishedCommitIsConfirmed(activation: AccountDevicesActivationFfi) {
        #expect(AccountDevicesActivationOutcome(disposition: .published, activation: activation) == .confirmed)
    }

    @Test func publishedCommitIsConfirmedWithoutAnActivationRead() {
        #expect(AccountDevicesActivationOutcome(disposition: .published, activation: nil) == .confirmed)
    }

    @Test(arguments: [SendAcceptDispositionFfi.acceptedPending, .completionUnknown])
    func unconfirmedCommitStaysPendingWhileGroupIsStillEligible(disposition: SendAcceptDispositionFfi) {
        #expect(AccountDevicesActivationOutcome(disposition: disposition, activation: .eligible) == .pending)
        #expect(AccountDevicesActivationOutcome(disposition: disposition, activation: nil) == .pending)
        #expect(AccountDevicesActivationOutcome(disposition: disposition, activation: .notAdmin) == .pending)
    }

    @Test(arguments: [SendAcceptDispositionFfi.acceptedPending, .completionUnknown])
    func unconfirmedCommitIsConfirmedOnceGroupReportsItEnabled(disposition: SendAcceptDispositionFfi) {
        #expect(AccountDevicesActivationOutcome(disposition: disposition, activation: .alreadyEnabled) == .confirmed)
    }

    @Test func offerWaitsOnlyWhileTheGroupsOwnCommitIsPendingAndTheGroupIsStillEligible() {
        #expect(AccountDevicesActivationOutcome.awaitsConfirmation(hasPendingCommit: true, activation: .eligible))
        #expect(!AccountDevicesActivationOutcome.awaitsConfirmation(hasPendingCommit: false, activation: .eligible))
        #expect(!AccountDevicesActivationOutcome.awaitsConfirmation(hasPendingCommit: true, activation: nil))
    }

    @Test(arguments: [AccountDevicesActivationFfi.alreadyEnabled, .notAdmin, .legacyGroup, .membersNeedUpdate])
    func pendingCommitDoesNotHoldAnOfferTheGroupNoLongerHas(activation: AccountDevicesActivationFfi) {
        #expect(!AccountDevicesActivationOutcome.awaitsConfirmation(hasPendingCommit: true, activation: activation))
    }
}
