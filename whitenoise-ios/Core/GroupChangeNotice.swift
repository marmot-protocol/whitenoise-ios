import Foundation
import MarmotKit

enum GroupChangeNotice {
    static func toast(for event: MarmotEventFfi) -> Toast? {
        if case .groupEvent(_, _, _, .queuedIntentRefused(_, let intentKind, let reason, let artifact, _)) = event {
            return refusedIntentToast(intentKind: intentKind, reason: reason, artifact: artifact)
        }
        if case .groupEvent(_, _, _, .groupChangeNotDelivered(_, let intentKind, let reason)) = event {
            return refusedIntentToast(intentKind: intentKind, reason: reason)
        }
        if case .groupEvent(_, _, _, .groupHydrationQuarantined(let reason)) = event {
            guard QuarantinedGroupPresentation.reason(reason).allowsRetry else {
                return .warning(
                    L10n.string("Restart White Noise"),
                    message: L10n.string("A chat couldn't return to its latest state. Restart the app to restore it."),
                    duration: 8
                )
            }
            return repairToast(chatName: nil)
        }
        guard case .groupChangeSuperseded(_, _, _, _, let kind, let outcome, _) = event,
              outcome != "reissued" else { return nil }

        let message: String
        switch outcome {
        case "already_satisfied":
            message = L10n.string("Another group update replaced your change. Check the current chat details.")
        case "not_member":
            message = L10n.string("A group change could not be kept because you are no longer a member of that chat.")
        default:
            switch kind {
            case "invite":
                message = L10n.string("A group invitation was superseded. Check the chat members before inviting again.")
            case "remove_members":
                message = L10n.string("A member removal was superseded. Check the chat members before trying again.")
            default:
                message = L10n.string("A group update was superseded. Check the current chat details before trying again.")
            }
        }
        return .warning(L10n.string("Review group changes"), message: message, duration: 6)
    }

    /// Only a secret answer limits who may receive it.
    static let newMembersReason = "app_message_new_members"

    static var secretAnswerNotSent: Toast {
        .error(
            L10n.string("Secret answer not sent"),
            message: L10n.string("Someone joined the chat. Answer it at the terminal.")
        )
    }

    static func repairToast(chatName: String?) -> Toast {
        .warning(
            L10n.string("A chat needs a repair"),
            message: chatName.map { L10n.formatted("“%@” can’t show new messages. Open the chat and tap Retry.", $0) }
                ?? L10n.string("One of your chats can’t show new messages. Open the chat and tap Retry."),
            duration: 8
        )
    }

    /// The quarantine events for the chats of `account` that MDK has already
    /// set aside, so failures from before the event subscription get the same
    /// notice and dedupe as live ones.
    static func setAsideEvents(
        account: AccountSummaryFfi,
        quarantined: [AppQuarantinedGroupFfi]
    ) -> [MarmotEventFfi] {
        quarantined.map {
            .groupEvent(accountIdHex: account.accountIdHex, accountLabel: account.label, groupIdHex: $0.groupIdHex,
                        event: .groupHydrationQuarantined(reason: $0.reason))
        }
    }

    /// The newest change MDK gave up before this launch's event subscription
    /// existed, as its event. MDK keeps each one until it is acknowledged, and a
    /// toast shows one at a time, so one is raised per launch.
    static func retainedNotDeliveredEvent(
        account: AccountSummaryFfi,
        records: [GroupChangeNotDeliveredFfi]
    ) -> MarmotEventFfi? {
        records.max { $0.at < $1.at }.map {
            .groupEvent(accountIdHex: account.accountIdHex, accountLabel: account.label, groupIdHex: $0.groupIdHex,
                        event: .groupChangeNotDelivered(commitIdHex: $0.commitIdHex, intentKind: $0.intentKind,
                                                        reason: $0.reason))
        }
    }

    /// A send that waited for the group to settle and was then dropped unsent:
    /// the settled state refused it and nothing retries it. Also a change MDK
    /// gave up after its call returned (`not_delivered`, `refused`). `reason` is MDK's
    /// stable tag; any other detail stays out of the toast. `artifact` is set
    /// only for `event_too_large`.
    static func refusedIntentToast(
        intentKind: String,
        reason: String,
        artifact: OversizedArtifactFfi? = nil
    ) -> Toast {
        if reason == newMembersReason { return secretAnswerNotSent }
        let title: String
        switch intentKind {
        case "invite":
            title = L10n.string("Invitation not sent")
        case "remove_members":
            title = L10n.string("Member not removed")
        case "update_group_data", "update_app_components":
            title = L10n.string("Group details not updated")
        case "leave":
            title = L10n.string("Couldn't leave group")
        case "disband", "enable_disbanding":
            title = L10n.string("Couldn't end the group")
        case "app_message":
            title = L10n.string("Message not sent")
        default:
            title = L10n.string("Group change not made")
        }
        let message: String
        switch reason {
        case "not_group_admin":
            message = L10n.string("You're no longer an admin of this group.")
        case "not_a_member":
            message = L10n.string("You're no longer a member of this group.")
        case "event_too_large":
            // A queued change's own artifact is a commit or a Welcome; any
            // other value still went to this group's relays.
            switch artifact {
            case .welcome:
                message = UserFacingError.eventTooLargeMessage(.welcome)
            case .applicationMessage:
                message = UserFacingError.eventTooLargeMessage(.applicationMessage)
            case .commit, .other, nil:
                message = UserFacingError.eventTooLargeMessage(.commit)
            }
        case "not_delivered":
            message = L10n.string("It didn't reach any of the group's relays. Check your connection, then try again.")
        case "refused":
            message = L10n.string("The group's relays refused it. Check the chat, then try again.")
        default:
            message = L10n.string("The group changed while this was waiting to send. Check the chat, then try again.")
        }
        return .warning(title, message: message, duration: 6)
    }
}

/// MDK may deliver the same refusal more than once; announce each dropped
/// send once, and each account's set-aside chat once per session and kind of
/// advice (quarantine is per account's local state, and accounts can share a
/// group). Bounded, so a long session cannot grow it without limit.
struct RefusedIntentAnnouncements {
    private var seen: [String] = []
    private let capacity = 64
    /// How many refused secret answers were announced, by chat.
    private(set) var secretAnswers: [String: Int] = [:]

    /// Whether `event` is a notice not announced before; records it if so.
    mutating func admit(_ event: MarmotEventFfi) -> Bool {
        let key: String
        switch event {
        case .groupEvent(_, _, _, .queuedIntentRefused(let intentIdHex, _, _, _, _)):
            key = "intent:" + intentIdHex
        case .groupEvent(_, _, _, .groupChangeNotDelivered(let commitIdHex, _, _)):
            key = "commit:" + commitIdHex
        case .groupEvent(let accountIdHex, _, let groupIdHex, .groupHydrationQuarantined(let reason)):
            let advice = QuarantinedGroupPresentation.reason(reason).allowsRetry ? "repair:" : "restart:"
            key = advice + accountIdHex + ":" + groupIdHex
        default:
            return true
        }
        guard !seen.contains(key) else { return false }
        seen.append(key)
        if seen.count > capacity { seen.removeFirst(seen.count - capacity) }
        if case .groupEvent(_, _, let groupIdHex, .queuedIntentRefused(_, _, GroupChangeNotice.newMembersReason, _, _)) = event {
            secretAnswers[groupIdHex, default: 0] += 1
        }
        return true
    }
}
