import Foundation
import MarmotKit

/// Ordered multi-select of recipients for New Group and Add Members. Owned by
/// the flow host so the selection survives navigation between the picker and
/// setup steps. Dedup and exclusion reuse the staging rules the reference
/// input already enforces (normalized account id, live-list check).
@MainActor
@Observable
final class RecipientSelection {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var members: [MemberRefFfi] = []
    private(set) var selectedAccountIds: Set<String> = []
    var count: Int { members.count }
    var isEmpty: Bool { members.isEmpty }
    var memberRefs: [String] { members.map(\.memberRef) }

    func isSelected(accountIdHex: String) -> Bool {
        selectedAccountIds.contains(Self.normalized(accountIdHex))
    }

    /// Adds or removes a person. Returns `false` when the person is excluded
    /// (self, or already in the group being extended).
    @discardableResult
    func toggle(_ member: MemberRefFfi, excludedAccountIds: Set<String> = []) -> Bool {
        if remove(accountIdHex: member.accountIdHex) { return true }
        return add(member, excludedAccountIds: excludedAccountIds)
    }

    @discardableResult
    func add(_ member: MemberRefFfi, excludedAccountIds: Set<String> = []) -> Bool {
        switch AddMembersPresentation.stage(
            member,
            existingMembers: members,
            excludedAccountIds: excludedAccountIds
        ) {
        case .added(let updated, let staged):
            members = updated
            selectedAccountIds.insert(Self.normalized(staged.accountIdHex))
            return true
        case .duplicate:
            return true
        case .blocked, .empty, .invalid:
            return false
        }
    }

    @discardableResult
    func remove(accountIdHex: String) -> Bool {
        let normalized = Self.normalized(accountIdHex)
        guard selectedAccountIds.contains(normalized) else { return false }
        selectedAccountIds.remove(normalized)
        members.removeAll { Self.normalized($0.accountIdHex) == normalized }
        return true
    }

    func removeAll() {
        guard !members.isEmpty || !selectedAccountIds.isEmpty else { return }
        members = []
        selectedAccountIds = []
    }

    static func member(for candidate: RecipientCandidate) -> MemberRefFfi {
        MemberRefFfi(
            memberRef: candidate.npub,
            accountIdHex: candidate.accountIdHex,
            npub: candidate.npub
        )
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
