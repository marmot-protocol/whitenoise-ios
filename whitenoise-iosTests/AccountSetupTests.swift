import Foundation
import Testing
import MarmotKit
@testable import whitenoise_ios

@MainActor
struct AccountSetupTests {
    @Test func aSizeRefusalDuringSetupShowsTheSizeMessageNotAGenericRetry() {
        let tooLarge = AccountSetupFailure.operation(MarmotKitError.EventTooLarge(artifact: .other, sizeClass: .over4Mib))
        #expect(tooLarge == .tooLarge)
        #expect(tooLarge.message == UserFacingError.message(for: MarmotKitError.EventTooLarge(artifact: .other, sizeClass: .over4Mib)))
        #expect(AccountSetupFailure.operation(MarmotKitError.OnboardingActionUnavailable) == .settingsChanged)
        #expect(AccountSetupFailure.operation(URLError(.timedOut)) == .operation)
    }

    @Test func discoverySearchFailsOnlyOnAThrownErrorOrLostUpdates() {
        #expect(AccountSetupDiscoveryOutcome.failure(nil, isConnected: true) == nil)
        #expect(AccountSetupDiscoveryOutcome.failure(.operation, isConnected: true) == .discovery)
        #expect(AccountSetupDiscoveryOutcome.failure(.settingsChanged, isConnected: true) == .settingsChanged)
        #expect(AccountSetupDiscoveryOutcome.failure(nil, isConnected: false) == .updatesStopped)
    }

    @Test func setupFailureLogsCaseNamesWithoutPayloads() {
        let relay = "wss://private.example.com"
        let command = AccountSetupLogLabel.caseName(AccountSetupCommand.discovery([relay]))
        let error = AccountSetupLogLabel.caseName(MarmotKitError.UnknownAccount(accountRef: relay))
        #expect(!command.contains(relay) && !command.isEmpty)
        #expect(!error.contains(relay) && !error.isEmpty)
        #expect(AccountSetupLogLabel.caseName(MarmotKitError.OnboardingActionUnavailable) != AccountSetupLogLabel.caseName(MarmotKitError.UserBlocked))
    }

    @Test func profileProgressDistinguishesLookupFromPublicationAndExitActions() {
        var value = proposalSnapshot(step: .profile)
        value.steps[0].actions = [.retry]
        let publication = AccountSetupProfilePresentation(snapshot: value)
        #expect(publication.progress(for: .retry) == .saving)

        value.proposal = nil
        let lookup = AccountSetupProfilePresentation(snapshot: value)
        #expect(lookup.progress(for: .retry) == .checking)
        #expect(lookup.progress(for: nil) == .checking)
        #expect(lookup.progress(for: .save) == .saving)
        #expect(lookup.progress(for: .skip) == .skipping)
        #expect(lookup.progress(for: .cancelRepair) == .discarding)
    }

