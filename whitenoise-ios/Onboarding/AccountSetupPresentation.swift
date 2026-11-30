import Foundation
import MarmotKit

nonisolated enum AccountSetupPresentation {
    static func findingMessages(_ findings: [OnboardingFindingFfi]) -> [String] {
        var seen: Set<String> = []
        return findings.compactMap { finding in
            // A relay that answered is not a problem, and MDK warns it doesn't prove write support.
            guard finding.issue != .inspectionCompleted else { return nil }
            var message = issue(finding.issue)
            if let endpoint = finding.endpoint {
                let scalars = endpoint.unicodeScalars.prefix(200).filter {
                    $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
                }
                let address = String(String.UnicodeScalarView(scalars))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !address.isEmpty { message += "\n" + address + (endpoint.unicodeScalars.count > 200 ? "…" : "") }
            }
            return seen.insert(message).inserted ? message : nil
        }
    }

    static func title(_ step: OnboardingStepFfi) -> String {
        switch step {
        case .profile: L10n.string("Your profile")
        case .follows: L10n.string("People you follow")
        case .relays: L10n.string("Your relays")
        case .inboxRelays: L10n.string("Message inbox")
        case .singleDevice: L10n.string("Chats on this device")
        case .keyPackage: L10n.string("Secure messaging")
        }
    }

    enum CheckState: Equatable {
        case pending, checking, passed, skipped
        case optionalReview, requiredFix, acknowledgment

        var subtitle: String {
            switch self {
            case .pending: L10n.string("Waiting")
            case .checking: L10n.string("Checking…")
            case .passed: L10n.string("Done")
            case .skipped: L10n.string("Skipped")
            case .optionalReview: L10n.string("Review or skip")
            case .requiredFix: L10n.string("Fix to continue")
            case .acknowledgment: L10n.string("Review to continue")
            }
        }

        var symbol: String {
            switch self {
            case .pending, .checking: "circle"
            case .passed: "checkmark.circle.fill"
            case .skipped: "minus.circle"
            case .optionalReview, .acknowledgment: "exclamationmark.triangle.fill"
            case .requiredFix: "xmark.circle.fill"
            }
        }

        var needsAttention: Bool {
            switch self {
            case .optionalReview, .requiredFix, .acknowledgment: true
            case .pending, .checking, .passed, .skipped: false
            }
        }
    }

    static func checkState(_ step: OnboardingStepStateFfi) -> CheckState {
        switch step.status {
        case .pending: return .pending
        case .checking: return .checking
        case .passed: return .passed
        case .skipped: return .skipped
        case .needsInput, .retryableFailure, .waitingForSigner:
            if step.step == .singleDevice, step.actions.contains(.continueAnyway) {
                return .acknowledgment
            }
            // Only describe skipping when the current snapshot offers an action the UI supports.
            if (step.step == .profile || step.step == .follows), step.actions.contains(.continueWithout) {
                return .optionalReview
            }
            return .requiredFix
        }
    }

    /// The checks the setup list shows. The app acknowledges
    /// "Chats on this device" itself and offer linking after setup, so the
    /// row stays hidden unless that step is left for the user to review.
    static func visibleSteps(
        _ steps: [OnboardingStepStateFfi],
        acknowledgesSingleDevice: Bool,
        reviewStep: OnboardingStepFfi?
    ) -> [OnboardingStepStateFfi] {
        guard acknowledgesSingleDevice else { return steps }
        return steps.filter { $0.step != .singleDevice || reviewStep == .singleDevice }
    }

    static func stepToReview(_ snapshot: OnboardingSnapshotFfi, isBusy: Bool, isConnected: Bool) -> OnboardingStepFfi? {
        guard isConnected, !isBusy, !snapshot.ready, !snapshot.cancellationPending,
              let step = snapshot.steps.first(where: { $0.status != .passed && $0.status != .skipped }),
              checkState(step).needsAttention else { return nil }
        return step.step
    }

    static func opensProfileAutomatically(
        _ snapshot: OnboardingSnapshotFfi, isBusy: Bool, isConnected: Bool, formShown: Bool
    ) -> Bool {
        guard !formShown, stepToReview(snapshot, isBusy: isBusy, isConnected: isConnected) == .profile,
              snapshot.steps.first(where: { $0.step == .profile })?.actions.contains(.editProfile) == true
        else { return false }
        return snapshot.proposal?.step != .profile
    }

    static func header(
        _ snapshot: OnboardingSnapshotFfi, reviewStep: OnboardingStepFfi?, errorMessage: String?,
        isOpeningChats: Bool, closeFailed: Bool, isCancelled: Bool = false
    ) -> (title: String, subtitle: String) {
        if let errorMessage {
            return (
                closeFailed ? L10n.string("Couldn’t close sign-in") : L10n.string("Couldn’t continue signing in"),
                errorMessage
            )
        }
        if isCancelled {
            return (L10n.string("Sign-in cancelled"), L10n.string("Close this screen and sign in again to continue. Your saved identity and completed changes are kept."))
        }
        if snapshot.cancellationPending {
            return (L10n.string("Closing sign-in"), L10n.string("Finishing cancellation. Your saved identity and completed changes will be kept."))
        }
        if isOpeningChats {
            return (L10n.string("You’re ready to chat"), L10n.string("Opening your chats…"))
        }
        if snapshot.ready && !snapshot.cancellationPending {
            return (L10n.string("You’re ready to chat"), L10n.string("Open Chats to start messaging."))
        }
        if reviewStep != nil {
            return (L10n.string("A little more to do"), L10n.string("Review the item below to continue."))
        }
        return (L10n.string("Getting ready to chat"), L10n.string("We’re checking your profile and connection."))
    }

    static func issue(_ issue: OnboardingIssueFfi) -> String {
        switch issue {
        case .missing: L10n.string("No published settings were found.")
        case .malformed: L10n.string("The published settings could not be read.")
        case .futureDated: L10n.string("The published settings have a future date. Check your device clock and retry.")
        case .invalidRelay: L10n.string("A relay address is invalid.")
        case .retiredRelay: L10n.string("A relay is no longer supported.")
        case .unsafeRelay: L10n.string("A relay address is not safe to connect to.")
        case .unreachable: L10n.string("A relay could not be reached.")
        case .timedOut: L10n.string("A relay did not respond in time. Your existing settings have not been replaced.")
        case .authenticationRequired: L10n.string("A relay requires authentication.")
        case .paymentRequired: L10n.string("A relay requires payment.")
        case .accessRestricted: L10n.string("A relay restricted access.")
        case .noUsableRoute: L10n.string("No usable relay route was found.")
        case .publicationFailed: L10n.string("Publishing did not finish. Retry to continue from the saved progress.")
        case .signerUnavailable: L10n.string("Your signer is unavailable.")
        case .signerRejected: L10n.string("Your signer declined the request.")
        case .recordChanged: L10n.string("The published settings changed. Check again before approving a repair.")
        case .interrupted: L10n.string("This check was interrupted. Your progress is saved.")
        case .tooManyRelays: L10n.string("The relay list is too large.")
        case .multiDeviceUnsupported: L10n.string("Conversations do not sync across devices yet.")
        case .otherInstallationPossible: L10n.string("Another installation may exist.")
        case .discoveryIncomplete: L10n.string("Some discovery sources could not be checked.")
        case .inspectionCompleted: L10n.string("A relay answered the check.")
        case .rateLimited: L10n.string("A relay rate-limited this check. Wait a moment and retry.")
        }
    }
}
