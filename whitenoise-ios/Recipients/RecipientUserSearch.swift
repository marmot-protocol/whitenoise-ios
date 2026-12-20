import Foundation
import MarmotKit

struct RecipientUserSearchOperations {
    let searchUsers: @MainActor () async throws -> any UserSearchSubscriptionProtocol
    let accountFollows: @MainActor () async throws -> Set<String>
}

/// The active account and normalized query one search runs for.
struct RecipientUserSearchRequest: Equatable {
    let accountIdHex: String
    let accountRef: String
    let query: String
}

private enum RecipientUserSearchError: Error {
    case appStateUnavailable
}

/// Screen-lifetime live search over the active account's Marmot web of trust.
///
/// Results and their profiles deliberately remain ephemeral. MDK does not
/// promote discovered strangers into the local directory, and the UI mirrors
/// that boundary until the user explicitly starts a conversation or invite.
@MainActor
@Observable
final class RecipientUserSearch {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var results: [UserDirectorySearchResultFfi] = []
    private(set) var candidates: [RecipientCandidate] = []
    private(set) var candidatesVersion = 0
    private(set) var followedAccountIds: Set<String> = []
    private(set) var isSearching = false
    private(set) var isIncomplete = false
    private(set) var didFail = false

    private var task: Task<Void, Never>?
    private var followsTask: Task<Void, Never>?
    private var requestID: UUID?
    private var activeQuery = ""
    private var followStatusOverrides: [String: Bool] = [:]

    private static let radiusStart: UInt8 = 1
    private static let radiusEnd: UInt8 = 2

    /// Builds a request's operations once its debounce has elapsed.
    typealias MakeOperations = @MainActor (
        _ appState: AppState,
        _ request: RecipientUserSearchRequest
    ) throws -> RecipientUserSearchOperations

    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let makeOperations: MakeOperations

    init(
        debounce: Duration = .milliseconds(300),
        makeOperations: @escaping MakeOperations = RecipientUserSearch.marmotOperations
    ) {
        self.debounce = debounce
        self.makeOperations = makeOperations
    }

    private static func marmotOperations(
        appState: AppState,
        request: RecipientUserSearchRequest
    ) throws -> RecipientUserSearchOperations {
        let client = try appState.currentMarmotClient()
        return RecipientUserSearchOperations(
            searchUsers: {
                try await client.marmot.searchUsers(
                    accountIdHex: request.accountIdHex,
                    query: request.query,
                    radiusStart: Self.radiusStart,
                    radiusEnd: Self.radiusEnd
                )
            },
            accountFollows: {
                try await client.accountFollows(accountRef: request.accountRef)
            }
        )
    }

    private nonisolated struct RankedResult {
        let result: UserDirectorySearchResultFfi
        let lowercasedAccountId: String
        let isFollowed: Bool
        let providerRank: Double
        let qualityRank: Int
        let fieldRank: Int
    }

    func update(
        query rawQuery: String,
        isIdentifierQuery: Bool,
        using appState: AppState
    ) {
        let query = Self.normalizedQuery(rawQuery)
        cancel()
        activeQuery = query

        guard Self.shouldSearch(query: query, isIdentifierQuery: isIdentifierQuery),
              let accountIdHex = appState.activeAccount?.accountIdHex,
              let accountRef = appState.activeAccountRef
        else { return }

        let request = RecipientUserSearchRequest(
            accountIdHex: accountIdHex,
            accountRef: accountRef,
            query: query
        )
        let makeOperations = makeOperations
        startRequest(query: query, debounce: debounce) { [weak appState] in
            guard let appState else { throw RecipientUserSearchError.appStateUnavailable }
            return try makeOperations(appState, request)
        }
    }