    @Test func profileProgressDoesNotMasqueradeAsLookupOrPublicationFailure() {
        var value = proposalSnapshot(step: .profile)
        value.steps[0].status = .checking
        value.steps[0].actions = []
        var presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.feedback(hasFailure: false, isBusy: false) == .working)
        value.proposal = nil
        presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.feedback(hasFailure: false, isBusy: false) == .working)
        #expect(presentation.feedback(hasFailure: true, isBusy: false) == .actionFailure)

        // A retry starts with the previous failure snapshot until MDK sends an update.
        value.steps[0].status = .retryableFailure
        value.steps[0].actions = [.retry]
        presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.feedback(hasFailure: true, isBusy: true) == .working)
        #expect(presentation.feedback(hasFailure: false, isBusy: false) == .lookupFailure)

        value.proposal = proposalSnapshot(step: .profile).proposal
        presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.feedback(hasFailure: false, isBusy: true) == .working)
        #expect(presentation.feedback(hasFailure: false, isBusy: false) == .interrupted)
    }

    @Test(arguments: [OnboardingStatusFfi.passed, .skipped])
    func completedProfileNeverShowsAnErrorDuringDismissal(status: OnboardingStatusFfi) {
        var value = snapshot()
        value.steps = [.init(step: .profile, status: status, findings: [], actions: [], checkedAt: nil)]
        let presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.feedback(hasFailure: true, isBusy: false) == .complete)
    }

    @Test func editableProfileNeverOffersAnImplicitSaveRetry() {
        var value = snapshot()
        value.steps = [.init(step: .profile, status: .needsInput, findings: [],
                             actions: [.retry, .editDiscoveryRelays, .editProfile, .continueWithout], checkedAt: nil)]
        let presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.primaryAction(failure: nil) == .init(action: .save, isRetry: false))
        #expect(presentation.primaryAction(failure: .init(action: .skip, message: "Skip failed"))
                == .init(action: .save, isRetry: false))
        #expect(presentation.canSkip)
        #expect(presentation.primaryAction(failure: .init(action: .save, message: "Save failed"))
                == .init(action: .save, isRetry: true))
    }

    @Test func editingAfterAFailedSaveRestoresSaveInsteadOfRetry() {
        let presentation = AccountSetupProfilePresentation(snapshot: proposalSnapshot(step: .profile))
        #expect(presentation.primaryAction(failure: .init(action: .save, message: "Save failed", draftWasEdited: true))
                == .init(action: .save, isRetry: false))
        #expect(presentation.primaryAction(failure: .init(action: .save, message: "Save failed"))
                == .init(action: .save, isRetry: true))
        #expect(presentation.primaryAction(failure: .init(action: .cancelRepair, message: "Back failed"))
                == .init(action: .save, isRetry: false))
        #expect(presentation.canCancelRepair)
    }

    @Test func pendingProfileDiscardRecognizesTheRefreshedCheckpoint() {
        var value = proposalSnapshot(step: .profile)
        let pending = AccountSetupProfilePresentation.PendingDiscard(snapshot: value)
        #expect(!pending.isComplete(in: value))
        value.revision += 1
        #expect(!pending.isComplete(in: value))
        // Cancellation can commit before the suspended UI receives its completion.
        value.proposal = nil
        #expect(pending.isComplete(in: value))
        #expect(value.steps[0].status == .needsInput)

        value.revision = 8
        #expect(!pending.isComplete(in: value))
        value.revision = 9
        value.recoveryEpoch = "another-attempt"
        #expect(!pending.isComplete(in: value))
        value.recoveryEpoch = nil
        value.accountIdHex = String(repeating: "b", count: 64)
        #expect(!pending.isComplete(in: value))
    }

    @Test func interruptedProfileOffersPrimaryRetryWithoutSkipOrEditing() {
        var value = proposalSnapshot(step: .profile)
        value.steps[0].actions = [.retry]
        var presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.primaryAction(failure: nil) == .init(action: .retry, isRetry: true))
        #expect(presentation.primaryAction(failure: .init(action: .save, message: "Save failed", draftWasEdited: true))
                == .init(action: .retry, isRetry: true))
        #expect(!presentation.canEdit && !presentation.canSkip && !presentation.canCancelRepair)

        #expect(!presentation.offersCancelSignIn)

        // A restored approved publish can offer only cancelOnboarding.
        value.steps[0].actions = [.cancelOnboarding]
        presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.primaryAction(failure: nil) == nil)
        #expect(presentation.offersCancelSignIn)
    }

    @Test func discardingAProfileProposalClosesOnlyAfterConfirmedCancellation() {
        var value = proposalSnapshot(step: .profile)
        #expect(!AccountSetupProfilePresentation.shouldDismiss(after: .cancelRepair, snapshot: value, errorMessage: nil))

        // MDK returns NeedsInput with no proposal after cancellation, not Passed or Skipped.
        value.proposal = nil
        value.steps[0].actions = [.retry, .editProfile, .continueWithout]
        #expect(AccountSetupProfilePresentation.shouldDismiss(after: .cancelRepair, snapshot: value, errorMessage: nil))
        #expect(!AccountSetupProfilePresentation.shouldDismiss(after: .cancelRepair, snapshot: value, errorMessage: "Cancellation failed"))
        #expect(!AccountSetupProfilePresentation.shouldDismiss(after: .skip, snapshot: value, errorMessage: nil))

        value.steps[0].status = .skipped
        #expect(AccountSetupProfilePresentation.shouldDismiss(after: .skip, snapshot: value, errorMessage: nil))
        #expect(!AccountSetupProfilePresentation.shouldDismiss(after: .skip, snapshot: value, errorMessage: "Skip failed"))
    }

    @Test func profileLookupFailureDoesNotOfferEditing() {
        var value = snapshot()
        value.steps = [.init(step: .profile, status: .retryableFailure, findings: [],
                             actions: [.retry, .continueWithout], checkedAt: nil)]
        let presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(!presentation.canEdit)
        #expect(presentation.canRetry)
        #expect(presentation.canSkip)
        #expect(presentation.profile == nil)
        #expect(presentation.primaryAction(failure: nil) == .init(action: .retry, isRetry: true))
    }

    @Test func profileDraftRemainsReadOnlyWhilePublicationIsInterrupted() {
        var value = snapshot()
        value.steps = [.init(step: .profile, status: .retryableFailure, findings: [],
                             actions: [.retry], checkedAt: nil)]
        let profile = UserProfileMetadataFfi(name: "Alex", displayName: nil, about: nil,
                                            picture: nil, banner: nil, nip05: nil, lud16: nil)
        value.proposal = .init(step: .profile, revision: value.revision, previousEventId: nil,
                               readRelays: [], writeRelays: [], profile: profile, follows: nil, relayRepair: nil)
        let interrupted = AccountSetupProfilePresentation(snapshot: value)
        #expect(interrupted.isInterrupted)
        #expect(interrupted.profile == profile)
        #expect(!interrupted.canEdit && !interrupted.canSkip)
        #expect(interrupted.canRetry)

        value.steps[0].actions = [.approveRepair, .cancelRepair]
        let editable = AccountSetupProfilePresentation(snapshot: value)
        #expect(!editable.isInterrupted)
        #expect(editable.canEdit && editable.canCancelRepair)
        #expect(!editable.canRetry && !editable.canSkip)
    }

    @Test func optionalProfileFormDoesNotUseAnUnrelatedRepairProposal() {
        var value = snapshot()
        value.steps = [.init(step: .profile, status: .needsInput, findings: [],
                             actions: [.editProfile, .continueWithout], checkedAt: nil)]
        value.proposal = .init(step: .relays, revision: value.revision, previousEventId: nil,
                               readRelays: ["wss://relay.example.com"], writeRelays: [], profile: nil, follows: nil, relayRepair: nil)
        let presentation = AccountSetupProfilePresentation(snapshot: value)
        #expect(presentation.canEdit && presentation.canSkip)
        #expect(!presentation.isInterrupted)
        #expect(presentation.profile == nil)
    }

    @Test func profileOptionalityFollowsTheOfferedActions() {
        var step = snapshot().steps[0]
        step.step = .profile
        step.findings = [onboardingFinding(issue: .missing, endpoint: nil)]
        step.actions = [.editProfile, .continueWithout]
        #expect(AccountSetupPresentation.checkState(step) == .optionalReview)

        step.status = .retryableFailure
        step.findings = [onboardingFinding(issue: .timedOut, endpoint: nil)]
        step.actions = [.retry, .continueWithout]
        #expect(AccountSetupPresentation.checkState(step) == .optionalReview)

        // An interrupted profile publication cannot promise a skip that MDK does not offer.
        step.findings = [onboardingFinding(issue: .publicationFailed, endpoint: nil)]
        step.actions = [.retry]
        #expect(AccountSetupPresentation.checkState(step) == .requiredFix)
    }

    @Test func deviceAcknowledgmentIsDifferentFromARequiredRepair() {
        var step = snapshot().steps[0]
        #expect(AccountSetupPresentation.checkState(step) == .acknowledgment)
        step.actions = [.retry]
        step.status = .retryableFailure
        #expect(AccountSetupPresentation.checkState(step) == .requiredFix)

        step.step = .relays
        step.actions = [.useRecommendedRelays, .editDiscoveryRelays]
        #expect(AccountSetupPresentation.checkState(step) == .requiredFix)
    }

    @Test func errorsPreserveTheExplanationAndIdentifyFailedClose() {
        let error = L10n.string("Couldn’t close sign-in. Try again when the current update has finished.")
        let header = AccountSetupPresentation.header(
            snapshot(ready: true), reviewStep: nil, errorMessage: error, isOpeningChats: false, closeFailed: true
        )
        #expect(header.title == L10n.string("Couldn’t close sign-in"))
        #expect(header.subtitle == error)

        let refreshError = L10n.string("Couldn’t refresh your accounts. Try again.")
        let opening = AccountSetupPresentation.header(
            snapshot(ready: true), reviewStep: nil, errorMessage: refreshError, isOpeningChats: true, closeFailed: false
        )
        #expect(opening.title == L10n.string("Couldn’t continue signing in"))
        #expect(opening.subtitle == refreshError)
    }

    @Test func cancellationFeedbackNeverClaimsChecksAreRunningOrChatsAreReady() {
        let pending = AccountSetupPresentation.header(
            snapshot(ready: true, cancellationPending: true), reviewStep: nil, errorMessage: nil,
            isOpeningChats: false, closeFailed: false
        )
        #expect(pending.title == L10n.string("Closing sign-in"))
        let finished = AccountSetupPresentation.header(
            snapshot(ready: true, cancellationPending: true), reviewStep: nil, errorMessage: nil,
            isOpeningChats: false, closeFailed: false, isCancelled: true
        )
        #expect(finished.title == L10n.string("Sign-in cancelled"))
        #expect(finished.subtitle == L10n.string("Close this screen and sign in again to continue. Your saved identity and completed changes are kept."))
        let failed = AccountSetupPresentation.header(
            snapshot(cancellationPending: true), reviewStep: nil, errorMessage: "failure",
            isOpeningChats: false, closeFailed: true
        )
        #expect(failed.title == L10n.string("Couldn’t close sign-in"))
        #expect(failed.subtitle == "failure")
    }

    @Test func readyHeaderDistinguishesOpeningFromReady() {
        let ready = AccountSetupPresentation.header(
            snapshot(ready: true), reviewStep: nil, errorMessage: nil, isOpeningChats: false, closeFailed: false
        )
        let opening = AccountSetupPresentation.header(
            snapshot(ready: true), reviewStep: nil, errorMessage: nil, isOpeningChats: true, closeFailed: false
        )
        #expect(ready.title == L10n.string("You’re ready to chat"))
        #expect(opening.title == ready.title)
        #expect(ready.subtitle == L10n.string("Open Chats to start messaging."))
        #expect(opening.subtitle == L10n.string("Opening your chats…"))
    }

    @Test func reviewPromptRequiresAnAvailableCurrentDecision() {
        var current = snapshot()
        var profile = current.steps[0]
        profile.step = .profile
        profile.status = .checking
        profile.actions = []
        current.steps.insert(profile, at: 0)
        let queued = AccountSetupPresentation.header(
            current, reviewStep: AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true),
            errorMessage: nil, isOpeningChats: false, closeFailed: false
        )
        #expect(queued.title == L10n.string("Getting ready to chat"))
        #expect(queued.subtitle == L10n.string("We’re checking your profile and connection."))

        current.steps[0].status = .skipped
        let disconnected = AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: false)
        #expect(disconnected == nil)
        let reconnecting = AccountSetupPresentation.header(
            current, reviewStep: disconnected, errorMessage: nil, isOpeningChats: false, closeFailed: false
        )
        #expect(reconnecting.title == queued.title)
        #expect(reconnecting.subtitle == queued.subtitle)

        let connected = AccountSetupPresentation.header(
            current, reviewStep: AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true),
            errorMessage: nil, isOpeningChats: false, closeFailed: false
        )
        #expect(connected.title == L10n.string("A little more to do"))
        #expect(connected.subtitle == L10n.string("Review the item below to continue."))
    }

    @Test func reviewDestinationFollowsTheCurrentUnfinishedCheck() {
        var current = snapshot()
        var profile = current.steps[0]
        profile.step = .profile
        profile.status = .skipped
        profile.actions = []
        current.steps.insert(profile, at: 0)
        #expect(AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true) == .singleDevice)

        current.steps[0].status = .needsInput
        current.steps[0].actions = [.editProfile, .continueWithout]
        #expect(AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true) == .profile)

        // A later decision must not jump ahead of the check that is still running or queued.
        current.steps[0].status = .checking
        #expect(AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true) == nil)
        current.steps[0].status = .pending
        #expect(AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true) == nil)
        #expect(AccountSetupPresentation.stepToReview(snapshot(), isBusy: true, isConnected: true) == nil)
        #expect(AccountSetupPresentation.stepToReview(snapshot(ready: true), isBusy: false, isConnected: true) == nil)
        #expect(AccountSetupPresentation.stepToReview(snapshot(cancellationPending: true), isBusy: false, isConnected: true) == nil)
    }

    @Test func aMissingProfileOpensTheNameFormOnlyWhenItIsTheCurrentEditableDecision() {
        var current = snapshot()
        var profile = current.steps[0]
        profile.step = .profile
        profile.status = .needsInput
        profile.actions = [.editProfile, .continueWithout]
        current.steps.insert(profile, at: 0)
        let opens: (OnboardingSnapshotFfi, Bool, Bool) -> Bool = {
            AccountSetupPresentation.opensProfileAutomatically($0, isBusy: $1, isConnected: $2, formShown: false)
        }
        #expect(opens(current, false, true))
        #expect(!AccountSetupPresentation.opensProfileAutomatically(
            current, isBusy: false, isConnected: true, formShown: true
        ))
        #expect(!opens(current, true, true))
        #expect(!opens(current, false, false))

        var reviewing = current
        reviewing.proposal = proposalSnapshot(step: .profile).proposal
        reviewing.proposal?.profile = UserProfileMetadataFfi(
            name: "Alex", displayName: nil, about: nil, picture: nil, nip05: nil, lud16: nil
        )
        #expect(!opens(reviewing, false, true))

        var withoutEdit = current
        withoutEdit.steps[0].actions = [.retry, .continueWithout]
        withoutEdit.steps[0].status = .retryableFailure
        #expect(!opens(withoutEdit, false, true))

        var finished = current
        finished.steps[0].status = .skipped
        finished.steps[0].actions = []
        #expect(AccountSetupPresentation.stepToReview(finished, isBusy: false, isConnected: true) == .singleDevice)
        #expect(!opens(finished, false, true))

        for step in [OnboardingStepFfi.follows, .relays, .inboxRelays, .singleDevice, .keyPackage] {
            var other = current
            other.steps[0].step = step
            #expect(!opens(other, false, true))
        }
    }

    @Test func theNameFormOpensByItselfOncePerSignIn() {
        let attempt = AccountSetupModel(snapshot: snapshot(revision: 1))
        attempt.profileFormDidAppear()
        attempt.apply(snapshot(revision: 2))
        attempt.suspend()
        #expect(attempt.hasShownProfileForm)

        let nextSignIn = AccountSetupModel(snapshot: snapshot(revision: 1))
        #expect(!nextSignIn.hasShownProfileForm)
    }

    @Test func finishedRunLeavingAQueuedCheckOffersCheckAgain() {
        var current = snapshot()
        current.steps[0].status = .checking
        current.steps[0].actions = [.cancelOnboarding]
        let stalled: (OnboardingSnapshotFfi, Bool, Bool, Bool, Bool) -> Bool = {
            AccountSetupWayForward.needsCheckAgain($0, isBusy: $1, isConnected: $2, hasFailure: $3, isCancelled: $4)
        }
        #expect(stalled(current, false, true, false, false))
        #expect(AccountSetupPresentation.stepToReview(current, isBusy: false, isConnected: true) == nil)
        // A running check, a lost connection, an error with its own retry, or a cancelled attempt is not stalled.
        #expect(!stalled(current, true, true, false, false))
        #expect(!stalled(current, false, false, false, false))
        #expect(!stalled(current, false, true, true, false))
        #expect(!stalled(current, false, true, false, true))
        current.steps[0].status = .pending
        #expect(stalled(current, false, true, false, false))
        // A step that needs a decision is reviewed instead.
        #expect(!stalled(snapshot(), false, true, false, false))
        #expect(!stalled(snapshot(ready: true), false, true, false, false))
        #expect(!stalled(snapshot(status: .checking, cancellationPending: true), false, true, false, false))
    }

    @Test func followsWithoutARenderedActionOffersCancelSignIn() {
        // Setup never publishes follows, so editFollows alone is no way forward.
        #expect(AccountSetupWayForward.followsNeedsCancelSignIn([.editFollows, .cancelOnboarding]))
        #expect(AccountSetupWayForward.followsNeedsCancelSignIn([]))
        for action in [OnboardingActionFfi.retry, .cancelRepair, .continueWithout] {
            #expect(!AccountSetupWayForward.followsNeedsCancelSignIn([.editFollows, action]))
        }
    }

    @Test func accountRelaysAddGeneralPurposeRelaysOnlyToProductionSeeds() {
        #expect(AppContainerConfig.accountRelays(runtimeRelays: AppContainerConfig.seedRelays) == [
            "wss://relay.eu.whitenoise.chat", "wss://relay.us.whitenoise.chat",
            "wss://nos.lol", "wss://relay.primal.net", "wss://whitenoise.nostrdev.com"
        ])
        let local = ["ws://127.0.0.1:7777"]
        #expect(AppContainerConfig.accountRelays(runtimeRelays: local) == local)
    }

    @Test func failedRestartCannotReuseACancelledCheckpoint() async throws {
        let original = snapshot()
        await #expect(throws: MarmotKitError.OnboardingActionUnavailable) {
            try await AccountSetupRecovery.restartIfPossible(snapshot: original, cancel: {}, begin: {
                throw MarmotKitError.OnboardingActionUnavailable
            })
        }
    }

    @Test func failedCancellationCannotRestartOrApproveAnOldCheckpoint() async throws {
        let original = snapshot()
        var restarted = false
        await #expect(throws: MarmotKitError.OnboardingActionUnavailable) {
            try await AccountSetupRecovery.restartIfPossible(snapshot: original, cancel: {
                throw MarmotKitError.OnboardingActionUnavailable
            }, begin: { restarted = true; return original })
        }
        #expect(!restarted)
    }

    @Test func cancellationDuringCheckpointRecoveryPropagates() async throws {
        await #expect(throws: CancellationError.self) {
            try await AccountSetupRecovery.restartIfPossible(snapshot: snapshot(), cancel: {
                throw CancellationError()
            }, begin: { snapshot(ready: true) })
        }
    }

    @Test func relayFindingsNameTheAffectedAddressWithoutDuplicates() {
        let retired = onboardingFinding(issue: .retiredRelay, endpoint: "wss://relay.damus.io")
        let unreachable = onboardingFinding(issue: .unreachable, endpoint: "wss://example.com")
        #expect(AccountSetupPresentation.findingMessages([retired, retired, unreachable]) == [
            AccountSetupPresentation.issue(.retiredRelay) + "\nwss://relay.damus.io",
            AccountSetupPresentation.issue(.unreachable) + "\nwss://example.com"
        ])
    }

    @Test func answeredRelaysAreNotListedAsProblems() {
        let answered = OnboardingFindingFfi(issue: .inspectionCompleted, endpoint: "wss://relay.example",
            context: .declaredRoute, purpose: .directoryQuery, outcome: .success,
            declaredCapability: .readAndWrite, actions: [], observedRevision: 3)
        let unreachable = onboardingFinding(issue: .unreachable, endpoint: "wss://example.com")
        #expect(AccountSetupPresentation.findingMessages([answered, unreachable]) == [
            AccountSetupPresentation.issue(.unreachable) + "\nwss://example.com"
        ])
    }

    @Test func relayFindingAddressesAreBoundedAndStripInvisibleFormatting() {
        let findings = [onboardingFinding(issue: .invalidRelay,
                                           endpoint: "\u{202e}wss://example.com\n" + String(repeating: "a", count: 1_000))]
        let messages = AccountSetupPresentation.findingMessages(findings)
        #expect(messages.count == 1)
        #expect(!messages[0].contains("\u{202e}"))
        #expect(messages[0].filter { $0 == "\n" }.count == 1)
        #expect(messages[0].count <= AccountSetupPresentation.issue(.invalidRelay).count + 202)
        #expect(messages[0].hasSuffix("…"))
    }

    private func snapshot(
        revision: UInt64 = 1,
        status: OnboardingStatusFfi = .needsInput,
        ready: Bool = false,
        cancellationPending: Bool = false
    ) -> OnboardingSnapshotFfi {
        OnboardingSnapshotFfi(
            accountIdHex: String(repeating: "a", count: 64), recoveryEpoch: nil, revision: revision, ready: ready,
            steps: [OnboardingStepStateFfi(
                step: .singleDevice, status: status, findings: [],
                actions: [.continueAnyway, .cancelOnboarding], checkedAt: nil
            )], proposal: nil,
            singleDeviceNotice: OnboardingSingleDeviceNoticeFfi(
                discovery: .noneFound, otherPackages: [], discoveryComplete: true, acknowledgedAt: nil
            ), cancellationPending: cancellationPending
        )
    }

    @Test func snapshotsIgnoreOlderRevisionsAndOtherAccounts() {
        let model = AccountSetupModel(snapshot: snapshot(revision: 5))
        model.apply(snapshot(revision: 4, ready: true))
        #expect(!model.snapshot.ready)
        var foreign = snapshot(revision: 6, ready: true)
        foreign.accountIdHex = String(repeating: "b", count: 64)
        model.apply(foreign)
        #expect(!model.snapshot.ready)
        model.apply(snapshot(revision: 7, ready: true))
        #expect(model.snapshot.ready)
        #expect(!model.canFinish)
    }

    @Test func optionalSkipIsDistinctFromSuccess() {
        let skipped = AccountSetupPresentation.checkState(snapshot(status: .skipped).steps[0])
        let passed = AccountSetupPresentation.checkState(snapshot(status: .passed).steps[0])
        #expect(skipped == .skipped)
        #expect(passed == .passed)
        #expect(skipped.symbol != passed.symbol)
        #expect(skipped.subtitle != passed.subtitle)
    }

    @Test func analyticsReadinessWaitsForCancellationToClear() {
        let model = AccountSetupModel(snapshot: snapshot())
        var observations = 0
        model.onProductReady = { observations += 1 }
        model.apply(snapshot(revision: 2, ready: true, cancellationPending: true))
        #expect(!model.isDurablyReady)
        #expect(observations == 0)
        model.apply(snapshot(revision: 3, ready: true))
        #expect(model.isDurablyReady)
        #expect(observations == 1)
        model.apply(snapshot(revision: 4, ready: true))
        #expect(observations == 1)
    }

    private func deviceNotice(
        _ discovery: OnboardingDeviceDiscoveryFfi, publishedAt: [UInt64] = []
    ) -> AccountSetupDeviceNoticePresentation {
        let packages = publishedAt.enumerated().map { index, publishedAt in
            OnboardingDevicePackageFfi(slotId: "slot-\(index)", keyPackageRefHex: nil, eventIdHex: hex("\(index)"),
                                       publishedAt: publishedAt, expiresAt: nil, usable: true, client: nil)
        }
        return AccountSetupDeviceNoticePresentation(
            OnboardingSingleDeviceNoticeFfi(discovery: discovery, otherPackages: packages,
                                            discoveryComplete: discovery == .noneFound, acknowledgedAt: nil),
            now: Date(timeIntervalSince1970: 2_000_000_000)
        )
    }

    @Test func deviceButtonDistinguishesCleanAndUncertainDiscovery() {
        #expect(deviceNotice(.noneFound).actionTitle == L10n.string("Continue"))
        #expect(deviceNotice(.unknown).actionTitle == L10n.string("Continue anyway"))
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [1]).actionTitle == L10n.string("Continue anyway"))
        #expect(AccountSetupDeviceNoticePresentation(nil).actionTitle == L10n.string("Continue anyway"))
    }

    @Test func eachCheckedOutcomeStatesItsFinding() {
        #expect(AccountSetupDeviceNoticePresentation(nil).finding == nil)
        #expect(deviceNotice(.noneFound).finding
            == L10n.string("We didn’t find messaging keys from another app or device."))
        #expect(deviceNotice(.unknown).finding
            == L10n.string("We couldn’t check whether this account uses another app or device for messaging."))
        #expect(deviceNotice(.otherInstallationPossible).finding
            == L10n.string("We found messaging keys this account published from another app or device."))
    }

    @Test func explanationDescribesASeparateInstallationOnlyWhenAnotherAppMayExist() {
        #expect(deviceNotice(.noneFound).explanation.isEmpty)
        let unchecked = [L10n.string(
            "If you use another app for messaging, this device will have its own separate chats, and chats in that app won’t appear here."
        )]
        #expect(deviceNotice(.unknown).explanation == unchecked)
        // A failed or pending check makes no claim about other apps either way.
        #expect(AccountSetupDeviceNoticePresentation(nil).explanation == unchecked)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [1]).explanation == [
            L10n.string("This device will have its own separate chats. Chats in the other app stay there and won’t appear here."),
            L10n.string("When someone starts a new chat with you, it may arrive in either app.")
        ])
    }

    @Test func otherAppsFindingNamesTheLatestPastPublication() {
        let older: UInt64 = 1_700_000_000, latest: UInt64 = 1_900_000_000, future: UInt64 = 2_100_000_000
        let undated = deviceNotice(.otherInstallationPossible).finding
        let latestOnly = deviceNotice(.otherInstallationPossible, publishedAt: [latest]).finding
        #expect(latestOnly != undated)
        #expect(latestOnly != deviceNotice(.otherInstallationPossible, publishedAt: [older]).finding)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [older, latest]).finding == latestOnly)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [latest, future]).finding == latestOnly)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [future]).finding == undated)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [.max]).finding == undated)
        #expect(deviceNotice(.otherInstallationPossible, publishedAt: [0]).finding == undated)
    }

    @Test func validatesRelayListsBeforeSubmitting() {
        #expect(AccountSetupInput.relays("wss://relay.example wss://relay.example") == ["wss://relay.example"])
        #expect(AccountSetupInput.relays("wss://127.0.0.1") == nil)
        #expect(AccountSetupInput.relays("https://relay.example") == nil)
        #expect(AccountSetupInput.relays("") == nil)
        #expect(AccountSetupInput.relays(String(repeating: "x", count: 16_385)) == nil)
    }

    @Test func editorSelectionLimitCountsSharedAddressesOnce() {
        let sixteen = (1...16).map { "wss://relay\($0).example" }
        #expect(!AccountSetupInput.exceedsSelectionLimit(reads: sixteen, writes: sixteen))
        #expect(AccountSetupInput.exceedsSelectionLimit(reads: sixteen, writes: ["wss://relay17.example"]))
    }

    @Test func proposalValidationRejectsTheWholeListInsteadOfHidingUnsafeEntries() {
        #expect(AccountSetupInput.proposalRelays(["wss://RELAY.example/"]) == ["wss://relay.example/"])
        for unsafe in ["ws://relay.example", "wss://user@relay.example", "wss://127.0.0.1",
                       "wss://relay.example/\u{202E}host", "wss://relay.example/\n"] {
            #expect(AccountSetupInput.proposalRelays(["wss://safe.example", unsafe]) == nil)
        }
    }

    @Test(arguments: [false, true]) func streamEndOnlyBlocksAnUnfinishedAccount(ready: Bool) async throws {
        let initial = snapshot()
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.isConnected && !model.isBusy }
        client.emit(snapshot(revision: 2, status: ready ? .passed : .needsInput, ready: ready))
        client.continuation.finish()
        await model.drain()
        #expect(model.canFinish == ready)
        #expect((model.errorMessage == nil) == ready)
        #expect(model.hasConnectionFailure == !ready)
        model.suspend()
        #expect(!model.hasConnectionFailure)
    }

    @Test func suspendingAfterAnActionFailureDoesNotReportAConnectionFailure() async throws {
        let initial = snapshot()
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(SetupTestClient(initial: initial))
        try await settle { model.isConnected && !model.isBusy }
        await model.send(.approve(0))?.value
        #expect(model.errorMessage != nil)
        #expect(!model.hasConnectionFailure)
        model.suspend()
        #expect(!model.isConnected)
        #expect(model.errorMessage != nil)
        #expect(!model.hasConnectionFailure)

        await model.connect(SetupTestClient(initial: initial))
        try await settle { model.isConnected && !model.isBusy }
        #expect(model.isConnected)
        #expect(model.errorMessage == nil)
        #expect(!model.hasConnectionFailure)
        model.suspend()
        await model.drain()
    }

    @Test(arguments: [UInt64(4), 5]) func automaticSkipStopsOnUnchangedOrOlderResults(revision: UInt64) async throws {
        var initial = snapshot(revision: 5)
        initial.steps[0].step = .follows
        initial.steps[0].actions = [.continueWithout]
        var unchanged = initial
        unchanged.revision = revision
        let client = SetupTestClient(initial: initial, skipResult: unchanged)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.errorMessage != nil }
        #expect(model.errorMessage != nil)
        #expect(await client.skipCount == 1)
        #expect(!model.isBusy)
        model.suspend()
        await model.drain()
    }

    @Test func missingFollowsAreSkippedWithoutPublishing() async throws {
        var initial = snapshot()
        initial.steps[0].step = .follows
        initial.steps[0].actions = [.continueWithout, .editFollows]
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.snapshot.steps[0].status == .skipped }
        #expect(model.snapshot.steps[0].status == .skipped)
        #expect(await client.skipCount == 1)
        #expect(await client.approvalCount == 0)
        model.suspend()
        await model.drain()
    }

    @Test func onlyDeviceGroupBuildsAcknowledgeTheSingleDeviceStepThemselves() {
        var value = snapshot()
        value.steps[0].step = .singleDevice
        value.steps[0].status = .needsInput
        value.steps[0].actions = [.continueAnyway]
        #expect(AccountSetupPolicy.automaticAction(value) == nil)
        guard case .acknowledge(let revision, _) = AccountSetupPolicy.automaticAction(
            value, acknowledgesSingleDevice: true
        ) else {
            Issue.record("expected an acknowledgement")
            return
        }
        // Bound to the snapshot MDK offered it in.
        #expect(revision == value.revision)
        value.steps[0].actions = [.retry]
        #expect(AccountSetupPolicy.automaticAction(value, acknowledgesSingleDevice: true) == nil)
    }

    @Test func deviceGroupBuildsHideTheSingleDeviceRowUnlessItNeedsTheUser() {
        var steps = snapshot().steps
        steps[0].step = .singleDevice
        let shown = { (acknowledges: Bool, review: OnboardingStepFfi?) in
            AccountSetupPresentation.visibleSteps(steps, acknowledgesSingleDevice: acknowledges, reviewStep: review)
                .contains { $0.step == .singleDevice }
        }
        #expect(shown(false, nil))
        #expect(!shown(true, nil))
        // An acknowledgement that failed leaves the step to the user.
        #expect(shown(true, .singleDevice))
    }

    @Test func profileIsNeverAutomaticallySkippedOrPublished() {
        var value = snapshot()
        value.steps[0].step = .profile
        value.steps[0].actions = [.continueWithout, .editProfile]
        #expect(AccountSetupPolicy.automaticAction(value) == nil)
    }

    @Test(arguments: [OnboardingStepFfi.relays, .inboxRelays], [false, true])
    func anotherRelayLookupPreservesTheReturnedRecoveryChoices(
        step: OnboardingStepFfi, lookupFailed: Bool
    ) async throws {
        var initial = snapshot()
        initial.steps[0].step = step
        initial.steps[0].actions = [.editDiscoveryRelays, .useRecommendedRelays]
        var result = initial
        result.revision += 1
        result.steps[0].status = lookupFailed ? .retryableFailure : .needsInput
        result.steps[0].findings = [onboardingFinding(
            issue: lookupFailed ? .unreachable : .missing, endpoint: nil
        )]
        result.steps[0].actions = [.retry, .editDiscoveryRelays]
        if !lookupFailed { result.steps[0].actions.append(.useRecommendedRelays) }
        let client = SetupTestClient(initial: initial, discoveryResult: result)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.isConnected && !model.isBusy }

        let lookup = model.send(.discovery(["wss://another.example"]))
        #expect(lookup != nil)
        await lookup?.value

        #expect(model.currentStep?.step == step)
        #expect(model.currentStep?.status == result.steps[0].status)
        #expect(model.offeredActions.contains(.useRecommendedRelays) == !lookupFailed)
        #expect(model.offeredActions.contains(.editDiscoveryRelays))
        #expect(!model.isBusy)
        #expect(await client.defaultPublicationCount == 0)
        if !lookupFailed {
            let publication = model.send(.useDefaults(step))
            #expect(publication != nil)
            await publication?.value
            #expect(await client.defaultPublicationCount == 1)
            #expect(model.snapshot.steps[0].status == .passed)
        }
        model.suspend()
        await model.drain()
    }

    @Test func obsoleteUnapprovedFollowProposalIsDiscardedButApprovedWorkIsKept() {
        var value = proposalSnapshot(step: .follows)
        value.steps[0].actions = [.approveRepair, .cancelRepair]
        if case .cancelRepair = AccountSetupPolicy.automaticAction(value) {} else {
            Issue.record("Unapproved follow proposal should be discarded")
        }
        value.steps[0].actions = [.retry]
        #expect(AccountSetupPolicy.automaticAction(value) == nil)
    }

    @Test func importOptionsDiscoverOnRuntimeRelays() {
        let options = AccountSetupOptions.importOptions(runtimeRelays: AppContainerConfig.seedRelays)
        #expect(options.discoveryRelays == AppContainerConfig.seedRelays)
        #expect(options.inboxRelays == AppContainerConfig.seedRelays)
        #expect(options.defaultRelays == AppContainerConfig.accountRelays(runtimeRelays: AppContainerConfig.seedRelays))
        let local = ["ws://127.0.0.1:7777"]
        #expect(AccountSetupOptions.importOptions(runtimeRelays: local)
            == OnboardingOptionsFfi(defaultRelays: local, discoveryRelays: local, inboxRelays: local))
    }

    @Test(arguments: [OnboardingStepFfi.relays, .inboxRelays])
    func missingRelaysRequireConsent(_ step: OnboardingStepFfi) {
        var value = snapshot()
        value.steps[0].step = step
        value.steps[0].findings = [onboardingFinding(issue: .missing, endpoint: nil)]
        value.steps[0].actions = [.useRecommendedRelays]
        #expect(AccountSetupPolicy.automaticAction(value) == nil)
    }

    @Test func explicitSaveApprovesOnlyTheReturnedProposalRevision() async throws {
        let proposed = proposalSnapshot(step: .profile)
        var approvedRevision: UInt64?
        _ = try await AccountSetupPublication.publish(step: .profile, propose: { proposed }, approve: { revision, _ in
            approvedRevision = revision
            return proposed
        })
        #expect(approvedRevision == proposed.revision)
    }

    /// Use Default Relays approves in one tap, unless MDK built the proposal on
    /// an inconclusive check: then the user reviews it and confirms the risk.
    @Test(arguments: [false, true])
    func defaultRelaysStopAtReviewAfterAnInconclusiveCheck(inconclusive: Bool) async throws {
        var proposed = proposalSnapshot(step: .relays)
        proposed.proposal?.inconclusive = inconclusive
        var approved = false
        let result = try await AccountSetupPublication.publish(step: .relays, propose: { proposed }, approve: { _, _ in
            approved = true
            return proposed
        })
        #expect(approved == !inconclusive)
        #expect(result.proposal?.inconclusive == inconclusive)
    }

    @Test(arguments: [OnboardingStepFfi.relays, .inboxRelays])
    func relayEditorRequiresApproval(_ step: OnboardingStepFfi) async throws {
        var initial = snapshot()
        initial.steps[0].step = step
        initial.steps[0].actions = [.editRelays, .retry]
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.isConnected && !model.isBusy }
        #expect(!model.offeredActions.contains(.useRecommendedRelays))
        #expect(await client.approvalCount == 0)

        let reads = ["wss://read.example"]
        let writes = step == .relays ? ["wss://write.example"] : []
        let operation = model.send(.editRelays(step, reads: reads, writes: writes))
        #expect(operation != nil)
        await operation?.value

        #expect(model.snapshot.proposal?.readRelays == reads)
        #expect(model.snapshot.proposal?.writeRelays == writes)
        #expect(model.offeredActions.contains(.approveRepair))
        #expect(AccountSetupPolicy.automaticAction(model.snapshot) == nil)
        #expect(await client.approvalCount == 0)
        #expect(await client.defaultPublicationCount == 0)
        model.suspend()
        await model.drain()
    }

    @Test(arguments: [OnboardingStepFfi.relays, .inboxRelays])
    func suggestedRelayFixOnlyPreviewsAndManualReviewIsNeverApproved(_ step: OnboardingStepFfi) async throws {
        var initial = snapshot()
        initial.steps[0].step = step
        initial.steps[0].actions = [.retry, .editDiscoveryRelays, .editRelays]
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.isConnected && !model.isBusy }
        // Connecting never requests a preview on the user's behalf.
        #expect(await client.relayRepairPreviews.isEmpty)

        await model.send(.suggestRelayRepair(step))?.value

        #expect(await client.relayRepairPreviews == [step])
        #expect(model.snapshot.proposal?.relayRepair?.mode == .manualReview)
        let presentation = AccountSetupRelayStepPresentation(
            step: step, actions: model.snapshot.steps[0].actions, proposal: model.snapshot.proposal
        )
        #expect(presentation.status == .manualReview)
        #expect(presentation.primaryAction?.action == .edit)
        #expect(!presentation.isValidProposal)
        #expect(AccountSetupPolicy.automaticAction(model.snapshot) == nil)
        #expect(await client.approvalCount == 0)
        #expect(await client.defaultPublicationCount == 0)
        model.suspend()
        await model.drain()
    }

    @Test func recoveredPublicationUsesTheEpochOfTheDisplayedProposal() async throws {
        var proposed = proposalSnapshot(step: .profile)
        proposed.recoveryEpoch = "recovered-epoch"
        var approved: (UInt64, String?)?
        _ = try await AccountSetupPublication.publish(step: .profile, propose: { proposed }, approve: { revision, epoch in
            approved = (revision, epoch)
            return proposed
        })
        #expect(approved?.0 == proposed.revision)
        #expect(approved?.1 == proposed.recoveryEpoch)
        let model = AccountSetupModel(snapshot: proposed)
        var stale = proposed
        stale.recoveryEpoch = "older-epoch"
        stale.revision += 100
        model.apply(stale)
        #expect(model.snapshot == proposed)
    }

    @Test func approvedProfileRetryFreezesThePreviouslySavedDraft() {
        var value = proposalSnapshot(step: .profile)
        let model = AccountSetupModel(snapshot: value)
        #expect(!model.isResumingProfilePublication)
        value.steps[0].actions = [.retry]
        model.apply(value)
        #expect(model.isResumingProfilePublication)
    }

    @Test func mismatchedProposalIsNeverApproved() async throws {
        let proposed = proposalSnapshot(step: .relays)
        var approved = false
        await #expect(throws: MarmotKitError.self) {
            _ = try await AccountSetupPublication.publish(step: .profile, propose: { proposed }, approve: { _, _ in
                approved = true
                return proposed
            })
        }
        #expect(!approved)
    }

    @Test func interruptedSaveDoesNotApproveAnUnpublishedProposal() async throws {
        let proposed = proposalSnapshot(step: .profile)
        var approved = false
        let task = Task {
            try await AccountSetupPublication.publish(step: .profile, propose: {
                withUnsafeCurrentTask { $0?.cancel() }
                return proposed
            }, approve: { _, _ in
                approved = true
                return proposed
            })
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!approved)
    }

    @Test(arguments: [false, true]) func profileSheetOnlyClosesAfterSuccessfulSave(fails: Bool) async throws {
        var initial = snapshot()
        initial.steps[0].step = .profile
        let client = SetupTestClient(initial: initial, profileSaveFails: fails)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { model.isConnected && !model.isBusy }
        let profile = UserProfileMetadataFfi(name: "Alex", displayName: "Alex", about: nil, picture: nil, nip05: nil, lud16: nil)
        let saved = await model.saveProfile(profile, avatar: nil)
        #expect(saved == !fails)
        model.suspend()
        await model.drain()
    }

    private func proposalSnapshot(step: OnboardingStepFfi) -> OnboardingSnapshotFfi {
        var value = snapshot(revision: 8)
        value.steps[0].step = step
        value.steps[0].actions = [.approveRepair, .cancelRepair]
        value.proposal = OnboardingRepairProposalFfi(step: step, revision: 8, previousEventId: nil,
                                                   readRelays: [], writeRelays: [], profile: nil, follows: nil, relayRepair: nil)
        return value
    }

    @Test func connectionRunsChecksButNeverAcknowledgesNoticeAutomatically() async throws {
        let initial = snapshot()
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { await client.runCount == 1 && !model.isBusy }
        #expect(await client.runCount == 1)
        #expect(await client.acknowledgments.isEmpty)
        #expect(!model.snapshot.ready)
        model.send(.acknowledge(1))
        try await settle { model.snapshot.ready }
        #expect(await client.acknowledgments == [1])
        #expect(model.snapshot.ready)
        model.suspend()
        await model.drain()
    }

    @Test func reconnectReplacesSubscriptionAndResumesPersistedSnapshot() async throws {
        let old = SetupTestClient(initial: snapshot())
        let fresh = SetupTestClient(initial: snapshot(revision: 9, status: .passed, ready: true))
        let model = AccountSetupModel(snapshot: snapshot())
        await model.connect(old)
        try await settle { model.isConnected && !model.isBusy }
        model.suspend()
        await model.drain()
        await model.connect(fresh)
        try await settle { model.snapshot.revision == 9 }
        #expect(model.snapshot.ready)
        old.emit(snapshot(revision: 10, ready: false))
        await Task.yield()
        #expect(model.snapshot.ready)
        model.suspend()
        await model.drain()
    }

    /// MDK ends the updates before the cancellation returns. That end is not a
    /// lost connection.
    @Test func interruptedCancellationResumesCancellationRatherThanChecks() async throws {
        let initial = snapshot(cancellationPending: true)
        let gate = TestLatch()
        defer { gate.signal() }
        let client = SetupTestClient(initial: initial, cancelGate: gate)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await client.updatesEnded.wait()
        for _ in 0..<10 { await Task.yield() }
        gate.signal()
        await model.drain()
        #expect(model.cancelled)
        #expect(model.errorMessage == nil)
        #expect(!model.hasConnectionFailure)
        #expect(await client.runCount == 0)
        #expect(await client.cancelCount == 1)
        model.suspend()
        await model.drain()
    }

    @Test func suspensionWaitsForWorkAlreadyBeingDrainedByReconnect() async throws {
        let gate = TestLatch()
        defer { gate.signal() }
        let old = SetupTestClient(initial: snapshot(), runGate: gate)
        let fresh = SetupTestClient(initial: snapshot())
        let model = AccountSetupModel(snapshot: snapshot())
        await model.connect(old)
        try await settle { await old.runCount == 1 }
        var reconnectStarted = false
        let reconnect = Task {
            reconnectStarted = true
            await model.connect(fresh)
        }
        try await settle { reconnectStarted }
        var suspensionDrained = false
        let suspension = Task {
            model.suspend()
            await model.drain()
            suspensionDrained = true
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(!suspensionDrained)
        gate.signal()
        await reconnect.value
        await suspension.value
        #expect(suspensionDrained)
        #expect(!model.isConnected)
        #expect(await fresh.runCount == 0)
    }

    @Test func staleApprovalDoesNotAdvanceOrRepeatPublication() async throws {
        let initial = snapshot()
        let client = SetupTestClient(initial: initial)
        let model = AccountSetupModel(snapshot: initial)
        await model.connect(client)
        try await settle { await client.runCount == 1 && !model.isBusy }
        model.send(.approve(0))
        model.send(.approve(0))
        try await settle { model.errorMessage != nil && !model.isBusy }
        #expect(await client.approvalCount == 1)
        #expect(model.failure == .settingsChanged)
        #expect(!model.snapshot.ready)
        #expect(model.snapshot.revision == 1)
        if let retry = model.send(.retry(.singleDevice)) { await retry.value }
        #expect(model.failure == nil)
        #expect(model.errorMessage == nil)
        #expect(await client.approvalCount == 1)
        model.suspend()
        await model.drain()
    }

    private func settle(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ predicate: () async -> Bool
    ) async throws {
        try await eventually(sourceLocation: sourceLocation, predicate)
    }
}

