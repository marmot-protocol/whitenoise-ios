import Foundation
import MarmotKit

/// Separates the short, actionable error copy we show in the UI from the
/// diagnostic supplied by the runtime or an underlying framework.
struct UserFacingError: Equatable {
    let title: String
    let message: String
    let diagnostic: String

    static func toast(title: String, error: Error, fallbackMessage: String? = nil) -> Toast {
        let presentation = present(title: title, error: error, fallbackMessage: fallbackMessage)
        return Toast.error(
            presentation.title,
            message: presentation.message,
            diagnostic: presentation.diagnostic == presentation.message ? nil : presentation.diagnostic
        )
    }

    static func present(title: String, error: Error, fallbackMessage: String? = nil) -> UserFacingError {
        UserFacingError(
            title: capitalizingFirstLetter(title),
            message: message(for: error, fallbackMessage: fallbackMessage),
            diagnostic: sanitizedDiagnostic(for: error)
        )
    }

    nonisolated static func message(for error: Error, fallbackMessage: String? = nil) -> String {
        let error = underlyingError(error)
        let raw = rawMessage(for: error)
        if isDuplicateIdentity(error, diagnostic: raw ?? "") {
            return capitalizingFirstLetter(L10n.string("Identity already signed in on this device"))
        }
        if let marmotError = error as? MarmotKitError, case .FollowListUnavailable = marmotError {
            return L10n.string("Your follow list is unavailable from relays. Check your connection and relay settings, then try again. No follows were changed.")
        }
        if let marmotError = error as? MarmotKitError, case .FollowListTooLarge = marmotError {
            return L10n.string("Your follow list is too large to change here. No follows were changed.")
        }
        if let setupMessage = accountSetupMessage(for: error) { return capitalizingFirstLetter(setupMessage) }
        if let refusal = DeviceGroupRefusal(error: error) { return refusal.message }
        if let marmotError = error as? MarmotKitError, case .AccountUnlinked = marmotError {
            return L10n.string("Another of your devices unlinked this one. Sign out of this profile here, then sign in again to link this device anew.")
        }
        if let reportMessage = moderationReportMessage(for: error) { return reportMessage }
        if let sendMessage = sendMessage(for: error) { return capitalizingFirstLetter(sendMessage) }
        if let mediaMessage = mediaMessage(for: error) { return mediaMessage }
        if let stickerMessage = stickerMessage(for: error) { return stickerMessage }
        if let emojiSetMessage = emojiSetMessage(for: error) { return emojiSetMessage }
        if let refusal = error as? HostNetworkRoute.RouteError {
            return refusal == .unavailableWithThisProxy
                ? L10n.string("This isn’t available while White Noise uses a proxy with a login.")
                : L10n.string("This isn’t available until White Noise connects.")
        }
        if NetworkPolicyFailure.startupNeedsRestart(error) {
            return L10n.string("Close and reopen White Noise to use the saved setting.")
        }
        if let policyFailure = NetworkPolicyFailure(startupError: error) {
            return ProxySettingsPresentation.startupMessage(policyFailure)
        }
        if let fetchError = error as? PinnedHTTPSFetcher.FetchError, case .httpStatus = fetchError {
            return URLError(.badServerResponse).localizedDescription
        }
        let message = sanitizedText(fallbackMessage ?? raw ?? "")
        return message.isEmpty ? L10n.string("Please try again.") : message
    }

    private nonisolated static func underlyingError(_ error: Error) -> Error {
        if let failure = error as? RelaySettingsSaveFailure {
            return underlyingError(failure.underlyingError)
        }
        return error
    }

