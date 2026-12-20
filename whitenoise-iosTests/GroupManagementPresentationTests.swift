import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct GroupManagementPresentationTests {

    @Test func adminCanPromoteAndRemoveNonAdminMember() {
        let actions = GroupManagementPresentation.memberActions(
            for: GroupMemberActionStateFfi(
                memberIdHex: hex("22"),
                isSelf: false,
                isAdmin: false,
                canRemove: true,
                canPromote: true,
                canDemote: false
            ),
            state: managementState(isSelfAdmin: true, isLastAdmin: false)
        )

        #expect(actions == [.promote, .remove])
    }

    @Test func adminCanDemoteAndRemoveAnotherAdminWhenNotLastAdmin() {
        let actions = GroupManagementPresentation.memberActions(
            for: GroupMemberActionStateFfi(
                memberIdHex: hex("22"),
                isSelf: false,
                isAdmin: true,
                canRemove: true,
                canPromote: false,
                canDemote: true
            ),
            state: managementState(isSelfAdmin: true, isLastAdmin: false)
        )

        #expect(actions == [.demote, .remove])
    }

    @Test func selfAdminCanStepDownOnlyWhenAnotherAdminExists() {
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )

        #expect(
            GroupManagementPresentation.memberActions(
                for: selfAction,
                state: managementState(isSelfAdmin: true, isLastAdmin: false)
            ) == [.selfDemote]
        )
        #expect(
            GroupManagementPresentation.memberActions(
                for: selfAction,
                state: managementState(isSelfAdmin: true, isLastAdmin: true)
            ).isEmpty
        )
    }

    @Test func nonLastAdminsCanLeaveWithAutomaticDemotion() {
        let state = managementState(
            isSelfAdmin: true,
            isLastAdmin: false,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true
        )

        #expect(GroupManagementPresentation.canLeave(state: state, fallbackIsLastAdmin: false))
        #expect(GroupManagementPresentation.shouldSelfDemoteBeforeLeave(state: state))
        #expect(GroupManagementPresentation.leaveFooter(state: state, fallbackIsLastAdmin: false) == "Leaving will step you down as admin first.")
        #expect(GroupManagementPresentation.leaveConfirmationMessage(state: state) == "You'll step down as admin first, then stop receiving messages from this group.")
    }

    @Test func lastAdminStillCannotLeave() {
        let state = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true
        )

        #expect(!GroupManagementPresentation.canLeave(state: state, fallbackIsLastAdmin: false))
        #expect(!GroupManagementPresentation.shouldSelfDemoteBeforeLeave(state: state))
        #expect(GroupManagementPresentation.leaveFooter(state: state, fallbackIsLastAdmin: false) == "You're the only admin. Make another member an admin before you leave.")
    }

    @Test func blockedLeaveExplainsTheLastAdminAndOffersCancelOnlyWhenAllowed() {
        let blocked = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            leaveRequestPending: true,
            leaveBlocked: true,
            canCancelLeave: true
        )

        #expect(BlockedLeavePresentation.isBlocked(blocked))
        #expect(BlockedLeavePresentation.offersCancel(blocked))
        #expect(!GroupManagementPresentation.canLeave(state: blocked, fallbackIsLastAdmin: false))
        #expect(GroupManagementPresentation.leaveFooter(state: blocked, fallbackIsLastAdmin: false) == BlockedLeavePresentation.detail)
        #expect(GroupManagementPresentation.leaveHelpMessage(state: blocked, fallbackIsLastAdmin: false) == BlockedLeavePresentation.title)

        let notCancellable = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            leaveRequestPending: true,
            leaveBlocked: true,
            canCancelLeave: false
        )
        #expect(BlockedLeavePresentation.isBlocked(notCancellable))
        #expect(!BlockedLeavePresentation.offersCancel(notCancellable))
    }

    @Test func onlyAPendingLeaveCanBeBlocked() {
        let pending = managementState(isSelfAdmin: false, isLastAdmin: false, leaveRequestPending: true)
        #expect(!BlockedLeavePresentation.isBlocked(pending))
        #expect(!BlockedLeavePresentation.offersCancel(pending))
        #expect(GroupManagementPresentation.leaveFooter(state: pending, fallbackIsLastAdmin: false) == GroupManagementPresentation.leavingGroupComposerMessage)

        let noRequest = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            leaveBlocked: true,
            canCancelLeave: true
        )
        #expect(!BlockedLeavePresentation.isBlocked(noRequest))
        #expect(!BlockedLeavePresentation.offersCancel(noRequest))
        #expect(!BlockedLeavePresentation.isBlocked(nil))
    }

    @Test func terminalMembershipOverridesStaleActiveManagementState() {
        let state = managementState(
            isSelfAdmin: false,
            isLastAdmin: false,
            canLeave: true
        )

        #expect(!GroupManagementPresentation.isActiveMember(
            state: state,
            members: [],
            groupMemberDetails: [],
            myAccountId: state.myAccountIdHex,
            fallbackSelfMembership: .left
        ))
        #expect(!GroupManagementPresentation.isActiveMember(
            state: state,
            members: [],
            groupMemberDetails: [],
            myAccountId: state.myAccountIdHex,
            fallbackSelfMembership: .removed
        ))
    }

    @Test func pendingLeaveDisablesMembershipAndLeaveAffordances() {
        let state = managementState(
            isSelfAdmin: false,
            isLastAdmin: false,
            canLeave: false,
            leaveRequestPending: true
        )

        #expect(!GroupManagementPresentation.canLeave(state: state, fallbackIsLastAdmin: false))
        #expect(!GroupManagementPresentation.isActiveMember(
            state: state,
            members: [],
            groupMemberDetails: [],
            myAccountId: state.myAccountIdHex
        ))
        #expect(GroupManagementPresentation.leaveFooter(
            state: state,
            fallbackIsLastAdmin: false
        ) == GroupManagementPresentation.leavingGroupComposerMessage)
    }

    @Test func adminCanEndGroupWhenLifecycleCanBeEnabledOrIsAlreadyEnabled() {
        let canEnable = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canEnableDisbanding: true
        )
        let enabled = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            disbandingEnabled: true,
            canDisband: true
        )

        #expect(GroupManagementPresentation.shouldShowEndGroup(state: canEnable))
        #expect(GroupManagementPresentation.canEndGroup(state: canEnable))
        #expect(GroupManagementPresentation.shouldShowEndGroup(state: enabled))
        #expect(GroupManagementPresentation.canEndGroup(state: enabled))
    }

    @Test func incompatibleMembersDisableEndGroupWithUpdateGuidance() {
        let state = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            disbandingBlockers: [hex("22"), hex("33")]
        )

        #expect(GroupManagementPresentation.shouldShowEndGroup(state: state))
        #expect(!GroupManagementPresentation.canEndGroup(state: state))
        #expect(
            GroupManagementPresentation.disbandBlockerMessage(state: state)
                == "2 members must update White Noise before you can end this group."
        )

        // When MDK sets hasDisbandingBlockers without naming accounts (or when own devices block),
        // guidance still surfaces without relying on disbandingBlockers being non-empty.
        let opaque = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            hasDisbandingBlockers: true,
            ownAccountBlocksDisbanding: true,
            disbandingBlockers: []
        )
        let opaqueMessage = GroupManagementPresentation.disbandBlockerMessage(state: opaque)
        #expect(opaqueMessage != nil)
        #expect(opaqueMessage?.contains(L10n.string("One of your devices needs to update White Noise.")) == true)

        let selfAndOthers = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            ownAccountBlocksDisbanding: true,
            disbandingBlockers: [hex("33"), hex("11"), hex("22")]
        )
        let names = GroupManagementPresentation.disbandBlockerNames(
            state: selfAndOthers,
            resolveName: { [hex("11"): "Zoe", hex("22"): "Alice", hex("33"): "Bob"][$0] ?? "" }
        )
        #expect(names == ["Zoe (You)", "Alice", "Bob"])
    }

    @Test func pendingAndTerminalDisbandStatesDisableTheComposer() throws {
        let appState = AppState.test()
        let pending = group(
            name: "Ending",
            disbanding: true,
            disbandRequest: .pending(requestedAtMs: 1_000)
        )
        let pendingConversation = ConversationViewModel(appState: appState, group: pending)
        let terminal = group(name: "Ended", disbanded: true)
        let terminalConversation = ConversationViewModel(appState: appState, group: terminal)

        #expect(!pendingConversation.canSendMessages)
        #expect(
            pendingConversation.inactiveGroupMessage
                == GroupManagementPresentation.disbandingComposerMessage
        )
        #expect(
            GroupManagementPresentation.disbandStatus(group: pending, state: nil)
                == .pending
        )
        #expect(!terminalConversation.canSendMessages)
        #expect(
            terminalConversation.inactiveGroupMessage
                == GroupManagementPresentation.disbandedComposerMessage
        )
        #expect(
            GroupManagementPresentation.disbandStatus(group: terminal, state: nil)
                == .disbanded
        )
    }

    @Test func reinitializedGroupDisablesSendingAndExplainsSuccessorState() {
        let awaiting = group(
            name: "Upgrading",
            reinitialized: true,
            successorGroupIdHex: hex("cc"),
            successorStatus: .awaiting
        )
        let notReceived = group(
            name: "Missed Upgrade",
            reinitialized: true,
            successorGroupIdHex: hex("dd"),
            successorStatus: .notReceived
        )
        let dismissed = group(
            name: "Archived History",
            reinitialized: true,
            successorGroupIdHex: hex("ee"),
            successorStatus: .dismissed
        )

        #expect(
            GroupManagementPresentation.reinitializedComposerMessage(successorStatus: awaiting.successorStatus)
                == GroupManagementPresentation.reinitializedAwaitingComposerMessage
        )
        #expect(
            GroupManagementPresentation.reinitializedComposerMessage(successorStatus: notReceived.successorStatus)
                == GroupManagementPresentation.reinitializedNotReceivedComposerMessage
        )
        #expect(
            GroupManagementPresentation.reinitializedComposerMessage(successorStatus: dismissed.successorStatus)
                == GroupManagementPresentation.reinitializedComposerMessage
        )

        let reinitState = GroupManagementStateFfi(
            myAccountIdHex: hex("11"),
            isSelfAdmin: true,
            isLastAdmin: false,
            canInvite: false,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: false,
            leaveRequestPending: false,
            leaveRequestedAtMs: nil,
            leaveBlocked: false,
            canCancelLeave: false,
            lifecycleState: .reinitialized,
            disbandingEnabled: false,
            disbanding: false,
            canEnableDisbanding: false,
            canDisband: false,
            hasDisbandingBlockers: false,
            ownAccountBlocksDisbanding: false,
            disbandingBlockers: [],
            disbandRequest: nil,
            memberActions: []
        )
        #expect(!GroupManagementPresentation.canEndGroup(state: reinitState))
        #expect(!GroupManagementPresentation.shouldShowEndGroup(state: reinitState))
        #expect(!GroupManagementPresentation.isActiveMember(
            state: reinitState,
            members: [],
            groupMemberDetails: [],
            myAccountId: hex("11")
        ))
    }

    @Test func failedDisbandRequestExplainsWhyItStopped() {
        let failed = group(
            name: "Not Ended",
            disbandRequest: .failed(requestedAtMs: 1_000, reason: .noLongerAdmin)
        )

        #expect(
            GroupManagementPresentation.disbandStatus(group: failed, state: nil)
                == .failed(.noLongerAdmin)
        )
        #expect(
            GroupManagementPresentation.disbandFailureMessage(.noLongerAdmin)
                == "The group wasn't ended because you're no longer an admin."
        )
    }

    @Test func relaySectionShowsUrls() {
        let relays = ["wss://relay.example", "wss://relay.two"]

        #expect(GroupRelaysPresentation.rows(for: relays) == relays)
    }

    @Test func relaySectionShowsEmptyState() {
        #expect(GroupRelaysPresentation.rows(for: []) == [GroupRelaysPresentation.emptyMessage])
    }

    @Test func addMembersScannerAcceptsProfileDeepLinks() {
        let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
        let nprofile = "nprofile1qqsrhuxx8l9ex335q7he0f09aej04zpazpl0ne2cgukyawd24mayt8gpp4mhxue69uhhytnc9e3k7mgpz4mhxue69uhkg6nzv9ejuumpv34kytnrdaksjlyr9p"
        let nprofileHex = "3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d"

        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "\(DeepLink.scheme)://profile/\(npub)") == npub
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "marmot-staging://profile/\(npub)") == npub
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "whitenoise://profile/\(npub)") == npub
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "whitenoise-staging://profile/\(npub)") == npub
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "nostr:\(npub)") == npub
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: nprofile) == nprofileHex
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "nostr:\(nprofile)") == nprofileHex
        )
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "\(DeepLink.scheme)://profile/\(nprofile)") == nprofileHex
        )
        #expect(
            DeepLink.parse(string: "nostr:\(nprofile)") == .profile(npub: nprofile)
        )
        #expect(NostrProfileReference.memberRef(from: nprofile) == nprofileHex)
        #expect(ProfileReferenceResolution.referenceForResolution(nprofile) == nprofileHex)
        #expect(
            NostrProfileReference.memberRef(from: "3BF0C63FCB93463407AF97A5E5EE64FA883D107EF9E558472C4EB9AAAEFA459D") == "3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d"
        )
    }

    @Test func encodesNpubFromHexWithoutMarmotFfi() throws {
        let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
        let hex = try #require(NostrProfileReference.pubkeyHex(fromBech32: npub))

        #expect(NostrProfileReference.npub(fromAccountIdHex: hex) == npub)
        #expect(NostrProfileReference.npub(fromAccountIdHex: hex.uppercased()) == npub)
        #expect(NostrProfileReference.npub(fromAccountIdHex: "not hex") == nil)
    }

    @Test func addMembersScannerRejectsCorruptNpubReferences() {
        let invalidNpub = "npub1abcdefghijklmnopqrstuvwxyz"

        #expect(NostrProfileReference.memberRef(fromReference: invalidNpub) == nil)
        #expect(AddMembersPresentation.memberRef(fromScannedPayload: invalidNpub) == nil)
        #expect(AddMembersPresentation.memberRef(fromScannedPayload: "nostr:\(invalidNpub)") == nil)
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "whitenoise://profile/\(invalidNpub)") == nil
        )
        #expect(DeepLink.parse(string: "nostr:\(invalidNpub)") == nil)
    }

    @Test func memberRefRejectsNonASCIIHRPWithoutCrashing() {
        // Regression test for issue #35: a bech32 string whose HRP contains a
        // Unicode scalar > 0x1FFF used to trap in bech32VerifyChecksum via
        // UInt8($0.value >> 5). The decoder must reject it and return nil.
        let crafted = "nprofile🎉1qpzry9x8gf2tvdw0s3jn54khce6mua7l"

        #expect(NostrProfileReference.memberRef(from: crafted) == nil)
        #expect(NostrProfileReference.memberRef(fromReference: crafted) == nil)
        #expect(DeepLink.parse(string: "nostr:\(crafted)") == nil)
        #expect(AddMembersPresentation.memberRef(fromScannedPayload: crafted) == nil)
        #expect(
            AddMembersPresentation.memberRef(fromScannedPayload: "whitenoise://profile/\(crafted)") == nil
        )
    }

    @Test func stagedMembersFallBackToNpubWithNpubSubtitle() throws {
        let appState = AppState.test()
        let account = hex("33")
        let member = stagedMember(accountIdHex: account)

        // With no known profile, both identity surfaces stay in canonical npub
        // form. (Name resolution from a profile is covered separately.)
        #expect(AddMembersPresentation.displayName(for: member, appState: appState) == appState.shortNpub(forAccountIdHex: account))
        #expect(AddMembersPresentation.secondaryIdentity(for: member).hasPrefix("npub1"))
    }

    private func stagedMember(accountIdHex: String) -> MemberRefFfi {
        MemberRefFfi(
            memberRef: accountIdHex,
            accountIdHex: accountIdHex,
            npub: "npub1abcdefghijklmnopqrstuvwxyz0123456789"
        )
    }

    @Test func adminStatusIgnoresLocalAccountLabelFallback() throws {
        let admin = hex("11")
        let nonAdminMember = AppGroupMemberRecordFfi(
            memberIdHex: hex("22"),
            account: admin,
            local: false
        )
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: group(name: "", admins: [admin])
        )

        #expect(!viewModel.isAdmin(nonAdminMember))
    }

    @Test func adminStatusCanUpdateOptimisticallyBeforePublishReturns() throws {
        let me = hex("11")
        let other = hex("22")
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: group(name: "")
        )
        viewModel.applyGroupMutation(
            GroupMutationResultFfi(
                summary: SendSummaryFfi(published: 0, messageIds: []),
                details: GroupDetailsFfi(
                    group: group(name: "", admins: [me]),
                    members: [
                        groupMember(memberIdHex: me, isAdmin: true, isSelf: true),
                        groupMember(memberIdHex: other, isAdmin: false, isSelf: false)
                    ]
                ),
                managementState: GroupManagementStateFfi(
                    myAccountIdHex: me,
                    isSelfAdmin: true,
                    isLastAdmin: true,
                    canInvite: true,
                    canLeave: false,
                    requiresSelfDemoteBeforeLeave: true,
                    memberActions: [
                        GroupMemberActionStateFfi(
                            memberIdHex: other,
                            isSelf: false,
                            isAdmin: false,
                            canRemove: true,
                            canPromote: true,
                            canDemote: false
                        )
                    ]
                )
            )
        )

        viewModel.applyOptimisticAdminStatus(memberIdHex: other, isAdmin: true)

        #expect(viewModel.group.admins.contains(other))
        #expect(viewModel.groupMemberDetails.first { $0.memberIdHex == other }?.isAdmin == true)
        #expect(viewModel.managementAction(for: other)?.canPromote == false)
        #expect(viewModel.managementAction(for: other)?.canDemote == true)
        #expect(viewModel.managementState?.isLastAdmin == false)
    }

    @Test func selfDemoteUpdatesOwnManagementStateOptimistically() throws {
        let me = hex("11")
        let other = hex("22")
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: group(name: "")
        )
        viewModel.applyGroupMutation(
            GroupMutationResultFfi(
                summary: SendSummaryFfi(published: 0, messageIds: []),
                details: GroupDetailsFfi(
                    group: group(name: "", admins: [me, other]),
                    members: [
                        groupMember(memberIdHex: me, isAdmin: true, isSelf: true),
                        groupMember(memberIdHex: other, isAdmin: true, isSelf: false)
                    ]
                ),
                managementState: GroupManagementStateFfi(
                    myAccountIdHex: me,
                    isSelfAdmin: true,
                    isLastAdmin: false,
                    canInvite: true,
                    canLeave: false,
                    requiresSelfDemoteBeforeLeave: true,
                    memberActions: []
                )
            )
        )

        viewModel.applyOptimisticAdminStatus(memberIdHex: me, isAdmin: false)

        #expect(!viewModel.group.admins.contains(me))
        #expect(viewModel.groupMemberDetails.first { $0.memberIdHex == me }?.isAdmin == false)
        #expect(viewModel.managementState?.isSelfAdmin == false)
        #expect(viewModel.managementState?.requiresSelfDemoteBeforeLeave == false)
        #expect(viewModel.managementState?.canLeave == true)
    }

    @Test func groupMlsRefreshGenerationTracksMembershipInputsOnly() throws {
        let me = hex("11")
        let other = hex("22")
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: group(name: "", admins: [me])
        )
        let initialGeneration = viewModel.groupMlsRefreshGeneration

        viewModel.applyGroupRecord(group(name: "Renamed", admins: [me]))

        #expect(viewModel.groupMlsRefreshGeneration == initialGeneration)

        viewModel.applyGroupRecord(group(name: "Renamed", admins: [me, other]))

        #expect(viewModel.groupMlsRefreshGeneration == initialGeneration + 1)

        viewModel.applyGroupMutation(
            GroupMutationResultFfi(
                summary: SendSummaryFfi(published: 0, messageIds: []),
                details: GroupDetailsFfi(
                    group: group(name: "Renamed", admins: [me, other]),
                    members: [
                        groupMember(memberIdHex: me, isAdmin: true, isSelf: true),
                        groupMember(memberIdHex: other, isAdmin: false, isSelf: false)
                    ]
                ),
                managementState: GroupManagementStateFfi(
                    myAccountIdHex: me,
                    isSelfAdmin: true,
                    isLastAdmin: false,
                    canInvite: true,
                    canLeave: true,
                    requiresSelfDemoteBeforeLeave: false,
                    memberActions: []
                )
            )
        )

        #expect(viewModel.groupMlsRefreshGeneration == initialGeneration + 2)
    }

    @Test func soloGroupLastAdminPointsToDeleteLocalCopyInsteadOfPromotingNonexistentMember() {
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let soloEndable = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            memberActions: [selfAction]
        )

        #expect(GroupManagementPresentation.isSoloMember(state: soloEndable))
        #expect(!GroupManagementPresentation.canLeave(state: soloEndable, fallbackIsLastAdmin: false))
        #expect(GroupManagementPresentation.canDeleteSoloGroup(
            state: soloEndable,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false
        ))
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: soloEndable) == nil)
        #expect(
            GroupManagementPresentation.leaveFooter(state: soloEndable, fallbackIsLastAdmin: false)
                == "You're the only member left. Use Delete Local Copy above to remove this group from this device."
        )
        #expect(
            GroupManagementPresentation.leaveHelpMessage(state: soloEndable, fallbackIsLastAdmin: false)
                == "You're the only member left. Open Group Info and tap Delete Local Copy to remove this group from this device."
        )
    }

    @Test func soloGroupWithoutEndGroupAllowsDirectDeleteWhilePendingDisbandBlocksIt() {
        let cannotDisband = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            canEnableDisbanding: false,
            canDisband: false
        )

        #expect(GroupManagementPresentation.isSoloMember(state: cannotDisband, otherMemberCount: 0))
        #expect(GroupManagementPresentation.canDeleteSoloGroup(
            state: cannotDisband,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false,
            otherMemberCount: 0
        ))
        #expect(
            GroupManagementPresentation.leaveFooter(state: cannotDisband, fallbackIsLastAdmin: false, otherMemberCount: 0)
                == "You're the only member left. Use Delete Local Copy above to remove this group from this device."
        )
        #expect(
            GroupManagementPresentation.leaveHelpMessage(state: cannotDisband, fallbackIsLastAdmin: false, otherMemberCount: 0)
                == "You're the only member left. Open Group Info and tap Delete Local Copy to remove this group from this device."
        )

        let pendingDisband = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            disbandRequest: .pending(requestedAtMs: 1_000)
        )
        #expect(!GroupManagementPresentation.shouldShowEndGroup(state: pendingDisband))
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: pendingDisband,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false,
            otherMemberCount: 0
        ))
        #expect(
            GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: pendingDisband)
                == GroupManagementPresentation.disbandingComposerMessage
        )
        #expect(
            GroupManagementPresentation.leaveFooter(state: pendingDisband, fallbackIsLastAdmin: false, otherMemberCount: 0)
                == GroupManagementPresentation.disbandingComposerMessage
        )
    }

    @Test func pendingLeaveAndUnknownMembershipNeverQualifyForSoloGroupDelete() {
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let pendingLeave = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            leaveRequestPending: true,
            memberActions: [selfAction]
        )
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: pendingLeave,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: .leaving,
            isDisbanding: false
        ))
        #expect(
            GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: pendingLeave)
                == GroupManagementPresentation.leavingGroupComposerMessage
        )

        let unknownMembership = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            memberActions: []
        )
        #expect(!GroupManagementPresentation.isSoloMember(state: unknownMembership, otherMemberCount: nil))
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: unknownMembership,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false,
            otherMemberCount: nil
        ))
        #expect(
            GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: unknownMembership)
                == L10n.string("Leave this group before deleting the local copy.")
        )
        #expect(
            GroupManagementPresentation.leaveFooter(state: unknownMembership, fallbackIsLastAdmin: false, otherMemberCount: nil)
                == "You're the only admin. Make another member an admin before you leave."
        )
        #expect(
            GroupManagementPresentation.leaveHelpMessage(state: unknownMembership, fallbackIsLastAdmin: false, otherMemberCount: nil)
                == "You're the only admin. Make another member an admin before you leave."
        )
    }

    @Test func multiMemberLastAdminRetainsPromotionGuidanceAndBlocksSoloDelete() {
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let otherAction = GroupMemberActionStateFfi(
            memberIdHex: hex("22"),
            isSelf: false,
            isAdmin: false,
            canRemove: true,
            canPromote: true,
            canDemote: false
        )
        let multiMember = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            memberActions: [selfAction, otherAction]
        )

        #expect(!GroupManagementPresentation.isSoloMember(state: multiMember))
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: multiMember,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false
        ))
        #expect(
            GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: multiMember)
                == L10n.string("Leave this group before deleting the local copy.")
        )
        #expect(
            GroupManagementPresentation.leaveFooter(state: multiMember, fallbackIsLastAdmin: false)
                == "You're the only admin. Make another member an admin before you leave."
        )
        #expect(
            GroupManagementPresentation.leaveHelpMessage(state: multiMember, fallbackIsLastAdmin: false)
                == "You're the only admin. Make another member an admin before you leave."
        )
    }

    @Test func otherActiveMemberCountPrefersUpdatedRosterOverStaleManagementActions() {
        let appState = AppState.test()
        let selfAccount = accountSummary("self-account", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label

        let record = group(name: "Growing Group", id: hex("cd"), admins: [hex("11")])
        let conversation = ConversationViewModel(appState: appState, group: record)
        #expect(conversation.otherActiveMemberCount == nil)

        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let soloState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            memberActions: [selfAction]
        )
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: record,
                members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
            ),
            managementState: soloState
        ))
        #expect(conversation.otherActiveMemberCount == 0)

        // Roster fallback refreshes groupMemberDetails while leaving managementState untouched.
        conversation.applyGroupRoster(GroupRosterFfi(
            groupIdHex: record.groupIdHex,
            members: [
                groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true),
                groupMember(memberIdHex: hex("22"), isAdmin: false, isSelf: false),
            ],
            epoch: 2,
            rosterRevision: 2,
            selfMembership: .member,
            memberCount: 2,
            lifecycleState: .stable
        ))
        #expect(conversation.otherActiveMemberCount == 1)
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: conversation.managementState,
            fallbackIsLastAdmin: conversation.isLastAdmin,
            isActiveParticipant: conversation.isActiveParticipant,
            departureStatus: conversation.departureStatus,
            isDisbanding: conversation.isGroupDisbanding,
            otherMemberCount: conversation.otherActiveMemberCount
        ))
        #expect(
            GroupManagementPresentation.leaveFooter(
                state: conversation.managementState,
                fallbackIsLastAdmin: conversation.isLastAdmin,
                otherMemberCount: conversation.otherActiveMemberCount
            ) == "You're the only admin. Make another member an admin before you leave."
        )
    }

    @Test func groupDetailsLeaveSetsSoloGuidanceErrorWithoutCallingMarmot() async {
        let appState = AppState.test()
        let selfAccount = accountSummary("self-account", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label

        let record = group(name: "Solo Group", id: hex("cc"), admins: [hex("11")])
        let conversation = ConversationViewModel(appState: appState, group: record)
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let soloState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            disbandingEnabled: true,
            canDisband: true,
            memberActions: [selfAction]
        )
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: record,
                members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
            ),
            managementState: soloState
        ))

        let model = groupDetailsModel(marmot: GroupDetailsMarmotDouble())
        model.conversation = conversation
        var dismissed = false
        await model.leave(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(conversation.otherActiveMemberCount == 0)
        #expect(model.actionError == "You're the only member left. Use Delete Local Copy above to remove this group from this device.")
    }

    @Test func groupDetailsDeleteLocalRemovesActiveSoloGroupAfterLiveVerification() async {
        let appState = AppState.test()
        let selfAccount = accountSummary("self-account", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label

        let record = group(name: "Legacy Solo Group", id: hex("ce"), admins: [hex("11")])
        let conversation = ConversationViewModel(appState: appState, group: record)
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let soloState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            canEnableDisbanding: false,
            canDisband: false,
            memberActions: [selfAction]
        )
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: record,
                members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
            ),
            managementState: soloState
        ))

        let marmot = GroupDetailsMarmotDouble()
        var verifiedRequests: [(String, String)] = []
        var deleteRequests: [(String, String)] = []
        marmot.groupManagementState = { accountRef, groupIdHex in
            verifiedRequests.append((accountRef, groupIdHex))
            return soloState
        }
        marmot.deleteGroupLocal = { accountRef, groupIdHex in
            deleteRequests.append((accountRef, groupIdHex))
            return true
        }

        let model = groupDetailsModel(marmot: marmot)
        model.conversation = conversation
        var deletedIds: [String] = []
        var dismissed = false
        model.onGroupDeleted = { deletedIds.append($0) }

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(verifiedRequests.count == 1)
        #expect(verifiedRequests.first?.0 == selfAccount.label)
        #expect(verifiedRequests.first?.1 == record.groupIdHex)
        #expect(deleteRequests.count == 1)
        #expect(deleteRequests.first?.0 == selfAccount.label)
        #expect(deleteRequests.first?.1 == record.groupIdHex)
        #expect(deletedIds == [record.groupIdHex])
        #expect(dismissed)
        #expect(model.actionError == nil)
    }

    @Test func groupDetailsDeleteLocalRefusesWhenLiveStateShowsAnotherMemberJoinedOrLeavePending() async {
        let appState = AppState.test()
        let selfAccount = accountSummary("self-account", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label

        let record = group(name: "Stale Solo Group", id: hex("cf"), admins: [hex("11")])
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let otherAction = GroupMemberActionStateFfi(
            memberIdHex: hex("22"),
            isSelf: false,
            isAdmin: false,
            canRemove: true,
            canPromote: true,
            canDemote: false
        )
        let soloState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            memberActions: [selfAction]
        )
        let makeSoloConversation: () -> ConversationViewModel = {
            let conversation = ConversationViewModel(appState: appState, group: record)
            conversation.applyGroupMutation(GroupMutationResultFfi(
                summary: SendSummaryFfi(published: 0, messageIds: []),
                details: GroupDetailsFfi(
                    group: record,
                    members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
                ),
                managementState: soloState
            ))
            return conversation
        }

        // 1. Another member joined before delete ran: refused and cached UI immediately leaves solo state.
        let joinedConversation = makeSoloConversation()
        let joinedState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            memberActions: [selfAction, otherAction]
        )
        let marmot = GroupDetailsMarmotDouble()
        marmot.groupManagementState = { _, _ in joinedState }
        // deleteGroupLocal remains unset so any call fails the test.
        let model = groupDetailsModel(marmot: marmot)
        model.conversation = joinedConversation
        var dismissed = false

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(model.actionError == L10n.string("Leave this group before deleting the local copy."))
        #expect(joinedConversation.otherActiveMemberCount == 1)
        #expect(!GroupManagementPresentation.canDeleteSoloGroup(
            state: joinedConversation.managementState,
            fallbackIsLastAdmin: joinedConversation.isLastAdmin,
            isActiveParticipant: joinedConversation.isActiveParticipant,
            departureStatus: joinedConversation.departureStatus,
            isDisbanding: joinedConversation.isGroupDisbanding,
            otherMemberCount: joinedConversation.otherActiveMemberCount
        ))
        #expect(
            GroupManagementPresentation.leaveFooter(
                state: joinedConversation.managementState,
                fallbackIsLastAdmin: joinedConversation.isLastAdmin,
                otherMemberCount: joinedConversation.otherActiveMemberCount
            ) == "You're the only admin. Make another member an admin before you leave."
        )

        // 2. Pending leave arrived before delete ran: refused and conversation reflects leaving status.
        let pendingConversation = makeSoloConversation()
        let pendingLeaveState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            leaveRequestPending: true,
            memberActions: [selfAction]
        )
        marmot.groupManagementState = { _, _ in pendingLeaveState }
        model.conversation = pendingConversation

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(model.actionError == GroupManagementPresentation.leavingGroupComposerMessage)
        #expect(pendingConversation.departureStatus == .leaving)

        // 3. Membership became unknown before delete ran: refused and solo count clears to nil.
        let unknownConversation = makeSoloConversation()
        let unknownState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            memberActions: []
        )
        marmot.groupManagementState = { _, _ in unknownState }
        model.conversation = unknownConversation

        await model.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(model.actionError == L10n.string("Leave this group before deleting the local copy."))
        #expect(unknownConversation.otherActiveMemberCount == nil)

        // 4. Transitional MLS lifecycle states (.merging, .recovering) block solo delete while .pendingPublish stays reachable.
        for transientLifecycle in [GroupLifecycleStateFfi.merging, .recovering] {
            let transientState = managementState(
                isSelfAdmin: true,
                isLastAdmin: true,
                canLeave: false,
                requiresSelfDemoteBeforeLeave: true,
                lifecycleState: transientLifecycle,
                memberActions: [selfAction]
            )
            #expect(!GroupManagementPresentation.canDeleteSoloGroup(
                state: transientState,
                fallbackIsLastAdmin: false,
                isActiveParticipant: true,
                departureStatus: nil,
                isDisbanding: false
            ))
            #expect(
                GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: transientState)
                    == L10n.string("Leave this group before deleting the local copy.")
            )
        }
        let pendingPublishSolo = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            lifecycleState: .pendingPublish,
            memberActions: [selfAction]
        )
        #expect(GroupManagementPresentation.canDeleteSoloGroup(
            state: pendingPublishSolo,
            fallbackIsLastAdmin: false,
            isActiveParticipant: true,
            departureStatus: nil,
            isDisbanding: false
        ))
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: pendingPublishSolo) == nil)
    }

    @Test func groupDetailsDeleteLocalHandlesAccountChangesMultiMemberAndUnrecoverableGroups() async {
        let appState = AppState.test()
        let firstAccount = accountSummary("account-1", byte: "11")
        let secondAccount = accountSummary("account-2", byte: "22")
        appState.accountStore.accounts = [firstAccount, secondAccount]
        appState.activeAccountRef = firstAccount.label

        let record = group(name: "Solo Group", id: hex("d0"), admins: [hex("11")])
        let conversation = ConversationViewModel(appState: appState, group: record)
        let selfAction = GroupMemberActionStateFfi(
            memberIdHex: hex("11"),
            isSelf: true,
            isAdmin: true,
            canRemove: false,
            canPromote: false,
            canDemote: false
        )
        let soloState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            memberActions: [selfAction]
        )
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: record,
                members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
            ),
            managementState: soloState
        ))

        // Account switches while live state verification is in flight: must not call deleteGroupLocal or dismiss.
        let accountSwitchMarmot = GroupDetailsMarmotDouble()
        accountSwitchMarmot.groupManagementState = { _, _ in
            appState.activeAccountRef = secondAccount.label
            return soloState
        }
        let accountSwitchModel = groupDetailsModel(marmot: accountSwitchMarmot)
        accountSwitchModel.conversation = conversation
        var dismissed = false
        var deletedIds: [String] = []
        accountSwitchModel.onGroupDeleted = { deletedIds.append($0) }

        await accountSwitchModel.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(deletedIds.isEmpty)
        #expect(accountSwitchModel.actionError == nil)

        // Account switches while deleteGroupLocal is in flight: must not dismiss or invoke onGroupDeleted.
        appState.activeAccountRef = firstAccount.label
        let postDeleteSwitchMarmot = GroupDetailsMarmotDouble()
        postDeleteSwitchMarmot.groupManagementState = { _, _ in soloState }
        postDeleteSwitchMarmot.deleteGroupLocal = { _, _ in
            appState.activeAccountRef = secondAccount.label
            return true
        }
        let postDeleteSwitchModel = groupDetailsModel(marmot: postDeleteSwitchMarmot)
        postDeleteSwitchModel.conversation = conversation
        postDeleteSwitchModel.onGroupDeleted = { deletedIds.append($0) }

        await postDeleteSwitchModel.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(deletedIds.isEmpty)
        #expect(postDeleteSwitchModel.actionError == nil)

        // Account switches before a verification failure completes: must not surface an error on the new account.
        appState.activeAccountRef = firstAccount.label
        appState.dismissToast()
        let failedAfterSwitchMarmot = GroupDetailsMarmotDouble()
        failedAfterSwitchMarmot.groupManagementState = { _, _ in
            appState.activeAccountRef = secondAccount.label
            throw MarmotKitError.StorageClosed(details: "closed")
        }
        let failedAfterSwitchModel = groupDetailsModel(marmot: failedAfterSwitchMarmot)
        failedAfterSwitchModel.conversation = conversation

        await failedAfterSwitchModel.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(failedAfterSwitchModel.actionError == nil)
        #expect(appState.activeToast == nil)

        appState.activeAccountRef = firstAccount.label

        // Multi-member last admin is refused locally without touching MDK.
        let multiRecord = group(name: "Team Group", id: hex("d1"), admins: [hex("11")])
        let multiConversation = ConversationViewModel(appState: appState, group: multiRecord)
        let otherAction = GroupMemberActionStateFfi(
            memberIdHex: hex("22"),
            isSelf: false,
            isAdmin: false,
            canRemove: true,
            canPromote: true,
            canDemote: false
        )
        let multiState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            requiresSelfDemoteBeforeLeave: true,
            memberActions: [selfAction, otherAction]
        )
        multiConversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: multiRecord,
                members: [
                    groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true),
                    groupMember(memberIdHex: hex("22"), isAdmin: false, isSelf: false),
                ]
            ),
            managementState: multiState
        ))
        let multiModel = groupDetailsModel(marmot: GroupDetailsMarmotDouble())
        multiModel.conversation = multiConversation
        await multiModel.deleteLocal(using: appState, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(multiModel.actionError == L10n.string("Leave this group before deleting the local copy."))

        // Unrecoverable multi-member groups stay locally deletable without a solo check.
        var unrecoverableRecord = group(name: "Broken Group", id: hex("d2"), admins: [hex("11")])
        unrecoverableRecord.unrecoverable = true
        let unrecoverableConversation = ConversationViewModel(appState: appState, group: unrecoverableRecord)
        let unrecoverableState = managementState(
            isSelfAdmin: true,
            isLastAdmin: true,
            canLeave: false,
            lifecycleState: .unrecoverable,
            memberActions: [selfAction, otherAction]
        )
        unrecoverableConversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 0, messageIds: []),
            details: GroupDetailsFfi(
                group: unrecoverableRecord,
                members: [
                    groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true),
                    groupMember(memberIdHex: hex("22"), isAdmin: false, isSelf: false),
                ]
            ),
            managementState: unrecoverableState
        ))
        let unrecoverableMarmot = GroupDetailsMarmotDouble()
        var unrecoverableDeleted = false
        unrecoverableMarmot.deleteGroupLocal = { _, _ in
            unrecoverableDeleted = true
            return true
        }
        let unrecoverableModel = groupDetailsModel(marmot: unrecoverableMarmot)
        unrecoverableModel.conversation = unrecoverableConversation
        var unrecoverableDismissed = false
        await unrecoverableModel.deleteLocal(using: appState, dismiss: { unrecoverableDismissed = true })

        #expect(unrecoverableDeleted)
        #expect(unrecoverableDismissed)
        #expect(unrecoverableModel.actionError == nil)

        // Already disbanded/reinitialized/unrecoverable/removed live state allows local delete.
        let disbanded = managementState(isSelfAdmin: false, isLastAdmin: false, lifecycleState: .disbanded)
        let reinitialized = managementState(isSelfAdmin: false, isLastAdmin: false, lifecycleState: .reinitialized)
        let removed = managementState(
            isSelfAdmin: false,
            isLastAdmin: false,
            canLeave: false,
            memberActions: [otherAction]
        )
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: disbanded) == nil)
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: reinitialized) == nil)
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: unrecoverableState) == nil)
        #expect(GroupManagementPresentation.activeLocalDeleteRefusalMessage(liveState: removed) == nil)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func groupDetailsDeleteLocalHandlesSameAccountRuntimeRestartBeforeAndAfterCommit() async throws {
        try await withTestClient { client in
            let appState = AppState.test(
                client: client,
                runtimeClientFactory: { _, _, _, _ in client },
                runtimeStarter: { _ in },
                runtimeCloser: { _ in }
            )
            let primary = accountSummary("account-1", byte: "11")
            appState.setPhase(.onboarding)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label

            let record = group(name: "Solo Group", id: hex("d3"), admins: [hex("11")])
            let selfAction = GroupMemberActionStateFfi(
                memberIdHex: hex("11"),
                isSelf: true,
                isAdmin: true,
                canRemove: false,
                canPromote: false,
                canDemote: false
            )
            let soloState = managementState(
                isSelfAdmin: true,
                isLastAdmin: true,
                canLeave: false,
                requiresSelfDemoteBeforeLeave: true,
                memberActions: [selfAction]
            )

            let makeSoloConversation: () -> ConversationViewModel = {
                let conversation = ConversationViewModel(appState: appState, group: record)
                conversation.applyGroupMutation(GroupMutationResultFfi(
                    summary: SendSummaryFfi(published: 0, messageIds: []),
                    details: GroupDetailsFfi(
                        group: record,
                        members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)]
                    ),
                    managementState: soloState
                ))
                return conversation
            }

            // 1. Runtime restarts while live verification is in flight: must abort before deleteGroupLocal.
            let preDeleteGeneration = appState.runtimeGeneration
            let preDeleteCheckpoint = AsyncTestCheckpoint()
            let preDeleteMarmot = GroupDetailsMarmotDouble()
            preDeleteMarmot.groupManagementState = { _, _ in
                await preDeleteCheckpoint.pause()
                return soloState
            }
            // deleteGroupLocal remains unset so calling it fails the test.
            let preDeleteModel = groupDetailsModel(marmot: preDeleteMarmot)
            preDeleteModel.conversation = makeSoloConversation()
            var preDeleteDismissed = false
            var preDeletedIds: [String] = []
            preDeleteModel.onGroupDeleted = { preDeletedIds.append($0) }

            let preDeleteTask = Task {
                await preDeleteModel.deleteLocal(using: appState, dismiss: { preDeleteDismissed = true })
            }
            await preDeleteCheckpoint.waitUntilPaused()
            await appState.runtimeLifecycle.startRuntimeSuspension().value
            await appState.runtimeLifecycle.startForegroundActivation().value
            #expect(appState.runtimeGeneration > preDeleteGeneration)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label
            await preDeleteCheckpoint.release()
            await preDeleteTask.value

            #expect(!preDeleteDismissed)
            #expect(preDeletedIds.isEmpty)
            #expect(preDeleteModel.actionError == nil)

            // 2. Runtime restarts while deleteGroupLocal is committing on the same account:
            // once deleteGroupLocal succeeds, dismiss() and onGroupDeleted must still run.
            let postDeleteGeneration = appState.runtimeGeneration
            let postDeleteCheckpoint = AsyncTestCheckpoint()
            let postDeleteMarmot = GroupDetailsMarmotDouble()
            postDeleteMarmot.groupManagementState = { _, _ in soloState }
            postDeleteMarmot.deleteGroupLocal = { _, _ in
                await postDeleteCheckpoint.pause()
                return true
            }
            let postDeleteModel = groupDetailsModel(marmot: postDeleteMarmot)
            postDeleteModel.conversation = makeSoloConversation()
            var postDeleteDismissed = false
            var postDeletedIds: [String] = []
            postDeleteModel.onGroupDeleted = { postDeletedIds.append($0) }

            let postDeleteTask = Task {
                await postDeleteModel.deleteLocal(using: appState, dismiss: { postDeleteDismissed = true })
            }
            await postDeleteCheckpoint.waitUntilPaused()
            await appState.runtimeLifecycle.startRuntimeSuspension().value
            await appState.runtimeLifecycle.startForegroundActivation().value
            #expect(appState.runtimeGeneration > postDeleteGeneration)
            appState.accountStore.accounts = [primary]
            appState.activeAccountRef = primary.label
            await postDeleteCheckpoint.release()
            await postDeleteTask.value

            #expect(postDeleteDismissed)
            #expect(postDeletedIds == [record.groupIdHex])
            #expect(postDeleteModel.actionError == nil)
        }
    }
}
