import Foundation
import MarmotKit

nonisolated enum GroupMemberManagementAction: Equatable {
    case remove
    case promote
    case demote
    case selfDemote
}

nonisolated enum GroupDisbandStatus: Equatable {
    case none
    case pending
    case failed(DisbandFailureReasonFfi)
    case disbanded
}

nonisolated enum GroupManagementPresentation {
    static let inactiveGroupComposerMessage = L10n.string("This group is inactive. You can't send new messages.")
    static let leftGroupComposerMessage = L10n.string("You left the group")
    static let leavingGroupComposerMessage = L10n.string("Leaving group…")
    static let disbandingComposerMessage = L10n.string("This group is ending. New messages are disabled.")
    static let disbandedComposerMessage = L10n.string("This group has ended. New messages are disabled.")
    static let reinitializedAwaitingComposerMessage = L10n.string(
        "This chat is upgrading to quantum-safe encryption. Waiting for the updated chat to arrive…"
    )
    static let reinitializedNotReceivedComposerMessage = L10n.string(
        "This chat upgraded to quantum-safe encryption, but the updated chat didn’t arrive."
    )
    static let reinitializedComposerMessage = L10n.string(
        "This chat was upgraded to quantum-safe encryption. New messages are disabled here."
    )
    static let disbandConfirmationMessage = L10n.string(
        "Everyone will be removed and the group will be permanently disbanded. No one will be able to send new messages. This can't be undone."
    )

    static func isActiveChatListMember(_ membership: SelfMembershipFfi) -> Bool {
        membership == .member
    }

    static func memberActions(
        for action: GroupMemberActionStateFfi,
        state: GroupManagementStateFfi?
    ) -> [GroupMemberManagementAction] {
        var actions: [GroupMemberManagementAction] = []
        if action.canPromote { actions.append(.promote) }
        if action.canDemote { actions.append(.demote) }
        if action.isSelf, canSelfDemote(state: state) { actions.append(.selfDemote) }
        if action.canRemove { actions.append(.remove) }
        return actions
    }

    static func canInvite(state: GroupManagementStateFfi?, fallbackIsAdmin: Bool) -> Bool {
        state?.canInvite ?? fallbackIsAdmin
    }

    static func disbandStatus(
        group: AppGroupRecordFfi,
        state: GroupManagementStateFfi?
    ) -> GroupDisbandStatus {
        if group.disbanded || state?.lifecycleState == .disbanded {
            return .disbanded
        }
        if case .some(.failed(_, let reason)) = group.disbandRequest {
            return .failed(reason)
        }
        if case .some(.failed(_, let reason)) = state?.disbandRequest {
            return .failed(reason)
        }
        if group.disbanding || state?.disbanding == true {
            return .pending
        }
        return .none
    }

    static func reinitializedComposerMessage(successorStatus: ReInitSuccessorStatusFfi?) -> String {
        switch successorStatus {
        case .awaiting:
            return reinitializedAwaitingComposerMessage
        case .notReceived:
            return reinitializedNotReceivedComposerMessage
        case .dismissed, nil:
            return reinitializedComposerMessage
        }
    }

    static func canEndGroup(state: GroupManagementStateFfi?) -> Bool {
        guard let state, state.isSelfAdmin,
              state.lifecycleState != .disbanded,
              state.lifecycleState != .reinitialized,
              !state.disbanding
        else { return false }
        return state.canDisband || state.canEnableDisbanding
    }

    static func shouldShowEndGroup(state: GroupManagementStateFfi?) -> Bool {
        guard let state else { return false }
        return state.isSelfAdmin
            && state.lifecycleState != .disbanded
            && state.lifecycleState != .reinitialized
            && !state.disbanding
            && state.disbandRequest == nil
    }

    static func disbandBlockerMessage(state: GroupManagementStateFfi?) -> String? {
        guard let state, state.isSelfAdmin, !canEndGroup(state: state),
              !state.disbanding, state.lifecycleState != .disbanded,
              state.lifecycleState != .reinitialized,
              state.hasDisbandingBlockers || !state.disbandingBlockers.isEmpty
        else { return nil }
        let base: String
        if !state.disbandingBlockers.isEmpty {
            base = L10n.plural(
                "%lld members must update White Noise before you can end this group.",
                Int64(state.disbandingBlockers.count)
            )
        } else {
            base = L10n.string("Some members must update White Noise before you can end this group.")
        }
        guard state.ownAccountBlocksDisbanding else { return base }
        return "\(base) \(L10n.string("One of your devices needs to update White Noise."))"
    }

    /// Names of members whose devices block disbanding, available only to active admins.
    static func disbandBlockerNames(
        state: GroupManagementStateFfi?,
        resolveName: (String) -> String
    ) -> [String] {
        guard let state, state.isSelfAdmin, !canEndGroup(state: state),
              !state.disbanding, state.lifecycleState != .disbanded,
              !state.disbandingBlockers.isEmpty
        else { return [] }
        let entries: [(accountIdHex: String, isSelf: Bool, name: String)] = state.disbandingBlockers.map { accountIdHex in
            let isSelf = state.myAccountIdHex.caseInsensitiveCompare(accountIdHex) == .orderedSame
            return (accountIdHex, isSelf, resolveName(accountIdHex))
        }
        return entries
            .sorted { lhs, rhs in
                AccountDevicesActivationPresentation.isBlockerOrderedBefore(
                    lhs: (lhs.accountIdHex, lhs.name, lhs.isSelf),
                    rhs: (rhs.accountIdHex, rhs.name, rhs.isSelf)
                )
            }
            .map { $0.isSelf ? L10n.formatted("%@ (You)", $0.name) : $0.name }
    }

    static func disbandFailureMessage(_ reason: DisbandFailureReasonFfi) -> String {
        switch reason {
        case .noLongerAdmin:
            return L10n.string("The group wasn't ended because you're no longer an admin.")
        case .noLongerMember:
            return L10n.string("The group wasn't ended because you're no longer a member.")
        }
    }

    static func isActiveMember(
        state: GroupManagementStateFfi?,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        myAccountId: String?,
        fallbackSelfMembership: SelfMembershipFfi = .member
    ) -> Bool {
        guard isActiveChatListMember(fallbackSelfMembership) else { return false }

        if let state {
            return state.lifecycleState != .disbanded
                && state.lifecycleState != .reinitialized
                && !state.disbanding
                && !state.leaveRequestPending && (
                state.isSelfAdmin
                || state.canLeave
                || state.requiresSelfDemoteBeforeLeave
                || state.memberActions.contains { $0.isSelf }
            )
        }

        if !groupMemberDetails.isEmpty {
            return groupMemberDetails.contains { member in
                member.isSelf || member.memberIdHex == myAccountId
            }
        }

        if !members.isEmpty {
            return members.contains { member in
                member.local || member.memberIdHex == myAccountId
            }
        }

        return true
    }

    static func canLeave(state: GroupManagementStateFfi?, fallbackIsLastAdmin: Bool) -> Bool {
        if state?.isLastAdmin == true || fallbackIsLastAdmin { return false }
        guard let state else { return !fallbackIsLastAdmin }
        guard !state.leaveRequestPending else { return false }
        return state.canLeave || shouldSelfDemoteBeforeLeave(state: state)
    }

    static func canSelfDemote(state: GroupManagementStateFfi?) -> Bool {
        guard let state else { return false }
        return state.isSelfAdmin && !state.isLastAdmin
    }

    static func shouldSelfDemoteBeforeLeave(state: GroupManagementStateFfi?) -> Bool {
        guard let state else { return false }
        return state.requiresSelfDemoteBeforeLeave && canSelfDemote(state: state)
    }

    static func leaveConfirmationMessage(state: GroupManagementStateFfi?) -> String {
        if shouldSelfDemoteBeforeLeave(state: state) {
            return L10n.string("You'll step down as admin first, then stop receiving messages from this group.")
        }
        return L10n.string("You'll stop receiving messages from this group. Other members will see a system message.")
    }

    /// Returns `true` when membership data confirms this account is the only
    /// active member in the group (so no other member exists to promote).
    /// Returns `false` when another member is present or membership is unknown.
    static func isSoloMember(
        state: GroupManagementStateFfi?,
        otherMemberCount: Int? = nil
    ) -> Bool {
        if let otherMemberCount {
            return otherMemberCount == 0
        }
        guard let memberActions = state?.memberActions, !memberActions.isEmpty else {
            return false
        }
        return memberActions.allSatisfy(\.isSelf)
    }

    /// Returns `true` when an active participant is confirmed to be the sole
    /// remaining member and cannot leave through MLS, so the existing local
    /// Delete action can be offered directly instead of a disabled Leave row.
    /// Excludes transient `.merging` / `.recovering` states where MLS membership
    /// is actively in flux, while keeping `.pendingPublish` reachable as an
    /// escape hatch for a solo group with a stuck unpublished commit.
    static func canDeleteSoloGroup(
        state: GroupManagementStateFfi?,
        fallbackIsLastAdmin: Bool,
        isActiveParticipant: Bool,
        departureStatus: ChatDepartureStatus?,
        isDisbanding: Bool,
        otherMemberCount: Int? = nil
    ) -> Bool {
        guard isActiveParticipant,
              departureStatus == nil,
              !isDisbanding,
              state?.leaveRequestPending != true,
              state?.disbanding != true,
              state?.lifecycleState != .disbanded,
              state?.lifecycleState != .reinitialized,
              state?.lifecycleState != .unrecoverable,
              state?.lifecycleState != .merging,
              state?.lifecycleState != .recovering,
              !BlockedLeavePresentation.isBlocked(state),
              !canLeave(state: state, fallbackIsLastAdmin: fallbackIsLastAdmin),
              state?.isLastAdmin == true || fallbackIsLastAdmin
        else {
            return false
        }
        if case .pending = state?.disbandRequest {
            return false
        }
        return isSoloMember(state: state, otherMemberCount: otherMemberCount)
    }

    /// Evaluates an authoritative MDK management-state read before locally
    /// deleting a group that appeared active. Returns `nil` only when local
    /// deletion is safe (confirmed solo last admin, or membership/lifecycle is
    /// already terminal); otherwise returns the user-facing refusal message.
    static func activeLocalDeleteRefusalMessage(
        liveState: GroupManagementStateFfi
    ) -> String? {
        if liveState.leaveRequestPending {
            return leavingGroupComposerMessage
        }
        if liveState.disbanding {
            return disbandingComposerMessage
        }
        if case .pending = liveState.disbandRequest {
            return disbandingComposerMessage
        }
        if liveState.lifecycleState == .disbanded
            || liveState.lifecycleState == .reinitialized
            || liveState.lifecycleState == .unrecoverable {
            return nil
        }
        if !liveState.memberActions.isEmpty,
           !liveState.memberActions.contains(where: \.isSelf),
           !liveState.isSelfAdmin,
           !liveState.canLeave,
           !liveState.requiresSelfDemoteBeforeLeave {
            return nil
        }
        if canDeleteSoloGroup(
            state: liveState,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false
        ) {
            return nil
        }
        return L10n.string("Leave this group before deleting the local copy.")
    }

    static func soloLeaveGuidance(
        state: GroupManagementStateFfi?,
        inGroupDetails: Bool
    ) -> String {
        if state?.disbanding == true {
            return disbandingComposerMessage
        }
        if case .pending = state?.disbandRequest {
            return disbandingComposerMessage
        }
        return inGroupDetails
            ? L10n.string("You're the only member left. Use Delete Local Copy above to remove this group from this device.")
            : L10n.string("You're the only member left. Open Group Info and tap Delete Local Copy to remove this group from this device.")
    }

    static func leaveHelpMessage(
        state: GroupManagementStateFfi?,
        fallbackIsLastAdmin: Bool,
        otherMemberCount: Int? = nil
    ) -> String {
        if BlockedLeavePresentation.isBlocked(state) {
            return BlockedLeavePresentation.title
        }
        if state?.leaveRequestPending == true {
            return leavingGroupComposerMessage
        }
        if state?.isLastAdmin == true || fallbackIsLastAdmin {
            if isSoloMember(state: state, otherMemberCount: otherMemberCount) {
                return soloLeaveGuidance(state: state, inGroupDetails: false)
            }
            return L10n.string("You're the only admin. Make another member an admin before you leave.")
        }
        return leaveConfirmationMessage(state: state)
    }

    static func leaveFooter(
        state: GroupManagementStateFfi?,
        fallbackIsLastAdmin: Bool,
        otherMemberCount: Int? = nil
    ) -> String? {
        if BlockedLeavePresentation.isBlocked(state) {
            return BlockedLeavePresentation.detail
        }
        if state?.leaveRequestPending == true {
            return leavingGroupComposerMessage
        }
        if state?.isLastAdmin == true || fallbackIsLastAdmin {
            if isSoloMember(state: state, otherMemberCount: otherMemberCount) {
                return soloLeaveGuidance(state: state, inGroupDetails: true)
            }
            return L10n.string("You're the only admin. Make another member an admin before you leave.")
        }
        if shouldSelfDemoteBeforeLeave(state: state) {
            return L10n.string("Leaving will step you down as admin first.")
        }
        return nil
    }
}

enum GroupRelaysPresentation {
    static let emptyMessage = L10n.string("No relays configured.")

    static func rows(for relays: [String]) -> [String] {
        guard !relays.isEmpty else { return [emptyMessage] }
        let sanitized = relays.compactMap { ContentSanitizer.relayDisplayLine($0, maxLength: 120) }
        return sanitized.isEmpty ? [emptyMessage] : sanitized
    }

    static func summary(for relays: [String]) -> String {
        let count = rows(for: relays).filter { $0 != emptyMessage }.count
        return count == 0
            ? emptyMessage
            : LocalizedNumberLabel.decimal(UInt64(count))
    }
}