    private func startRequest(
        query: String,
        debounce: Duration,
        makeOperations: @escaping @MainActor () throws -> RecipientUserSearchOperations
    ) {
        let id = UUID()
        requestID = id
        isSearching = true
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
                try Task.checkCancellation()
                guard let self else { return }
                let operations = try makeOperations()
                // Follow metadata only reorders rows; it must never gate streamed matches.
                let followsTask = Task { [weak self] in
                    let followedAccountIds = (try? await operations.accountFollows()) ?? []
                    guard let self,
                          self.requestIsCurrent(id: id, query: query),
                          !Task.isCancelled
                    else { return }
                    let nextFollowed = self.applyingFollowStatusOverrides(
                        to: followedAccountIds
                    )
                    if nextFollowed != self.followedAccountIds {
                        self.followedAccountIds = nextFollowed
                    }
                    self.applySortedResults(self.results)
                    self.finishFollowsRequest(id: id, query: query)
                }
                self.followsTask = followsTask
                let subscription = try await operations.searchUsers()
                guard self.requestIsCurrent(id: id, query: query), !Task.isCancelled else {
                    return
                }
                await self.consume(
                    subscription,
                    requestID: id,
                    query: query
                )
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.finishFailedRequest(id: id, query: query)
            }
        }
    }

    func retry(using appState: AppState) {
        update(query: activeQuery, isIdentifierQuery: false, using: appState)
    }

    func cancel() {
        task?.cancel()
        followsTask?.cancel()
        task = nil
        followsTask = nil
        requestID = nil
        followStatusOverrides = [:]
        if !results.isEmpty { results = [] }
        if !candidates.isEmpty {
            candidates = []
            candidatesVersion &+= 1
        }
        if !followedAccountIds.isEmpty { followedAccountIds = [] }
        if isSearching { isSearching = false }
        if isIncomplete { isIncomplete = false }
        if didFail { didFail = false }
    }

    private func consume(
        _ subscription: any UserSearchSubscriptionProtocol,
        requestID id: UUID,
        query: String
    ) async {
        var aggregate: [UserDirectorySearchResultFfi] = []
        while !Task.isCancelled, let update = await subscription.nextUpdate() {
            guard requestIsCurrent(id: id, query: query), !Task.isCancelled else { return }
            // Follow information can change the winning duplicate between updates.
            aggregate.append(contentsOf: update.newResults)
            aggregate = Self.applyingReplacements(update.updatedResults, to: aggregate)
            applySortedResults(aggregate)

            switch update.trigger {
            case .radiusTimeout, .radiusTruncated:
                isIncomplete = true
            case .error:
                didFail = true
            case .searchCompleted:
                finishRequest(id: id, query: query)
                return
            case .radiusStarted, .resultsFound, .discoveryResultsFound, .cachedResultsFound, .radiusCompleted:
                break
            }
        }
        finishRequest(id: id, query: query)
    }

    private func finishFailedRequest(id: UUID, query: String) {
        guard requestIsCurrent(id: id, query: query) else { return }
        followsTask?.cancel()
        followsTask = nil
        didFail = true
        finishRequest(id: id, query: query)
    }

    private func finishRequest(id: UUID, query: String) {
        guard requestIsCurrent(id: id, query: query) else { return }
        isSearching = false
        task = nil
        if followsTask == nil {
            requestID = nil
        }
    }

    private func finishFollowsRequest(id: UUID, query: String) {
        guard requestIsCurrent(id: id, query: query) else { return }
        followsTask = nil
        if task == nil {
            requestID = nil
        }
    }

    private func requestIsCurrent(id: UUID, query: String) -> Bool {
        requestID == id && activeQuery == query
    }

    func setFollowStatus(accountIdHex: String, isFollowing: Bool) {
        let accountIdHex = accountIdHex.lowercased()
        followStatusOverrides[accountIdHex] = isFollowing
        if isFollowing {
            followedAccountIds.insert(accountIdHex)
        } else {
            followedAccountIds.remove(accountIdHex)
        }
        applySortedResults(results)
    }

    private func applySortedResults(_ input: [UserDirectorySearchResultFfi]) {
        let ranked = Self.rankedUniqueResults(
            input,
            followedAccountIds: followedAccountIds,
            followStatusOverrides: followStatusOverrides
        )
        let nextResults = ranked.map(\.result)
        if nextResults != results {
            results = nextResults
        }
        let nextCandidates = ranked.map { entry in
            RecipientCandidate(
                accountIdHex: entry.lowercasedAccountId,
                npub: entry.result.npub,
                lastActivityAt: 0,
                directChatGroupIdHex: nil,
                sharedChatCount: 0,
                searchProfile: entry.result.profile,
                searchRadius: entry.result.radius,
                isFollowedBySearcher: entry.isFollowed
            )
        }
        if nextCandidates != candidates {
            candidates = nextCandidates
            candidatesVersion &+= 1
        }
    }

    private func applyingFollowStatusOverrides(to followedAccountIds: Set<String>) -> Set<String> {
        var followedAccountIds = followedAccountIds
        for (accountIdHex, isFollowing) in followStatusOverrides {
            if isFollowing {
                followedAccountIds.insert(accountIdHex)
            } else {
                followedAccountIds.remove(accountIdHex)
            }
        }
        return followedAccountIds
    }

    nonisolated static func shouldSearch(query: String, isIdentifierQuery: Bool) -> Bool {
        !isIdentifierQuery && !normalizedQuery(query).isEmpty
    }

    nonisolated static func applyingReplacements(
        _ replacements: [UserDirectorySearchResultFfi],
        to aggregate: [UserDirectorySearchResultFfi]
    ) -> [UserDirectorySearchResultFfi] {
        guard !replacements.isEmpty else { return aggregate }
        var byAccountId: [String: UserDirectorySearchResultFfi] = [:]
        for replacement in replacements {
            byAccountId[replacement.accountIdHex.lowercased()] = replacement
        }
        var merged = aggregate.map { byAccountId[$0.accountIdHex.lowercased()] ?? $0 }
        let known = Set(aggregate.map { $0.accountIdHex.lowercased() })
        merged.append(contentsOf: replacements.filter { !known.contains($0.accountIdHex.lowercased()) })
        return merged
    }

    nonisolated static func sortedUniqueResults(
        _ results: [UserDirectorySearchResultFfi],
        followedAccountIds: Set<String> = [],
        followStatusOverrides: [String: Bool] = [:]
    ) -> [UserDirectorySearchResultFfi] {
        rankedUniqueResults(
            results,
            followedAccountIds: followedAccountIds,
            followStatusOverrides: followStatusOverrides
        ).map(\.result)
    }

    private nonisolated static func rankedUniqueResults(
        _ results: [UserDirectorySearchResultFfi],
        followedAccountIds: Set<String>,
        followStatusOverrides: [String: Bool]
    ) -> [RankedResult] {
        let ranked = results.map { result in
            let lowercasedId = result.accountIdHex.lowercased()
            let followed = followStatusOverrides[lowercasedId]
                ?? (result.isFollowedBySearcher || followedAccountIds.contains(lowercasedId))
            return RankedResult(
                result: result,
                lowercasedAccountId: lowercasedId,
                isFollowed: followed,
                providerRank: result.providerRank ?? -.infinity,
                qualityRank: matchQualityRank(result.matchQuality),
                fieldRank: matchedFieldRank(result.matchedField)
            )
        }
        let sorted = ranked.sorted { lhs, rhs in
            if lhs.isFollowed != rhs.isFollowed {
                return lhs.isFollowed
            }
            if lhs.result.radius != rhs.result.radius {
                return lhs.result.radius < rhs.result.radius
            }
            if lhs.providerRank != rhs.providerRank {
                return lhs.providerRank > rhs.providerRank
            }
            if lhs.qualityRank != rhs.qualityRank {
                return lhs.qualityRank < rhs.qualityRank
            }
            if lhs.fieldRank != rhs.fieldRank {
                return lhs.fieldRank < rhs.fieldRank
            }
            return lhs.result.accountIdHex < rhs.result.accountIdHex
        }
        var seen: Set<String> = []
        seen.reserveCapacity(sorted.count)
        return sorted.filter {
            seen.insert($0.lowercasedAccountId).inserted
        }
    }

    private nonisolated static func normalizedQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func matchQualityRank(_ quality: MatchQualityFfi) -> Int {
        switch quality {
        case .exact: 0
        case .prefix: 1
        case .contains: 2
        }
    }

    private nonisolated static func matchedFieldRank(_ field: MatchedFieldFfi) -> Int {
        switch field {
        case .name: 0
        case .nip05: 1
        case .displayName: 2
        case .about: 3
        case .npub: 4
        case .pubkey: 5
        }
    }
}