/// Runs off the MainActor so the real runtime's hops do not queue behind the
/// rest of the in-process parallel suite on a starved CI runner.
@Suite(.marmotRuntimeConcurrencyLimit)
struct AccountSetupRuntimeTests {
    // This bound only turns an uncancellable wait into a failure instead of a
    // stalled job. Starved CI runners have taken 357s for a single real-runtime
    // test, so keep it well above that. It sits around the awaited
    // cancellation rather than in a `.timeLimit` trait, which would also count
    // the time this suite spends queued at the runtime gate.
    private static let cancellationBudget = Duration.seconds(600)

    @Test func whatMDKSavesDuringSetupReachesTheSubscriber() async throws {
        try await withTestClient { client in
            let initial = try await Self.beginSetup(client)
            let setup = MarmotAccountSetupClient(client: client, accountID: initial.accountIdHex)
            let subscription = try await setup.subscribe()
            #expect(subscription.snapshot.revision == initial.revision)

            let run = Task { _ = try? await setup.perform(.run) }
            let update = try #require(try await subscription.next())
            #expect(update.revision > initial.revision)

            _ = try await setup.perform(.cancel)
            await run.value
        }
    }

    private static func beginSetup(_ client: MarmotClient) async throws -> OnboardingSnapshotFfi {
        try await client.startRuntime()
        return try await client.marmot.beginOnboarding(
            nsec: TestKeys.randomNsec(),
            options: OnboardingOptionsFfi(defaultRelays: ["wss://relay.invalid.test"], discoveryRelays: ["wss://relay.invalid.test"])
        )
    }

