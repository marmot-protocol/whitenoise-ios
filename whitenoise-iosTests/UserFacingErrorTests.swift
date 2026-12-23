import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct UserFacingErrorTests {
    private struct RuntimeError: LocalizedError {
        let errorDescription: String?
    }

    @Test(arguments: [403, 404, 503])
    func httpStatusFailuresPreserveLocalizedServerErrorPresentation(status: Int) {
        let presentation = UserFacingError.present(
            title: "Couldn’t add photo", error: PinnedHTTPSFetcher.FetchError.httpStatus(status)
        )
        #expect(presentation.message == URLError(.badServerResponse).localizedDescription)
    }

    @Test func unavailableFollowListExplainsRecoveryInsteadOfGenericFallback() {
        let error = MarmotKitError.FollowListUnavailable
        let expected = L10n.string("Your follow list is unavailable from relays. Check your connection and relay settings, then try again. No follows were changed.")
        #expect(UserFacingError.message(for: error, fallbackMessage: "Please try again.") == expected)
        #expect(UserFacingError.sanitizedDiagnostic(for: error) == expected)
    }

    @Test func mediaFailuresUseTypedCopyInsteadOfRemoteDetails() {
        let detail = "Peer supplied diagnostic location"
        let cases: [(MarmotKitError, String)] = [
            (.MediaAttachmentRejected(kind: .unsupportedFormat, details: detail), "Unsupported attachment"),
            (.MediaUnfetchable(details: detail), "No safe download location is available for this attachment."),
            (.MediaDownloadFailed(details: detail), "Attachment download failed. Please try again."),
        ]
        for (error, expected) in cases {
            #expect(UserFacingError.message(for: error) == expected)
            #expect(UserFacingError.sanitizedDiagnostic(for: error) == detail)
        }
    }

    @Test func newMarmotKitRefusalsUseTypedCopy() {
        let cases: [(MarmotKitError, String)] = [
            (.MissingKeyPackage(account: "peer", reason: .obsoleteOnly),
             "This person's app is out of date. Ask them to update it and open it, then try again."),
            (.DirectoryLookupIncomplete(account: "peer"),
             "Couldn't finish looking this person up on relays. Check your connection and try again."),
            (.GroupCatchingUp(groupIdHex: "group"),
             "This chat may be out of date on this device. Wait for it to sync, then try again."),
            (.GroupCommitUndelivered(groupIdHex: "group"),
             "The group's last change hasn't reached all of its relays yet. Try again in a moment."),
            (.InvalidEditTarget, "This message can't be edited."),
            (.FollowListTooLarge, "Your follow list is too large to change here. No follows were changed."),
            (.RelayWarningNotDismissible,
             "This relay warning is critical and can’t be dismissed until it’s fixed."),
            (.StaleRelayRepairProposal,
             "Your relay settings changed before this fix could be applied. Review the updated suggestion and try again."),
        ]
        for (error, expected) in cases {
            #expect(UserFacingError.message(for: error) == expected)
        }
    }

    @Test func marmotKit015RefusalsExplainThemselvesWithoutRawDetails() {
        let detail = "peer supplied detail"
        let fallback = UserFacingError.message(for: MarmotKitError.Runtime(details: ""))
        let errors: [MarmotKitError] = [
            .EventTooLarge(artifact: .applicationMessage, sizeClass: .over4Mib),
            .MediaReferenceStaleEpoch(sourceEpoch: 3, currentEpoch: 4),
            .MediaReferenceEpochUnsettled(sourceEpoch: 3),
            .GroupRecoveryUnsettled(groupIdHex: "group"),
            .GroupRecoverySourceMismatch(groupIdHex: "group"),
            .AccountUnlinked(accountRef: "account"),
            .InvalidEmojiSet(details: detail),
            .EmojiSetNotFound,
            .EmojiSetNetwork(details: detail),
            .EmojiSetChanged(currentEventIdHex: "event"),
            .EmojiSetLimit(details: detail),
            .EmojiImageTooLarge(details: detail),
            .EmojiImageUnsupported(details: detail),
            .EmojiSetInstallCancelled,
        ]
        let messages = errors.map { UserFacingError.message(for: $0) }
        for message in messages {
            #expect(message != fallback)
            #expect(!message.contains(detail))
        }
        #expect(Set(messages).count == messages.count)
    }

    @Test func oversizedEventsNameWhatTheRelaysRefused() {
        let artifacts: [OversizedArtifactFfi] = [.applicationMessage, .welcome, .commit, .other]
        let messages = artifacts.map {
            UserFacingError.message(for: MarmotKitError.EventTooLarge(artifact: $0, sizeClass: .from1To2Mib))
        }
        #expect(Set(messages).count == artifacts.count)
    }

    @Test func fullStorageAsksForSpaceAndKeepsTheRuntimeDetailAsDiagnostic() {
        let error = MarmotKitError.StorageFull(details: "disk reserve exceeded")
        #expect(UserFacingError.message(for: error) == "This device is out of storage. Free up some space and try again.")
        #expect(UserFacingError.sanitizedDiagnostic(for: error) == "Disk reserve exceeded")
    }

    @Test func typedDuplicateIdentityUsesActionableCopy() {
        let error = MarmotKitError.DuplicateIdentity(account: "existing-account")

        let presentation = UserFacingError.present(title: "Import failed", error: error)

        #expect(presentation.title == "Import failed")
        #expect(presentation.message == "Identity already signed in on this device")
        #expect(!presentation.message.contains("MarmotKit"))
    }

    @Test func legacyDuplicateIdentityDiagnosticUsesActionableCopy() {
        let error = RuntimeError(errorDescription: "MarmotKit.MarmotKitError.Runtime(details: \"account id is already in use: abc\")")

        let presentation = UserFacingError.present(title: "Import failed", error: error)

        #expect(presentation.message == "Identity already signed in on this device")
        #expect(presentation.diagnostic.contains("account id is already in use"))
    }

    @Test func diagnosticsRedactSecretShapedInput() {
        let secret = "nsec1" + String(repeating: "q", count: 58)
        let error = RuntimeError(errorDescription: "runtime rejected \(secret)")

        let diagnostic = UserFacingError.sanitizedDiagnostic(for: error)

        #expect(diagnostic == "Runtime rejected nsec1…")
    }

    @Test func accountSetupErrorsUseActionableCopy() {
        let recovery = UserFacingError.present(
            title: "Import failed",
            error: MarmotKitError.AccountSetupRecoveryRequired
        )
        let retry = UserFacingError.present(
            title: "Import failed",
            error: MarmotKitError.AccountSetupRetryRequired
        )

        #expect(recovery.message == "Incomplete identity setup needs approval to recover.")
        #expect(retry.message == "Identity setup can be resumed. Try importing again.")
    }

    @Test(arguments: [
        ("network timed out", "Network timed out"),
        ("  recipient KeyPackage incompatible", "Recipient KeyPackage incompatible"),
        ("“relay” returned HTTP 503", "“Relay” returned HTTP 503"),
        ("échec du relais", "Échec du relais"),
        ("HTTP 503", "HTTP 503"),
        ("503", "503")
    ])
    func ordinaryFailuresKeepTheOperationTitleAndReadableMessage(_ input: String, _ expected: String) {
        let error = RuntimeError(errorDescription: input)

        let toast = UserFacingError.toast(title: "send failed", error: error)

        #expect(toast.title == "Send failed")
        #expect(toast.message == expected)
        #expect(toast.diagnostic == nil)
    }

    @Test(arguments: [
        MarmotKitError.Runtime(details: "Recipient needs to regenerate their KeyPackage."),
        .Publish(details: "Recipient needs to regenerate their KeyPackage."),
        .AccountCatchUp(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidChatPin(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidMessageDraft(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidMediaReference(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidHex(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidIdentity(details: "Recipient needs to regenerate their KeyPackage."),
        .InvalidKeyPackageEvent(details: "Recipient needs to regenerate their KeyPackage."),
        .StorageBusy(details: "Recipient needs to regenerate their KeyPackage."),
        .StorageClosed(details: "Recipient needs to regenerate their KeyPackage."),
        .SecretNotFound(details: "Recipient needs to regenerate their KeyPackage."),
        .KeystoreUnavailable(details: "Recipient needs to regenerate their KeyPackage."),
        .EncryptionFailed(details: "Recipient needs to regenerate their KeyPackage."),
        .Io(details: "Recipient needs to regenerate their KeyPackage.")
    ])
    func marmotDetailsAreDisplayedWithoutTheGeneratedWrapper(_ error: MarmotKitError) {
        let expected = "Recipient needs to regenerate their KeyPackage."
        let toast = UserFacingError.toast(title: "Couldn't create chat", error: error)
        #expect(toast.title == "Couldn't create chat")
        #expect(toast.message == expected)
        #expect(toast.diagnostic == nil)
        #expect(UserFacingError.message(for: error) == expected)
        #expect(UserFacingError.sanitizedDiagnostic(for: error) == expected)
    }

    @Test func detailsPreserveQuotesAndNewlinesAndRedactSecrets() {
        let secret = "nsec1" + String(repeating: "q", count: 58)
        let hex = String(repeating: "a", count: 64)
        let error = MarmotKitError.Runtime(details: "Could not use \"key\".\nRejected \(secret) and \(hex)")
        let expected = "Could not use \"key\".\nRejected nsec1… and …"
        #expect(UserFacingError.message(for: error) == expected)
        #expect(UserFacingError.sanitizedDiagnostic(for: error) == expected)
        #expect(UserFacingError.message(for: MarmotKitError.Runtime(details: String(repeating: "x", count: 5_000))).count == 4_000)
    }

    @Test func emptyAndUnmappedErrorsHaveReadableFallbacks() {
        for error in [MarmotKitError.Runtime(details: " \n"), .UnknownGroup(groupIdHex: "private-id")] {
            #expect(UserFacingError.message(for: error) == "Please try again.")
            #expect(!UserFacingError.sanitizedDiagnostic(for: error).contains("MarmotKit"))
            #expect(UserFacingError.toast(title: "Operation failed", error: error).diagnostic == nil)
        }
    }

    @Test func contextualFallbackAndRelayWrappedErrorsUseSharedFormatting() {
        let error = MarmotKitError.Runtime(details: "Relay unavailable")
        let wrapped = RelaySettingsSaveFailure(underlyingError: error, reloadedLists: nil)
        #expect(UserFacingError.message(for: wrapped) == "Relay unavailable")
        #expect(UserFacingError.sanitizedDiagnostic(for: wrapped) == "Relay unavailable")
        let toast = UserFacingError.toast(title: "Import failed", error: error, fallbackMessage: "Try importing again.")
        #expect(toast.message == "Try importing again.")
        #expect(toast.diagnostic == "Relay unavailable")
    }

    @Test func fullGroupSendQueueExplainsWhenToResend() {
        let presentation = UserFacingError.present(
            title: "Send failed",
            error: MarmotKitError.GroupSendQueueFull(groupIdHex: "group-id")
        )

        #expect(presentation.message == "This chat is still catching up. Wait for it to finish, then resend your message.")
        #expect(!presentation.message.contains("group-id"))
    }

    @Test func unrecoverableGroupExplainsThatRetryCannotRepairIt() {
        let presentation = UserFacingError.present(
            title: "Send failed",
            error: MarmotKitError.GroupUnrecoverableRepairRequired(groupIdHex: "group-id")
        )

        #expect(presentation.message == "This conversation needs to be rejoined before you can send messages.")
        #expect(!presentation.message.contains("group-id"))
    }

    @Test func accountWorkerErrorsDistinguishSafeRetryFromUnknownCompletion() {
        let busy = UserFacingError.present(
            title: "Operation failed",
            error: MarmotKitError.AccountWorkerBusy
        )
        let timedOut = UserFacingError.present(
            title: "Operation failed",
            error: MarmotKitError.AccountWorkerResponseTimedOut
        )

        #expect(busy.message == "This account is still catching up. Try again in a moment.")
        #expect(timedOut.message.contains("may have completed"))
        #expect(timedOut.message.contains("before retrying"))
    }
}
