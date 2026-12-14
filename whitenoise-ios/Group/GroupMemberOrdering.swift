import Foundation
import MarmotKit

/// Deterministic member-list rules for group details: you first, then admins,
/// then everyone alphabetically by resolved name, with the member id as a
/// stable tiebreak so equal names can't reshuffle between renders.
nonisolated enum GroupMemberOrdering {
    static let previewCount = 6

    static func ordered(
        _ members: [GroupMemberDetailsFfi],
        foldedNamesByMemberId: [String: String]
    ) -> [GroupMemberDetailsFfi] {
        let keyed = members.map { member in
            (
                member: member,
                foldedName: foldedNamesByMemberId[member.memberIdHex] ?? "",
                lowerId: member.memberIdHex.lowercased()
            )
        }
        return keyed.sorted { lhs, rhs in
            if lhs.member.isSelf != rhs.member.isSelf { return lhs.member.isSelf }
            if lhs.member.isAdmin != rhs.member.isAdmin { return lhs.member.isAdmin }
            if lhs.foldedName != rhs.foldedName { return lhs.foldedName < rhs.foldedName }
            return lhs.lowerId < rhs.lowerId
        }.map(\.member)
    }

    /// Filter using precomputed folded display names and lowercased npubs so
    /// keystrokes avoid re-folding every member on each character typed.
    static func filtered(
        _ members: [GroupMemberDetailsFfi],
        query: String,
        foldedNamesByMemberId: [String: String],
        lowercasedNpubByMemberId: [String: String]
    ) -> [GroupMemberDetailsFfi] {
        let needle = folded(query)
        guard !needle.isEmpty else { return members }
        return members.filter { member in
            if (foldedNamesByMemberId[member.memberIdHex] ?? "").contains(needle) {
                return true
            }
            let lowerNpub = lowercasedNpubByMemberId[member.memberIdHex] ?? member.npub.lowercased()
            return lowerNpub.hasPrefix(needle)
        }
    }

    /// Rows to show for the current expansion state: everything while
    /// searching or expanded, otherwise the preview slice.
    static func visible(
        _ members: [GroupMemberDetailsFfi],
        isSearching: Bool,
        isExpanded: Bool
    ) -> [GroupMemberDetailsFfi] {
        guard !isSearching, !isExpanded, members.count > previewCount else { return members }
        return Array(members.prefix(previewCount))
    }

    static func folded(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// Caches the expensive name resolution and ordering projection independently
/// from the query text. Typing into member search should only filter the
/// existing projection; profile or roster changes rebuild it.
@MainActor
final class GroupMemberListProjectionCache {
    struct Projection {
        let orderedMembers: [GroupMemberDetailsFfi]
        let foldedNamesByMemberId: [String: String]
        let lowercasedNpubByMemberId: [String: String]

        func filtered(query: String) -> [GroupMemberDetailsFfi] {
            GroupMemberOrdering.filtered(
                orderedMembers,
                query: query,
                foldedNamesByMemberId: foldedNamesByMemberId,
                lowercasedNpubByMemberId: lowercasedNpubByMemberId
            )
        }
    }

    private var cachedMembers: [GroupMemberDetailsFfi]?
    private var cachedProfileGeneration: Int?
    private var cachedProjection: Projection?

    func projection(
        members: [GroupMemberDetailsFfi],
        profileGeneration: Int,
        resolveName: (GroupMemberDetailsFfi) -> String
    ) -> Projection {
        if cachedMembers == members,
           cachedProfileGeneration == profileGeneration,
           let cachedProjection
        {
            return cachedProjection
        }

        var foldedNamesByMemberId: [String: String] = [:]
        var lowercasedNpubByMemberId: [String: String] = [:]
        foldedNamesByMemberId.reserveCapacity(members.count)
        lowercasedNpubByMemberId.reserveCapacity(members.count)
        for member in members {
            let name = resolveName(member)
            foldedNamesByMemberId[member.memberIdHex] = GroupMemberOrdering.folded(name)
            lowercasedNpubByMemberId[member.memberIdHex] = member.npub.lowercased()
        }
        let projection = Projection(
            orderedMembers: GroupMemberOrdering.ordered(
                members,
                foldedNamesByMemberId: foldedNamesByMemberId
            ),
            foldedNamesByMemberId: foldedNamesByMemberId,
            lowercasedNpubByMemberId: lowercasedNpubByMemberId
        )
        cachedMembers = members
        cachedProfileGeneration = profileGeneration
        cachedProjection = projection
        return projection
    }
}
