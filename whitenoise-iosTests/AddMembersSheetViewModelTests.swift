import MarmotKit
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct AddMembersSheetViewModelTests {
    @Test func finalInviteFailurePreservesSelectionAndAllowsRetryAfterPrewarm() async {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        model.selection.add(alice)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        var iterator = stream.makeAsyncIterator()
        model.scheduleMemberKeyPackagePrewarm(debounce: .zero) { _ in continuation.yield(()) }
        _ = await iterator.next()
        continuation.finish()
        defer { model.cancelMemberKeyPackagePrewarm() }
        var dismissed = false
        await model.invite(onSubmit: { _ in
            throw MarmotKitError.Runtime(details: "recipient KeyPackage incompatible")
        }, dismiss: { dismissed = true })
        #expect(!dismissed)
        #expect(!model.isInviting)
        #expect(model.error == "Recipient KeyPackage incompatible")
        #expect(model.selection.memberRefs == [alice.memberRef])

        await model.invite(onSubmit: { submission in
            #expect(submission == GroupInviteSubmission(memberRefs: [alice.memberRef], initialAdminRefs: []))
        }, dismiss: { dismissed = true })
        #expect(dismissed)
        #expect(model.error == nil)
    }

    @Test func inviteRolesDefaultToMemberTrackAdminSelectionsAndResetOnRemoval() {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        let bob = member(hexByte: "bb", npub: "npub1bob")
        let carol = member(hexByte: "cc", npub: "npub1carol")

        model.selection.add(alice)
        model.selection.add(bob)
        #expect(model.role(for: alice.accountIdHex) == .member)
        #expect(model.role(for: bob.accountIdHex) == .member)
        #expect(!model.hasSelectedAdmin)

        // Unselected accounts cannot be granted admin role.
        model.setRole(.admin, for: carol.accountIdHex)
        #expect(model.role(for: carol.accountIdHex) == .member)

        model.beginReview()
        #expect(model.isReviewing)

        model.setRole(.admin, for: alice.accountIdHex)
        #expect(model.role(for: alice.accountIdHex) == .admin)
        #expect(model.role(for: bob.accountIdHex) == .member)
        #expect(model.hasSelectedAdmin)
        #expect(model.submission == GroupInviteSubmission(
            memberRefs: [alice.memberRef, bob.memberRef],
            initialAdminRefs: [alice.memberRef]
        ))

        // Removing an admin invitee clears their role; re-adding starts back at Member.
        #expect(model.remove(accountIdHex: alice.accountIdHex))
        #expect(model.isReviewing)
        #expect(model.role(for: alice.accountIdHex) == .member)
        model.selection.add(alice)
        #expect(model.role(for: alice.accountIdHex) == .member)

        // Removing every invitee exits the review step cleanly.
        #expect(model.remove(accountIdHex: alice.accountIdHex))
        #expect(model.remove(accountIdHex: bob.accountIdHex))
        #expect(!model.isReviewing)
    }

    @Test func repeatedRemovalKeepsRemainingInviteeRoleObserversQuiet() {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        let bob = member(hexByte: "bb", npub: "npub1bob")
        model.selection.add(alice)
        model.selection.add(bob)
        model.setRole(.admin, for: bob.accountIdHex)
        model.beginReview()
        #expect(model.remove(accountIdHex: alice.accountIdHex))

        let changed = Mutex(false)
        withObservationTracking {
            _ = model.role(for: bob.accountIdHex)
        } onChange: {
            changed.withLock { $0 = true }
        }

        #expect(!model.remove(accountIdHex: alice.accountIdHex))
        #expect(!changed.withLock { $0 })
        #expect(model.isReviewing)
        #expect(model.role(for: bob.accountIdHex) == .admin)

        #expect(model.remove(accountIdHex: bob.accountIdHex))
        #expect(changed.withLock { $0 })
        #expect(!model.isReviewing)
    }

    @Test func inviteFailurePreservesConfirmedRolesThroughRetry() async {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        let bob = member(hexByte: "bb", npub: "npub1bob")
        model.selection.add(alice)
        model.selection.add(bob)
        model.beginReview()
        model.setRole(.admin, for: alice.accountIdHex)

        var submissions: [GroupInviteSubmission] = []
        var dismissed = false
        await model.invite(onSubmit: { submission in
            submissions.append(submission)
            throw GroupChangeAdvisoryDeclined(advisory: .catchingUp)
        }, dismiss: { dismissed = true })

        #expect(!dismissed)
        #expect(model.isReviewing)
        #expect(model.role(for: alice.accountIdHex) == .admin)
        #expect(model.role(for: bob.accountIdHex) == .member)

        await model.invite(onSubmit: { submission in
            submissions.append(submission)
        }, dismiss: { dismissed = true })

        #expect(dismissed)
        #expect(submissions == [
            GroupInviteSubmission(memberRefs: [alice.memberRef, bob.memberRef], initialAdminRefs: [alice.memberRef]),
            GroupInviteSubmission(memberRefs: [alice.memberRef, bob.memberRef], initialAdminRefs: [alice.memberRef]),
        ])
    }

    @Test func groupDetailsInviteForwardsInitialAdminsAndBlocksDemotedAdmin() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account"
        let groupRecord = group(name: "Core", id: hex("11"))
        let conversation = ConversationViewModel(appState: appState, group: groupRecord)
        let adminState = managementState(isSelfAdmin: true, isLastAdmin: false)
        conversation.applyGroupMutation(GroupMutationResultFfi(
            summary: SendSummaryFfi(published: 1, messageIds: []),
            details: GroupDetailsFfi(group: groupRecord, members: []),
            managementState: adminState
        ))

        let marmot = GroupDetailsMarmotDouble()
        var recordedCalls: [(members: [String], admins: [String])] = []
        marmot.inviteMembers = { _, _, memberRefs, initialAdminRefs in
            recordedCalls.append((memberRefs, initialAdminRefs))
            return GroupInviteResultFfi(
                invite: InviteMembersResultFfi(
                    summary: SendSummaryFfi(published: 1, messageIds: []),
                    memberOutcomes: []
                ),
                details: GroupDetailsFfi(group: groupRecord, members: []),
                managementState: adminState
            )
        }
        let detailsModel = groupDetailsModel(marmot: marmot)
        detailsModel.conversation = conversation

        let submission = GroupInviteSubmission(
            memberRefs: ["npub1alice", "npub1bob"],
            initialAdminRefs: ["npub1alice"]
        )
        try await detailsModel.invite(submission, using: appState)
        #expect(recordedCalls.count == 1)
        #expect(recordedCalls[0].members == ["npub1alice", "npub1bob"])
        #expect(recordedCalls[0].admins == ["npub1alice"])

        // Live admin demotion while an invite is in flight keeps the sheet pinned until the action ends,
        // then dismisses it automatically once membershipActionInFlight clears.
        detailsModel.showAddMembers = true
        let demotedState = managementState(isSelfAdmin: false, isLastAdmin: false)
        marmot.inviteMembers = { _, _, _, _ in
            conversation.applyGroupMutation(GroupMutationResultFfi(
                summary: SendSummaryFfi(published: 1, messageIds: []),
                details: GroupDetailsFfi(group: groupRecord, members: []),
                managementState: demotedState
            ))
            detailsModel.reconcileInviteAccess()
            #expect(detailsModel.showAddMembers)
            throw MarmotKitError.Runtime(details: "relay refused")
        }
        await #expect(throws: MarmotKitError.self) {
            try await detailsModel.invite(submission, using: appState)
        }
        #expect(!detailsModel.showAddMembers)

        // Subsequent submissions while demoted are blocked before reaching MDK.
        await #expect(throws: MarmotKitError.NotGroupAdmin(groupIdHex: groupRecord.groupIdHex)) {
            try await detailsModel.invite(submission, using: appState)
        }
        #expect(recordedCalls.count == 1)
    }

    @Test func addToGroupInviteAppliesSelectedRoleAndRevalidatesAdminPermission() async throws {
        let appState = AppState.test()
        let prompter = GroupChangeAdvisoryPrompter()
        let groupRecord = group(name: "Design", id: hex("22"))
        var canInvite = true
        var recorded: [(member: String, admins: [String])] = []

        let calls = AddToGroupInviteCalls(
            canInvite: { _, _, _ in canInvite },
            invite: { _, _, _, memberRef, initialAdminRefs in
                recorded.append((memberRef, initialAdminRefs))
                return GroupInviteResultFfi(
                    invite: InviteMembersResultFfi(
                        summary: SendSummaryFfi(published: 1, messageIds: []),
                        memberOutcomes: []
                    ),
                    details: GroupDetailsFfi(group: groupRecord, members: []),
                    managementState: managementState(isSelfAdmin: true, isLastAdmin: false)
                )
            }
        )

        appState.activeAccountRef = "account"
        _ = try await AddToGroupInviteCalls.perform(
            accountRef: "account",
            groupIdHex: groupRecord.groupIdHex,
            contactNpub: "npub1bob",
            role: .member,
            prompter: prompter,
            using: appState,
            calls: calls
        )
        _ = try await AddToGroupInviteCalls.perform(
            accountRef: "account",
            groupIdHex: groupRecord.groupIdHex,
            contactNpub: "npub1alice",
            role: .admin,
            prompter: prompter,
            using: appState,
            calls: calls
        )
        #expect(recorded.count == 2)
        #expect(recorded[0].member == "npub1bob" && recorded[0].admins.isEmpty)
        #expect(recorded[1].member == "npub1alice" && recorded[1].admins == ["npub1alice"])

        canInvite = false
        await #expect(throws: MarmotKitError.NotGroupAdmin(groupIdHex: groupRecord.groupIdHex)) {
            _ = try await AddToGroupInviteCalls.perform(
                accountRef: "account",
                groupIdHex: groupRecord.groupIdHex,
                contactNpub: "npub1carol",
                role: .admin,
                prompter: prompter,
                using: appState,
                calls: calls
            )
        }
        #expect(recorded.count == 2)

        // Switching accounts while canInvite is in flight must abort before calling invite.
        let switchingCalls = AddToGroupInviteCalls(
            canInvite: { state, _, _ in
                state.activeAccountRef = "other-account"
                return true
            },
            invite: calls.invite
        )
        await #expect(throws: CancellationError.self) {
            _ = try await AddToGroupInviteCalls.perform(
                accountRef: "account",
                groupIdHex: groupRecord.groupIdHex,
                contactNpub: "npub1dave",
                role: .admin,
                prompter: prompter,
                using: appState,
                calls: switchingCalls
            )
        }
        #expect(recorded.count == 2)
    }

    @Test func addToGroupReviewReloadsAfterRuntimeRestartAndPopsRemovedGroup() async throws {
        let appState = AppState.test(
            runtimeClientFactory: { _, _, _, _ in throw CancellationError() },
            runtimeStarter: { _ in },
            runtimeCloser: { _ in }
        )
        appState.setPhase(.ready)
        appState.activeAccountRef = "account"
        let groupRecord = group(name: "Design", id: hex("33"))
        let sharedGroup = SharedGroupsProjection.SharedGroup(
            groupIdHex: groupRecord.groupIdHex,
            title: "Design",
            avatar: ChatAvatar(groupIdHex: groupRecord.groupIdHex, seed: groupRecord.groupIdHex),
            memberCount: 3,
            isDirectMessage: false
        )
        var inviteCount = 0
        let inviteCalls = AddToGroupInviteCalls(
            canInvite: { _, _, _ in true },
            invite: { _, _, _, _, _ in
                inviteCount += 1
                return GroupInviteResultFfi(
                    invite: InviteMembersResultFfi(
                        summary: SendSummaryFfi(published: 1, messageIds: []),
                        memberOutcomes: []
                    ),
                    details: GroupDetailsFfi(group: groupRecord, members: []),
                    managementState: managementState(isSelfAdmin: true, isLastAdmin: false)
                )
            }
        )
        let harnessModel = AddToGroupReviewHarnessModel(groups: [sharedGroup])
        let host = UIHostingController(
            rootView: AddToGroupReviewHarnessView(model: harnessModel, inviteCalls: inviteCalls)
                .environment(appState)
        )
        try await withHostedWindow(host) { window in
            try await eventually {
                window.layoutIfNeeded()
                return harnessModel.reloadCount == 1
            }

            let collectionView = try #require(findFirst(UICollectionView.self, in: window))
            try await eventually {
                window.layoutIfNeeded()
                return collectionView.numberOfSections > 0 && collectionView.numberOfItems(inSection: 0) == 1
            }
            let firstCell = try #require(collectionView.cellForItem(at: IndexPath(item: 0, section: 0)))
            #expect(activateAccessibilityElement(in: firstCell))

            let navigationController = try #require(findFirst(UINavigationController.self, in: host))
            try await eventually {
                window.layoutIfNeeded()
                return navigationController.viewControllers.count == 2
            }

            // Simulate backgrounding and foregrounding while Review Invite is pushed so reloadKey changes.
            appState.setAppSceneActive(false)
            try await eventually {
                window.layoutIfNeeded()
                return harnessModel.reloadCount >= 2
            }
            let countAfterBackground = harnessModel.reloadCount
            appState.setAppSceneActive(true)
            try await eventually {
                window.layoutIfNeeded()
                return harnessModel.reloadCount > countAfterBackground
            }
            #expect(navigationController.viewControllers.count == 2)

            // If the refreshed list no longer contains the group (e.g. viewer lost admin rights),
            // Review Invite pops back to the picker automatically.
            harnessModel.groups = []
            try await eventually {
                window.layoutIfNeeded()
                return navigationController.viewControllers.count == 1
            }

            // Re-enter Review Invite, cycle background/foreground again, and confirm Invite executes
            // (verifying both the toolbar button and guard !isRefreshing recovered after resume).
            harnessModel.groups = [sharedGroup]
            try await eventually {
                window.layoutIfNeeded()
                return collectionView.numberOfSections > 0 && collectionView.numberOfItems(inSection: 0) == 1
            }
            let restoredCell = try #require(collectionView.cellForItem(at: IndexPath(item: 0, section: 0)))
            #expect(activateAccessibilityElement(in: restoredCell))
            try await eventually {
                window.layoutIfNeeded()
                return navigationController.viewControllers.count == 2
            }
            let countBeforeSecondCycle = harnessModel.reloadCount
            appState.setAppSceneActive(false)
            try await eventually {
                window.layoutIfNeeded()
                return harnessModel.reloadCount > countBeforeSecondCycle
            }
            let countAfterSecondBackground = harnessModel.reloadCount
            appState.setAppSceneActive(true)
            try await eventually {
                window.layoutIfNeeded()
                return harnessModel.reloadCount > countAfterSecondBackground
            }
            let inviteLabel = L10n.string("Invite")
            try await eventually {
                window.layoutIfNeeded()
                guard let inviteElement = findAccessibilityElement(
                    labeled: inviteLabel,
                    in: navigationController.navigationBar
                ) else {
                    return false
                }
                return !inviteElement.accessibilityTraits.contains(.notEnabled)
            }
            let inviteElement = try #require(
                findAccessibilityElement(labeled: inviteLabel, in: navigationController.navigationBar)
            )
            #expect(inviteElement.accessibilityActivate())
            try await eventually {
                window.layoutIfNeeded()
                return inviteCount == 1
            }
        }
    }

    private func findAccessibilityElement(labeled label: String, in object: Any) -> NSObject? {
        if let element = object as? NSObject, element.accessibilityLabel == label {
            return element
        }
        if let container = object as? NSObject, let children = container.accessibilityElements {
            for child in children {
                if let match = findAccessibilityElement(labeled: label, in: child) {
                    return match
                }
            }
        }
        if let view = object as? UIView {
            for subview in view.subviews {
                if let match = findAccessibilityElement(labeled: label, in: subview) {
                    return match
                }
            }
        }
        return nil
    }

    private func activateAccessibilityElement(in object: Any) -> Bool {
        if let element = object as? NSObject, element.accessibilityActivate() {
            return true
        }
        if let container = object as? NSObject, let children = container.accessibilityElements {
            for child in children where activateAccessibilityElement(in: child) {
                return true
            }
        }
        if let view = object as? UIView {
            for subview in view.subviews where activateAccessibilityElement(in: subview) {
                return true
            }
        }
        return false
    }

    private func findFirst<V: UIView>(_ type: V.Type, in root: UIView) -> V? {
        if let match = root as? V { return match }
        for subview in root.subviews {
            if let match = findFirst(type, in: subview) { return match }
        }
        return nil
    }

    private func findFirst<VC: UIViewController>(_ type: VC.Type, in root: UIViewController) -> VC? {
        if let match = root as? VC { return match }
        for child in root.children {
            if let match = findFirst(type, in: child) { return match }
        }
        return nil
    }

    @Test func keyPackagePrewarmCoalescesRapidSelectionChanges() async {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        let bob = member(hexByte: "bb", npub: "npub1bob")
        let (stream, continuation) = AsyncStream<[String]>.makeStream()
        var iterator = stream.makeAsyncIterator()

        model.selection.add(alice)
        model.scheduleMemberKeyPackagePrewarm(debounce: .seconds(60)) { refs in
            continuation.yield(refs)
        }
        model.selection.add(bob)
        model.scheduleMemberKeyPackagePrewarm(debounce: .zero) { refs in
            continuation.yield(refs)
        }

        let warmedRefs = await iterator.next()
        continuation.finish()
        model.cancelMemberKeyPackagePrewarm()

        #expect(warmedRefs == [alice.memberRef, bob.memberRef])
    }

    @Test func clearingSelectionCancelsPendingKeyPackagePrewarm() async {
        let model = AddMembersSheetViewModel()
        let alice = member(hexByte: "aa", npub: "npub1alice")
        var didPrewarm = false

        model.selection.add(alice)
        model.scheduleMemberKeyPackagePrewarm(debounce: .seconds(60)) { _ in
            didPrewarm = true
        }
        model.remove(accountIdHex: alice.accountIdHex)
        model.scheduleMemberKeyPackagePrewarm(debounce: .zero) { _ in
            didPrewarm = true
        }
        await Task.yield()

        #expect(!didPrewarm)
    }

    private func member(hexByte: String, npub: String) -> MemberRefFfi {
        MemberRefFfi(
            memberRef: npub,
            accountIdHex: String(repeating: hexByte, count: 32),
            npub: npub
        )
    }

    @Test func namedGroupsCanBeCreatedWithoutInvitees() {
        #expect(AddMembersPresentation.canCreate(
            stagedCount: 0,
            hasUsableName: true,
            isCreating: false,
            hasActiveAccount: true
        ))
        #expect(!AddMembersPresentation.canCreate(
            stagedCount: 0,
            hasUsableName: false,
            isCreating: false,
            hasActiveAccount: true
        ))
        #expect(AddMembersPresentation.canCreate(
            stagedCount: 1,
            hasUsableName: false,
            isCreating: false,
            hasActiveAccount: true
        ))
        #expect(!AddMembersPresentation.canInvite(stagedCount: 0, isInviting: false))
    }
}

@MainActor
@Observable
private final class AddToGroupReviewHarnessModel {
    var groups: [SharedGroupsProjection.SharedGroup]
    var reloadCount = 0

    init(groups: [SharedGroupsProjection.SharedGroup]) {
        self.groups = groups
    }
}

private struct AddToGroupReviewHarnessView: View {
    let model: AddToGroupReviewHarnessModel
    let inviteCalls: AddToGroupInviteCalls

    var body: some View {
        AddToGroupSheet(
            contactNpub: "npub1alice",
            contactName: "Alice",
            groups: model.groups,
            onReload: { model.reloadCount += 1 },
            inviteCalls: inviteCalls
        )
    }
}
