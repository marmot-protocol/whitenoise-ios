import Foundation

/// Pure matching rules for the people list in New Message, New Group, and Add
/// Members. Matches resolved display names (private nicknames fold in through
/// the resolved name), NIP-05 addresses, and npub/hex prefixes; name-prefix
/// matches rank before contained matches, identity matches last.
nonisolated enum RecipientSearch {
    enum ResultContext: Equatable {
        case youFollow
        case searchResult
    }

    struct MatchFields: Equatable {
        let displayName: String?
        let nickname: String?
        let nip05: String?
        let foldedDisplayName: String?
        let foldedNickname: String?
        let foldedNip05: String?

        init(displayName: String? = nil, nickname: String? = nil, nip05: String? = nil) {
            self.displayName = displayName
            self.nickname = nickname
            self.nip05 = nip05
            self.foldedDisplayName = displayName.map(RecipientSearch.folded)
            self.foldedNickname = nickname.map(RecipientSearch.folded)
            self.foldedNip05 = nip05.map(RecipientSearch.folded)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.displayName == rhs.displayName
                && lhs.nickname == rhs.nickname
                && lhs.nip05 == rhs.nip05
        }
    }

    static func browse(
        _ candidates: [RecipientCandidate],
        query: String,
        excludedAccountIds: Set<String> = [],
        fields: (RecipientCandidate) -> MatchFields
    ) -> [RecipientCandidate] {
        let excluded = Set(excludedAccountIds.map { normalized($0) })
        var seen: Set<String> = []
        var eligible: [RecipientCandidate] = []
        for candidate in candidates {
            let hex = normalized(candidate.accountIdHex)
            guard !excluded.contains(hex), seen.insert(hex).inserted else { continue }
            eligible.append(candidate)
        }

        let needle = folded(query)
        guard !needle.isEmpty else { return eligible }

        let trimmedNeedle = needle.trimmingCharacters(in: .whitespaces)
        let bareNeedle = trimmedNeedle.count >= 4 ? trimmedNeedle : nil

        var namePrefix: [RecipientCandidate] = []
        var nameContained: [RecipientCandidate] = []
        var identity: [RecipientCandidate] = []
        for candidate in eligible {
            let matchFields = fields(candidate)
            if matchFields.foldedDisplayName?.hasPrefix(needle) == true
                || matchFields.foldedNickname?.hasPrefix(needle) == true {
                namePrefix.append(candidate)
            } else if matchFields.foldedDisplayName?.contains(needle) == true
                || matchFields.foldedNickname?.contains(needle) == true {
                nameContained.append(candidate)
            } else if matchesIdentity(candidate, fields: matchFields, needle: needle, bareNeedle: bareNeedle) {
                identity.append(candidate)
            }
        }
        return namePrefix + nameContained + identity
    }

    /// Direct follows stay first. A streamed duplicate enriches the known
    /// candidate with search relationship/profile data while preserving its
    /// existing chat context.
    static func merge(
        known: [RecipientCandidate],
        discovered: [RecipientCandidate],
        excludedAccountIds: Set<String> = []
    ) -> [RecipientCandidate] {
        let excluded = Set(excludedAccountIds.map(normalized))
        let discoveredByID = Dictionary(
            discovered.map { (normalized($0.accountIdHex), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen: Set<String> = []
        let enrichedKnown = known.map { candidate in
            guard let result = discoveredByID[normalized(candidate.accountIdHex)] else {
                return candidate
            }
            return RecipientCandidate(
                accountIdHex: candidate.accountIdHex,
                npub: candidate.npub,
                lastActivityAt: candidate.lastActivityAt,
                directChatGroupIdHex: candidate.directChatGroupIdHex,
                sharedChatCount: candidate.sharedChatCount,
                searchProfile: result.searchProfile ?? candidate.searchProfile,
                searchRadius: result.searchRadius,
                isFollowedBySearcher: result.isFollowedBySearcher
            )
        }
        let merged = (enrichedKnown + discovered).filter { candidate in
            let accountIdHex = normalized(candidate.accountIdHex)
            return !excluded.contains(accountIdHex) && seen.insert(accountIdHex).inserted
        }
        return merged.enumerated().sorted { lhs, rhs in
            if lhs.element.isFollowedBySearcher != rhs.element.isFollowedBySearcher {
                return lhs.element.isFollowedBySearcher
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func hasQuery(_ query: String) -> Bool {
        !folded(query).isEmpty
    }

    static func resultContext(
        for candidate: RecipientCandidate,
        hasQuery: Bool
    ) -> ResultContext? {
        guard hasQuery else { return nil }
        return candidate.isFollowedBySearcher ? .youFollow : .searchResult
    }

    static func resultContext(
        for candidate: RecipientCandidate,
        query: String
    ) -> ResultContext? {
        resultContext(for: candidate, hasQuery: hasQuery(query))
    }

    private static func matchesIdentity(
        _ candidate: RecipientCandidate,
        fields: MatchFields,
        needle: String,
        bareNeedle: String?
    ) -> Bool {
        if let foldedNip05 = fields.foldedNip05, foldedNip05.contains(needle) {
            return true
        }
        guard let bareNeedle else { return false }
        return candidate.npub.lowercased().hasPrefix(bareNeedle)
            || candidate.accountIdHex.lowercased().hasPrefix(bareNeedle)
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func folded(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// Caches the merged browse/search list for one recipient picker so unrelated
/// UI updates (such as toggling selection checkboxes) reuse the last result
/// without re-running `RecipientSearch.browse` and `RecipientSearch.merge`.
/// Owned `@ObservationIgnored` by screen view models so cache updates never
/// mutate observable state during SwiftUI `body` evaluation.
@MainActor
final class RecipientBrowseCache {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private struct Key: Equatable {
        let candidatesVersion: Int
        let searchFieldsVersion: Int
        let query: String
        let excludedAccountIds: Set<String>
        let discoveredVersion: Int
    }

    private var cachedKey: Key?
    private var cachedResults: [RecipientCandidate] = []

    func results(
        directory: RecipientDirectory,
        query: String,
        excludedAccountIds: Set<String>,
        userSearch: RecipientUserSearch
    ) -> [RecipientCandidate] {
        let key = Key(
            candidatesVersion: directory.candidatesVersion,
            searchFieldsVersion: directory.searchFieldsVersion,
            query: query,
            excludedAccountIds: excludedAccountIds,
            discoveredVersion: userSearch.candidatesVersion
        )
        if cachedKey == key {
            return cachedResults
        }
        let known = RecipientSearch.browse(
            directory.candidates,
            query: query,
            excludedAccountIds: excludedAccountIds,
            fields: { directory.matchFields(for: $0) }
        )
        let merged = RecipientSearch.merge(
            known: known,
            discovered: userSearch.candidates,
            excludedAccountIds: excludedAccountIds
        )
        cachedKey = key
        cachedResults = merged
        return merged
    }
}