    @Test func realSnapshotSubscriptionCancelsWhileMDKIsQuiet() async throws {
        try await withTestClient { client in
            let initial = try await Self.beginSetup(client)
            let subscription = try await MarmotAccountSetupClient(client: client, accountID: initial.accountIdHex).subscribe()
            let waiting = Task { try await subscription.next() }
            await Task.yield()
            waiting.cancel()
            let settled = TestLatch()
            Task {
                _ = try? await waiting.value
                settled.signal()
            }
            try await settled.wait(timeout: Self.cancellationBudget)
            await #expect(throws: CancellationError.self) { _ = try await waiting.value }
            // Cancellation must finish without closing the live runtime or emitting another snapshot.
            #expect(try await client.onboardingSnapshot(accountID: initial.accountIdHex)?.revision == initial.revision)
        }
    }
}

/// A finding without relay-diagnostic provenance, as MDK reports outside relay checks.
func onboardingFinding(issue: OnboardingIssueFfi, endpoint: String?) -> OnboardingFindingFfi {
    OnboardingFindingFfi(issue: issue, endpoint: endpoint, context: .unknown, purpose: .unknown,
                         outcome: .unknown, declaredCapability: .none, actions: [], observedRevision: nil)
}

private actor SetupTestClient: AccountSetupClient {
    let initial: OnboardingSnapshotFfi
    let stream: AsyncStream<OnboardingSnapshotFfi>
    nonisolated let continuation: AsyncStream<OnboardingSnapshotFfi>.Continuation
    var runCount = 0
    var cancelCount = 0
    var approvalCount = 0
    var skipCount = 0
    var defaultPublicationCount = 0
    var relayRepairPreviews: [OnboardingStepFfi] = []
    let profileSaveFails: Bool
    let discoveryResult: OnboardingSnapshotFfi?
    let skipResult: OnboardingSnapshotFfi?
    var acknowledgments: [UInt64] = []
    let runGate: TestLatch?
    let cancelGate: TestLatch?
    let updatesEnded = TestLatch()

    init(
        initial: OnboardingSnapshotFfi, runGate: TestLatch? = nil, cancelGate: TestLatch? = nil,
        profileSaveFails: Bool = false, discoveryResult: OnboardingSnapshotFfi? = nil,
        skipResult: OnboardingSnapshotFfi? = nil
    ) {
        self.initial = initial
        self.profileSaveFails = profileSaveFails
        self.discoveryResult = discoveryResult
        self.skipResult = skipResult
        self.runGate = runGate
        self.cancelGate = cancelGate
        (stream, continuation) = AsyncStream.makeStream(of: OnboardingSnapshotFfi.self)
    }

    nonisolated func emit(_ value: OnboardingSnapshotFfi) { continuation.yield(value) }

    func subscribe() async throws -> AccountSetupSubscription {
        AccountSetupSubscription(snapshot: initial, next: { [stream, updatesEnded] in
            for await update in stream { return update }
            updatesEnded.signal()
            return nil
        })
    }

    func perform(_ command: AccountSetupCommand) async throws -> OnboardingSnapshotFfi? {
        switch command {
        case .run:
            runCount += 1
            // The test opens the gate itself on every exit, so a timeout can only
            // come from a runner stall, which must not release the run early.
            try await runGate?.wait(timeout: .seconds(600))
        case .discovery: return discoveryResult ?? initial
        case .suggestRelayRepair(let step):
            relayRepairPreviews.append(step)
            var value = initial
            value.revision += 1
            value.steps[0].actions = [.editRelays, .cancelRepair]
            let current = OnboardingRelayTagFfi(fields: ["r", "wss://current.example"], endpoint: "wss://current.example",
                                                role: .unmarked)
            value.proposal = OnboardingRepairProposalFfi(
                step: step, revision: value.revision, previousEventId: "event", readRelays: [], writeRelays: [],
                profile: nil, follows: nil, relayRepair: OnboardingRelayRepairFfi(
                    mode: .manualReview, originalEventId: "event", originalContent: "", proposedContent: "",
                    beforeTags: [current], afterTags: [current], changes: []
                )
            )
            return value
        case .editRelays(let step, let reads, let writes):
            var value = initial
            value.revision += 1
            value.steps[0].actions = [.approveRepair, .cancelRepair]
            value.proposal = OnboardingRepairProposalFfi(
                step: step, revision: value.revision, previousEventId: nil,
                readRelays: reads, writeRelays: writes, profile: nil, follows: nil, relayRepair: nil
            )
            return value
        case .useDefaults:
            defaultPublicationCount += 1
            var value = discoveryResult ?? initial
            value.revision += 1
            value.steps[0].status = .passed
            return value
        case .skip(let step):
            skipCount += 1
            if let skipResult { return skipResult }
            var value = initial
            value.revision += 1
            if let index = value.steps.firstIndex(where: { $0.step == step }) {
                value.steps[index].status = .skipped
            }
            return value
        case .saveProfile:
            var value = initial
            value.revision += 1
            value.steps[0].status = profileSaveFails ? .retryableFailure : .passed
            return value
        case .cancel:
            cancelCount += 1
            continuation.finish()
            try await cancelGate?.wait()
            return nil
        case .approve:
            approvalCount += 1
            throw MarmotKitError.OnboardingActionUnavailable
        case .acknowledge(let revision, _):
            acknowledgments.append(revision)
            var ready = initial
            ready.revision += 1
            ready.ready = true
            return ready
        default: break
        }
        return initial
    }
}
