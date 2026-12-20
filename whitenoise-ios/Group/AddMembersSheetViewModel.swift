import Foundation
import MarmotKit

/// Role assigned to an invitee when adding members to an existing group.
/// Member is always the safe default; Admin grants initial admin privileges
/// atomically through MDK's `inviteMembersDetailedWithInitialAdmins`.
nonisolated enum GroupInviteRole: String, CaseIterable, Hashable, Sendable {
    case member
    case admin

    var label: String {
        switch self {
        case .member: return L10n.string("Member")
        case .admin: return L10n.string("Admin")
        }
    }
}

/// Confirmed invite payload carrying every requested invitee alongside the
/// strict subset granted initial admin privileges.
nonisolated struct GroupInviteSubmission: Equatable, Sendable {
    let memberRefs: [String]
    let initialAdminRefs: [String]

    init(memberRefs: [String], initialAdminRefs: [String] = []) {
        self.memberRefs = memberRefs
        self.initialAdminRefs = initialAdminRefs
    }
}

/// Screen store for `AddMembersSheet`: the people directory, the search
/// query, the multi-select, per-invitee roles, review step, and invite submission.
@MainActor
@Observable
final class AddMembersSheetViewModel {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    let directory = RecipientDirectory()
    let query = RecipientQueryModel()
    let userSearch = RecipientUserSearch()
    let selection = RecipientSelection()
    private(set) var rolesByAccountId: [String: GroupInviteRole] = [:]
    var isReviewing = false
    var isInviting = false
    var error: String?
    @ObservationIgnored private let keyPackagePrewarmer = MemberKeyPackagePrewarmer()
    @ObservationIgnored private let browseCache = RecipientBrowseCache()

    func browseResults(excludedAccountIds: Set<String>) -> [RecipientCandidate] {
        browseCache.results(
            directory: directory,
            query: query.text,
            excludedAccountIds: excludedAccountIds,
            userSearch: userSearch
        )
    }

    func role(for accountIdHex: String) -> GroupInviteRole {
        rolesByAccountId[accountIdHex.lowercased()] ?? .member
    }

    func setRole(_ role: GroupInviteRole, for accountIdHex: String) {
        let normalized = accountIdHex.lowercased()
        guard selection.isSelected(accountIdHex: normalized) else { return }
        if role == .member {
            rolesByAccountId.removeValue(forKey: normalized)
        } else {
            rolesByAccountId[normalized] = role
        }
    }

    var hasSelectedAdmin: Bool {
        selection.members.contains { role(for: $0.accountIdHex) == .admin }
    }

    var submission: GroupInviteSubmission {
        let members = selection.members
        return GroupInviteSubmission(
            memberRefs: members.map(\.memberRef),
            initialAdminRefs: members
                .filter { role(for: $0.accountIdHex) == .admin }
                .map(\.memberRef)
        )
    }

    func beginReview() {
        guard !isInviting, !selection.isEmpty else { return }
        error = nil
        isReviewing = true
    }

    @discardableResult
    func toggle(_ candidate: RecipientCandidate, excludedAccountIds: Set<String>) -> Bool {
        let didChange = selection.toggle(
            RecipientSelection.member(for: candidate),
            excludedAccountIds: excludedAccountIds
        )
        let normalized = candidate.accountIdHex.lowercased()
        if selection.isSelected(accountIdHex: normalized) {
            query.clear()
        } else {
            rolesByAccountId.removeValue(forKey: normalized)
            if selection.isEmpty { isReviewing = false }
        }
        return didChange
    }

    @discardableResult
    func remove(accountIdHex: String) -> Bool {
        let previousCount = selection.count
        selection.remove(accountIdHex: accountIdHex)
        let normalized = accountIdHex.lowercased()
        rolesByAccountId.removeValue(forKey: normalized)
        if selection.isEmpty { isReviewing = false }
        return selection.count != previousCount
    }

    /// Coalesces changes and avoids repeating relay lookups for the same selection.
    func scheduleMemberKeyPackagePrewarm(
        accountRef: String? = nil,
        runtimeGeneration: Int = 0,
        debounce: Duration = .milliseconds(250),
        prewarm: @escaping @MainActor ([String]) async -> Void
    ) {
        keyPackagePrewarmer.schedule(
            memberRefs: selection.memberRefs, accountRef: accountRef,
            runtimeGeneration: runtimeGeneration, debounce: debounce, prewarm: prewarm
        )
    }

    func cancelMemberKeyPackagePrewarm() {
        keyPackagePrewarmer.cancel()
    }

    /// Normalizes a resolved identifier through Marmot before selecting it so
    /// the staged member carries the validated reference form.
    @discardableResult
    func selectResolved(
        _ resolved: ResolvedRecipient,
        excludedAccountIds: Set<String>,
        normalize: (String) async throws -> MemberRefFfi
    ) async -> Bool {
        guard !isInviting else { return false }
        let result = await AddMembersPresentation.normalizedMember(
            resolved.memberRef,
            normalize: normalize
        )
        // Re-check after the await: a selection resumed mid-submit would
        // stage a recipient the in-flight invite never sends.
        guard !isInviting else { return false }
        guard case .normalized(let member) = result else { return false }
        if selection.add(member, excludedAccountIds: excludedAccountIds) {
            Haptics.selection()
            query.clear()
            return true
        }
        return false
    }

    func invite(
        onSubmit: (GroupInviteSubmission) async throws -> Void,
        dismiss: () -> Void
    ) async {
        // The in-flight guard is taken synchronously before the first await
        // so a fast double-tap can't start two concurrent invite tasks.
        guard !isInviting, !selection.isEmpty else { return }
        let payload = submission
        isInviting = true
        error = nil
        do {
            try await onSubmit(payload)
            isInviting = false
            dismiss()
        } catch {
            isInviting = false
            self.error = UserFacingError.message(for: error)
        }
    }
}