    /// UniFFI's LocalizedError conformance reflects the enum, not its message.
    private nonisolated static func rawMessage(for error: Error) -> String? {
        guard let error = error as? MarmotKitError else {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        switch error {
        case .Runtime(let details), .Publish(let details), .AccountCatchUp(let details),
             .InvalidChatPin(let details), .InvalidMessageDraft(let details),
             .InvalidMediaReference(let details), .InvalidHex(let details),
             .InvalidIdentity(let details), .InvalidKeyPackageEvent(let details),
             .StorageBusy(let details), .StorageClosed(let details),
             .SecretNotFound(let details), .KeystoreUnavailable(let details),
             .EncryptionFailed(let details), .Io(let details), .StorageFull(let details),
             .Refused(let details):
            return details
        case .MediaAttachmentRejected(_, let details), .MediaUnfetchable(let details),
             .MediaDownloadFailed(let details), .ChatWindowQuery(let details):
            return details
        default:
            return nil
        }
    }

    private nonisolated static func isDuplicateIdentity(_ error: Error, diagnostic: String) -> Bool {
        if let marmotError = error as? MarmotKitError,
           case .DuplicateIdentity = marmotError {
            return true
        }

        // Older MarmotKit builds surfaced this condition only in runtime
        // details. Retain that match for imported diagnostics and mixed-version
        // development builds.
        return diagnostic.localizedCaseInsensitiveContains("account id is already in use")
    }

    private nonisolated static func stickerMessage(for error: Error) -> String? {
        guard let marmotError = error as? MarmotKitError else { return nil }
        switch marmotError {
        case .InvalidSticker:
            return L10n.string("This sticker pack isn’t valid.")
        case .StickerNotFound:
            return L10n.string("Couldn’t find this sticker pack.")
        case .StickerNetwork:
            return L10n.string("Couldn’t reach the sticker pack’s relays. Check your connection and try again.")
        case .StickerImport, .StickerImportUnsupported:
            return L10n.string("This sticker pack can’t be imported.")
        default:
            return nil
        }
    }

    private nonisolated static func accountSetupMessage(for error: Error) -> String? {
        guard let marmotError = error as? MarmotKitError else { return nil }
        switch marmotError {
        case .AccountSetupRecoveryRequired:
            return L10n.string("Incomplete identity setup needs approval to recover.")
        case .AccountSetupRetryRequired, .AccountSetupKeyPackageRecoveryAvailable:
            return L10n.string("Identity setup can be resumed. Try importing again.")
        case .AccountSetupResetNotApplicable:
            return L10n.string("This incomplete identity setup could not be recovered.")
        default:
            return nil
        }
    }

    private nonisolated static func moderationReportMessage(for error: Error) -> String? {
        guard let marmotError = error as? MarmotKitError else { return nil }
        switch marmotError {
        case .ModerationReportingNotConfigured, .InvalidModerationReportConfig:
            return L10n.string("Reporting to White Noise isn’t available in this version of the app.")
        case .ModerationReportRateLimited:
            return L10n.string("You’ve sent a lot of reports recently. Try again later.")
        case .CannotReportSelf:
            return L10n.string("You can’t report yourself.")
        case .InvalidReportedPublicKey:
            return L10n.string("This person can’t be reported.")
        default:
            return nil
        }
    }

    private nonisolated static func sendMessage(for error: Error) -> String? {
        guard let marmotError = error as? MarmotKitError else { return nil }
        switch marmotError {
        case .MissingKeyPackage(_, .obsoleteOnly), .IncompatibleKeyPackage:
            return L10n.string("This person's app is out of date. Ask them to update it and open it, then try again.")
        case .MissingKeyPackage:
            return L10n.string("This person has no compatible invitation key available. Ask them to open White Noise and try again.")
        case .RelayCheckRunning:
            return L10n.string("A relay check is already running. Wait for it to finish, then try again.")
        case .RelayWarningNotDismissible:
            return L10n.string("This relay warning is critical and can’t be dismissed until it’s fixed.")
        case .StaleRelayRepairProposal:
            return L10n.string("Your relay settings changed before this fix could be applied. Review the updated suggestion and try again.")
        case .DirectoryLookupIncomplete:
            return L10n.string("Couldn't finish looking this person up on relays. Check your connection and try again.")
        case .GroupCatchingUp:
            return L10n.string("This chat may be out of date on this device. Wait for it to sync, then try again.")
        case .GroupCommitUndelivered:
            return L10n.string("The group's last change hasn't reached all of its relays yet. Try again in a moment.")
        case .GroupCommitPending:
            return L10n.string("The group's last change is still being sent. Try again once it goes through.")
        case .GroupDisbanding:
            return L10n.string("This chat is updating or ending. Try sending again in a moment.")
        case .PeerPqKeyUnconfirmed:
            return L10n.string("Confirm this contact’s security key change before accepting this invitation.")
        case .ExternalSignerUnanswered:
            return L10n.string("Your external signer didn’t answer in time. Check your signer app and try again.")
        case .NoUsableRelay:
            return L10n.string("None of this chat's relays can be used, so nothing was sent.")
        case .ReactionNotFound:
            return L10n.string("That reaction was already removed.")
        case .InvalidEditTarget:
            return L10n.string("This message can't be edited.")
        case .StorageFull:
            return L10n.string("This device is out of storage. Free up some space and try again.")
        case .UserBlocked:
            return L10n.string("Unblock this person before sending a message.")
        case .BlockListUnavailable:
            return L10n.string("The block list is unavailable. Please try again.")
        case .BlockPublicationUncertain:
            return L10n.string("The block-list update could not be confirmed. Retry the same change to check its status.")
        case .MessageDraftRevisionConflict:
            return L10n.string("The saved draft changed. Your text has been preserved.")
        case .GroupSendQueueFull:
            return L10n.string("This chat is still catching up. Wait for it to finish, then resend your message.")
        case .GroupUnrecoverableRepairRequired:
            return L10n.string("This conversation needs to be rejoined before you can send messages.")
        case .GroupRemoved:
            return L10n.string("You were removed from this group and can no longer send messages here.")
        case .OnboardingRequired:
            return L10n.string("Finish account setup before using this account.")
        case .OnboardingActionUnavailable:
            return L10n.string("Setup changed. Review the latest options and try again.")
        case .AccountWorkerBusy:
            return L10n.string("This account is still catching up. Try again in a moment.")
        case .AccountWorkerResponseTimedOut:
            return L10n.string("The operation may have completed. Refreshing the conversation is required before retrying.")
        case .EventTooLarge(let artifact, _):
            return eventTooLargeMessage(artifact)
        case .GroupRecoveryUnsettled:
            return L10n.string("This chat is still settling. Try rejoining again in a moment.")
        case .GroupRecoverySourceMismatch:
            return L10n.string("This rejoin offer is no longer current. Review the latest offer and try again.")
        case .AccountUnlinked:
            return L10n.string("Your other devices removed this device from the account. Remove this profile here, then link this device again.")
        default:
            return nil
        }
    }

    /// Every relay refused it for size, by its own answer or over a limit MDK
    /// knows. A Welcome goes to the invitee's inbox relays; `.other` covers
    /// account publishes (profile, relay and block lists, stickers,
    /// KeyPackages), which go to the account's own relays.
    nonisolated static func eventTooLargeMessage(_ artifact: OversizedArtifactFfi) -> String {
        switch artifact {
        case .applicationMessage:
            return L10n.string("This chat's relays refused this message because it's too large. Shorten it or send fewer attachments.")
        case .welcome:
            return L10n.string("The invitation is too large for the relays of someone you're inviting. Try inviting fewer people at once.")
        case .commit:
            return L10n.string("This chat's relays refused this group change because it's too large.")
        case .other:
            return L10n.string("Your relays refused this update because it's too large.")
        }
    }

    private nonisolated static func mediaMessage(for error: Error) -> String? {
        guard let error = error as? MarmotKitError else { return nil }
        switch error {
        case .MediaAttachmentRejected(let kind, _):
            return kind == .unsupportedFormat
                ? L10n.string("Unsupported attachment")
                : L10n.string("Attachment couldn’t be read")
        case .AttachmentModeRequired:
            return L10n.string("Download settings need to be refreshed. Reopen the app and try again.")
        case .AttachmentAccountSignedOut:
            return L10n.string("Sign in to download attachments.")
        case .MediaUnfetchable:
            return L10n.string("No safe download location is available for this attachment.")
        case .MediaDownloadFailed:
            return L10n.string("Attachment download failed. Please try again.")
        case .MediaReferenceStaleEpoch:
            return L10n.string("The group changed before this attachment was sent. Attach the file again.")
        case .MediaReferenceEpochUnsettled:
            return L10n.string("This chat is still syncing. Wait a moment, then send the attachment again.")
        default:
            return nil
        }
    }

    private nonisolated static func emojiSetMessage(for error: Error) -> String? {
        guard let marmotError = error as? MarmotKitError else { return nil }
        switch marmotError {
        case .InvalidEmojiSet:
            return L10n.string("This emoji set isn’t valid, or none of its emoji could be installed.")
        case .EmojiSetNotFound:
            return L10n.string("Couldn’t find this emoji set.")
        case .EmojiSetNetwork:
            return L10n.string("Couldn’t reach the emoji set’s relays or image hosts. Check your connection and try again.")
        case .EmojiSetChanged:
            return L10n.string("This emoji set was updated. Review the new version, then install it.")
        case .EmojiSetLimit:
            return L10n.string("You’ve reached the limit for installed emoji. Remove a set, then try again.")
        case .EmojiImageTooLarge:
            return L10n.string("An emoji in this set is too large to install.")
        case .EmojiImageUnsupported:
            return L10n.string("An emoji in this set uses an unsupported image format.")
        case .EmojiSetInstallCancelled:
            return L10n.string("Emoji set installation was cancelled.")
        default:
            return nil
        }
    }

    /// Runtime errors may include an nsec if input validation failed. Never
    /// make a secret copyable from a diagnostic surface.
    nonisolated static func sanitizedDiagnostic(for error: Error) -> String {
        let error = underlyingError(error)
        let diagnostic = sanitizedText(rawMessage(for: error) ?? "")
        return diagnostic.isEmpty ? message(for: error) : diagnostic
    }

    private nonisolated static func sanitizedText(_ raw: String) -> String {
        let text = raw
            .replacing(/nsec1[a-z0-9]+/.ignoresCase(), with: "nsec1…")
            .replacing(/[0-9a-fA-F]{64,}/, with: "…")
            .prefix(4_000)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return capitalizingFirstLetter(text)
    }

    private nonisolated static func capitalizingFirstLetter(_ text: String) -> String {
        guard let index = text.firstIndex(where: { $0.isLetter }) else { return text }
        return String(text[..<index]) + String(text[index]).uppercased() + text[text.index(after: index)...]
    }
}
