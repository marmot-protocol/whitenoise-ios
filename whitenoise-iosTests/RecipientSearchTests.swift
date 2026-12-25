import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct RecipientSearchTests {
    private let alice = String(repeating: "aa", count: 32)
    private let bob = String(repeating: "bb", count: 32)
    private let carol = String(repeating: "cc", count: 32)
    private let owner = hex("dd")

    @Test func membershipPagesAreUniqueBoundedAndStable() {
        let ids = (0..<205).map { "group-\($0)" } + ["group-4", "group-204"]

        let pages = GroupMembershipPageLoader.pages(for: ids)

        #expect(pages.map(\.count) == [100, 100, 5])
        #expect(pages.flatMap { $0 } == (0..<205).map { "group-\($0)" })
    }

    @Test func membershipLoaderUsesTenCommandsForOneThousandGroups() async throws {
        let ids = (0..<1_000).map { "group-\($0)" }
        var requestedPages: [[String]] = []

        let result = try await GroupMembershipPageLoader.load(
            groupIdsHex: ids,
            pageRead: { page in
                requestedPages.append(page)
                return page.map {
                    AppGroupMemberIdsFfi(
                        groupIdHex: $0,
                        memberIdsHex: ["member-\($0)"],
                        adminIdsHex: ["admin-\($0)"]
                    )
                }
            },
            fallbackRead: { _ in
                Issue.record("a successful page must not fall back")
                return []
            }
        )

        #expect(requestedPages.count == 10)
        #expect(requestedPages.allSatisfy { $0.count == 100 })
        #expect(result.pageReadCount == 10)
        #expect(result.fallbackReadCount == 0)
        #expect(result.memberIdsByGroupId.count == 1_000)
        #expect(result.adminIdsByGroupId.count == 1_000)
        #expect(result.adminIdsByGroupId["group-42"] == ["admin-group-42"])
        #expect(result.firstUnresolvedError == nil)
    }

    @Test func failedMembershipPageFallsBackPerGroupAndKeepsPartialSuccess() async throws {
        let ids = ["good-a", "bad", "good-b"]

        let result = try await GroupMembershipPageLoader.load(
            groupIdsHex: ids,
            pageRead: { _ in throw MembershipReadFailure.page },
            fallbackRead: { groupIdHex in
                if groupIdHex == "bad" { throw MembershipReadFailure.group }
                return ["member-\(groupIdHex)"]
            }
        )

        #expect(result.memberIdsByGroupId["good-a"] == ["member-good-a"])
        #expect(result.memberIdsByGroupId["good-b"] == ["member-good-b"])
        #expect(result.memberIdsByGroupId["bad"] == nil)
        #expect(result.pageReadCount == 1)
        #expect(result.fallbackReadCount == 3)
        #expect(result.firstUnresolvedError != nil)
    }

    @Test func malformedMembershipPageResponseUsesTheSameSafeFallback() async throws {
        let ids = ["first", "second"]

        let result = try await GroupMembershipPageLoader.load(
            groupIdsHex: ids,
            pageRead: { _ in
                [AppGroupMemberIdsFfi(
                    groupIdHex: "wrong",
                    memberIdsHex: [],
                    adminIdsHex: []
                )]
            },
            fallbackRead: { ["fallback-\($0)"] }
        )

        #expect(result.memberIdsByGroupId["first"] == ["fallback-first"])
        #expect(result.memberIdsByGroupId["second"] == ["fallback-second"])
        #expect(result.firstUnresolvedError == nil)
    }

    @Test func completingOlderDirectoryLoadCannotClearNewerTaskSlot() {
        let older = UUID()
        let newer = UUID()

        #expect(!RecipientDirectory.shouldClearLoadTask(
            currentTaskID: newer,
            completingTaskID: older
        ))
        #expect(RecipientDirectory.shouldClearLoadTask(
            currentTaskID: newer,
            completingTaskID: newer
        ))
    }

    @Test func directoryResetsAndRejectsCommitsAcrossAccountSwitches() {
        let task = UUID()

        #expect(RecipientDirectory.shouldResetForAccountChange(
            loadedAccountRef: "account-a",
            loadingAccountRef: nil,
            requestedAccountRef: "account-b"
        ))
        #expect(!RecipientDirectory.shouldResetForAccountChange(
            loadedAccountRef: "account-a",
            loadingAccountRef: "account-a",
            requestedAccountRef: "account-a"
        ))
        #expect(!RecipientDirectory.loadRequestIsCurrent(
            currentTaskID: task,
            currentAccountRef: "account-a",
            activeAccountRef: "account-b",
            completingTaskID: task,
            completingAccountRef: "account-a"
        ))
        #expect(RecipientDirectory.loadRequestIsCurrent(
            currentTaskID: task,
            currentAccountRef: "account-b",
            activeAccountRef: "account-b",
            completingTaskID: task,
            completingAccountRef: "account-b"
        ))
    }

    @Test func blankQueryReturnsAllCandidatesInInputOrder() {
        let candidates = [candidate(alice), candidate(bob)]

        let result = RecipientSearch.browse(candidates, query: "   ") { _ in .init() }

        #expect(result.map(\.accountIdHex) == [alice, bob])
    }

    @Test func matchesNamesCaseAndDiacriticInsensitively() {
        let candidates = [candidate(alice), candidate(bob)]

        let result = RecipientSearch.browse(candidates, query: "  JOSÉ ") { candidate in
            candidate.accountIdHex == self.alice ? .init(displayName: "jose garcía") : .init()
        }
        // The stored field's diacritics must fold too, not just the query's.
        let foldedField = RecipientSearch.browse(candidates, query: "garcia") { candidate in
            candidate.accountIdHex == self.alice ? .init(displayName: "José García") : .init()
        }

        #expect(result.map(\.accountIdHex) == [alice])
        #expect(foldedField.map(\.accountIdHex) == [alice])
    }

    @Test func ranksNamePrefixMatchesBeforeContainedMatches() {
        let candidates = [candidate(alice), candidate(bob), candidate(carol)]

        let result = RecipientSearch.browse(candidates, query: "an") { candidate in
            switch candidate.accountIdHex {
            case self.alice: .init(displayName: "Joanne")
            case self.bob: .init(displayName: "Anders")
            default: .init(displayName: "Zoe")
            }
        }

        #expect(result.map(\.accountIdHex) == [bob, alice])
    }

    @Test func matchesPrivateNicknameAndNip05() {
        let candidates = [candidate(alice), candidate(bob)]

        let byNickname = RecipientSearch.browse(candidates, query: "boss") { candidate in
            candidate.accountIdHex == self.alice ? .init(nickname: "The Boss") : .init()
        }
        let byAddress = RecipientSearch.browse(candidates, query: "example.com") { candidate in
            candidate.accountIdHex == self.bob ? .init(nip05: "bob@example.com") : .init()
        }

        #expect(byNickname.map(\.accountIdHex) == [alice])
        #expect(byAddress.map(\.accountIdHex) == [bob])
    }

    @Test func matchesNpubAndHexPrefixesButNotShortFragments() {
        let candidates = [candidate(alice)]
        let npubPrefix = String(candidates[0].npub.prefix(8))

        let byNpub = RecipientSearch.browse(candidates, query: npubPrefix) { _ in .init() }
        let byHex = RecipientSearch.browse(candidates, query: String(alice.prefix(6))) { _ in .init() }
        let tooShort = RecipientSearch.browse(candidates, query: "aa") { _ in .init() }

        #expect(byNpub.map(\.accountIdHex) == [alice])
        #expect(byHex.map(\.accountIdHex) == [alice])
        #expect(tooShort.isEmpty)
    }

    @Test func excludesListedAccountsAndDeduplicatesKeepingFirst() {
        let duplicate = candidate(alice.uppercased())
        let candidates = [candidate(alice), duplicate, candidate(bob)]

        let result = RecipientSearch.browse(
            candidates,
            query: "",
            excludedAccountIds: [bob.uppercased()]
        ) { _ in .init() }

        #expect(result.count == 1)
        #expect(result.first?.accountIdHex == alice)
    }

    @Test func liveSearchRunsForAnyNonemptyFreeTextAndLeavesIdentifiersToResolver() {
        #expect(!RecipientUserSearch.shouldSearch(query: " ", isIdentifierQuery: false))
        #expect(RecipientUserSearch.shouldSearch(query: "a", isIdentifierQuery: false))
        #expect(RecipientUserSearch.shouldSearch(query: "  al  ", isIdentifierQuery: false))
        #expect(!RecipientUserSearch.shouldSearch(query: "alice", isIdentifierQuery: true))
    }

    @MainActor
    @Test func identifierQueriesAndMissingAccountsStartNoLiveSearch() {
        let model = RecipientUserSearch(debounce: .zero) { _, _ in
            RecipientUserSearchOperations(searchUsers: { throw CancellationError() }, accountFollows: { [] })
        }
        let appState = searchingAppState()

        model.update(query: "alice", isIdentifierQuery: true, using: appState)
        #expect(!model.isSearching)

        model.update(query: "alice", isIdentifierQuery: false, using: AppState.test())
        #expect(!model.isSearching)

        // The same model searches once the query is free text for an active account.
        model.update(query: "alice", isIdentifierQuery: false, using: appState)
        #expect(model.isSearching)
        model.cancel()
    }

    @MainActor
    @Test(.timeLimit(.minutes(5))) func aNewerQuerySupersedesAPendingSearch() async throws {
        let subscription = RecipientSearchSubscriptionStub(updates: [
            UserSearchUpdateFfi(trigger: .searchCompleted, newResults: [], updatedResults: [], totalResultCount: 0),
        ])
        var queries: [String] = []
        let model = RecipientUserSearch(debounce: .zero) { _, request in
            queries.append(request.query)
            return RecipientUserSearchOperations(searchUsers: { subscription }, accountFollows: { [] })
        }
        let appState = searchingAppState()

        model.update(query: "al", isIdentifierQuery: false, using: appState)
        model.update(query: "alice", isIdentifierQuery: false, using: appState)
        // Waits match the 5-minute limit's CI allowance, not the 30 s default.
        try await eventually(timeout: .seconds(240)) { !model.isSearching }

        #expect(queries == ["alice"])
    }

    @Test func streamedResultsRerankAcrossBatchesAndDeduplicateBestMatch() {
        let results = RecipientUserSearch.sortedUniqueResults([
            searchResult(bob, radius: 2, field: .displayName, quality: .prefix),
            searchResult(alice, radius: 1, field: .about, quality: .contains),
            searchResult(carol, radius: 1, field: .name, quality: .exact),
            searchResult(bob, radius: 1, field: .displayName, quality: .prefix),
        ], followedAccountIds: [bob])

        #expect(results.map(\.accountIdHex) == [bob, carol, alice])
        #expect(results.first?.radius == 1)
    }

    @Test func discoveryResultsUseProviderRankBeforeLocalMatchStrength() {
        let results = RecipientUserSearch.sortedUniqueResults([
            searchResult(
                alice,
                radius: .max,
                field: .name,
                quality: .exact,
                providerRank: 0.2
            ),
            searchResult(
                bob,
                radius: .max,
                field: .about,
                quality: .contains,
                providerRank: 0.9
            ),
        ])

        #expect(results.map(\.accountIdHex) == [bob, alice])
    }

    // Full-suite native fixtures can delay MainActor scheduling beyond one minute on CI.
    @MainActor
    @Test(.timeLimit(.minutes(5)), arguments: [SearchUpdateTriggerFfi.resultsFound(radius: 1), .cachedResultsFound])
    func streamedResultsDoNotWaitForFollowEnrichment(trigger: SearchUpdateTriggerFfi) async throws {
        let follows = (entered: TestLatch(), released: TestLatch())
        let result = searchResult(alice, radius: 1, field: .name, quality: .exact)
        let subscription = RecipientSearchSubscriptionStub(updates: [
            UserSearchUpdateFfi(
                trigger: trigger,
                newResults: [result], updatedResults: [],
                totalResultCount: 1
            ),
            UserSearchUpdateFfi(
                trigger: .searchCompleted,
                newResults: [], updatedResults: [],
                totalResultCount: 1
            ),
        ])

        var requests: [RecipientUserSearchRequest] = []
        let model = RecipientUserSearch(debounce: .zero) { _, request in
            requests.append(request)
            return RecipientUserSearchOperations(
                searchUsers: { subscription },
                accountFollows: {
                    follows.entered.signal()
                    try await follows.released.wait()
                    return [self.alice]
                }
            )
        }
        let appState = searchingAppState()

        model.update(query: "  alice ", isIdentifierQuery: false, using: appState)

        // Waits match the 5-minute limit's CI allowance, not the 30 s default.
        try await follows.entered.wait(timeout: .seconds(240))
        try await eventually(timeout: .seconds(240)) { !model.isSearching }

        #expect(requests == [RecipientUserSearchRequest(accountIdHex: owner, accountRef: "me", query: "alice")])
        #expect(model.results == [result])
        #expect(!model.isSearching)

        follows.released.signal()
        try await eventually(timeout: .seconds(240)) {
            model.followedAccountIds == [self.alice]
                && model.candidates.first?.isFollowedBySearcher == true
        }
        #expect(model.followedAccountIds == [alice])
        #expect(model.candidates.first?.isFollowedBySearcher == true)
        model.cancel()
    }

    @MainActor
    @Test(.timeLimit(.minutes(5)))
    func nativeSearchReplacementsSupersedeCachedRowsAndPreserveExplicitUnfollow() async throws {
        let cached = searchResult(alice, radius: 1, field: .name, quality: .exact)
        var replacement = cached
        replacement.radius = 2
        replacement.isFollowedBySearcher = true
        let subscription = RecipientSearchSubscriptionStub(updates: [
            UserSearchUpdateFfi(trigger: .cachedResultsFound, newResults: [cached],
                               updatedResults: [], totalResultCount: 1),
            UserSearchUpdateFfi(trigger: .searchCompleted, newResults: [],
                               updatedResults: [replacement], totalResultCount: 1),
        ])
        let model = RecipientUserSearch(debounce: .zero) { _, _ in
            RecipientUserSearchOperations(searchUsers: { subscription }, accountFollows: { [] })
        }
        let appState = searchingAppState()
        model.update(query: "alice", isIdentifierQuery: false, using: appState)
        try await eventually(timeout: .seconds(240)) { !model.isSearching }
        #expect(model.results == [replacement])
        #expect(model.candidates.first?.isFollowedBySearcher == true)
        model.setFollowStatus(accountIdHex: alice, isFollowing: false)
        #expect(model.candidates.first?.isFollowedBySearcher == false)
        model.cancel()
    }

    @Test func followedRecipientsSortFirstAndKnownChatContextSurvivesMerge() {
        let knownAlice = candidate(alice)
        let discoveredAlice = RecipientCandidate(
            accountIdHex: alice,
            npub: knownAlice.npub,
            lastActivityAt: 0,
            directChatGroupIdHex: nil,
            sharedChatCount: 0,
            searchRadius: 1,
            isFollowedBySearcher: true
        )
        let discoveredBob = RecipientCandidate(
            accountIdHex: bob,
            npub: candidate(bob).npub,
            lastActivityAt: 0,
            directChatGroupIdHex: nil,
            sharedChatCount: 0,
            searchRadius: 2
        )

        let merged = RecipientSearch.merge(
            known: [knownAlice],
            discovered: [discoveredAlice, discoveredBob],
            excludedAccountIds: []
        )

        #expect(merged.map(\.accountIdHex) == [alice, bob])
        #expect(merged.first?.isFollowedBySearcher == true)
        #expect(merged.first?.sharedChatCount == knownAlice.sharedChatCount)
        #expect(merged.first?.searchRadius == 1)
    }

    @Test func remoteFollowSortsAheadOfKnownNonFollow() {
        let followedBob = RecipientCandidate(
            accountIdHex: bob,
            npub: candidate(bob).npub,
            lastActivityAt: 0,
            directChatGroupIdHex: nil,
            sharedChatCount: 0,
            searchRadius: 1,
            isFollowedBySearcher: true
        )

        let merged = RecipientSearch.merge(
            known: [candidate(alice)],
            discovered: [followedBob]
        )

        #expect(merged.map(\.accountIdHex) == [bob, alice])
        #expect(RecipientSearch.resultContext(for: merged[0], query: "bo") == .youFollow)
        #expect(RecipientSearch.resultContext(for: merged[1], query: "bo") == .searchResult)
        #expect(RecipientSearch.resultContext(for: merged[0], query: "  ") == nil)
    }

    @MainActor
    private func searchingAppState() -> AppState {
        let appState = AppState.test()
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "me", accountIdHex: owner, localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "me"
        return appState
    }

    private func candidate(_ hex: String) -> RecipientCandidate {
        RecipientCandidate(
            accountIdHex: hex,
            npub: IdentityPresentation.canonicalNpub(accountIdHex: hex) ?? "",
            lastActivityAt: 0,
            directChatGroupIdHex: nil,
            sharedChatCount: 1
        )
    }

    @Test func updatedResultsReplaceMatchingRowsAndKeepUnknownOnes() {
        let alice = String(repeating: "a", count: 64)
        let bob = String(repeating: "b", count: 64)
        let carol = String(repeating: "c", count: 64)
        let aggregate = [
            searchResult(alice, radius: 2, field: .npub, quality: .prefix),
            searchResult(bob, radius: 2, field: .npub, quality: .prefix),
        ]
        let enrichedAlice = searchResult(
            alice,
            radius: 1,
            field: .name,
            quality: .exact,
            isFollowedBySearcher: true
        )
        let lateCarol = searchResult(carol, radius: 2, field: .name, quality: .exact)

        let merged = RecipientUserSearch.applyingReplacements(
            [enrichedAlice, lateCarol],
            to: aggregate
        )

        #expect(merged.map(\.accountIdHex) == [alice, bob, carol])
        #expect(merged[0] == enrichedAlice)
        #expect(merged[1] == aggregate[1])
    }

    @Test func preFoldedMatchFieldsSupportCaseAndDiacriticInsensitiveBrowse() {
        let fields = RecipientSearch.MatchFields(
            displayName: "  José García ",
            nickname: "Ändèrs",
            nip05: "  Bob@Example.COM "
        )
        let candidates = [candidate(alice), candidate(bob)]

        let byDisplayName = RecipientSearch.browse(candidates, query: "jose") { candidate in
            candidate.accountIdHex == self.alice ? fields : .init()
        }
        let byNicknamePrefix = RecipientSearch.browse(candidates, query: "and") { candidate in
            candidate.accountIdHex == self.alice ? fields : .init()
        }
        let byNip05 = RecipientSearch.browse(candidates, query: "example.com") { candidate in
            candidate.accountIdHex == self.alice ? fields : .init()
        }

        #expect(byDisplayName.map(\.accountIdHex) == [alice])
        #expect(byNicknamePrefix.map(\.accountIdHex) == [alice])
        #expect(byNip05.map(\.accountIdHex) == [alice])
    }

    @MainActor
    @Test(.timeLimit(.minutes(5)))
    func browseCacheTracksProfileFollowExclusionAndAccountChanges() async throws {
        let appState = searchingAppState()
        let alice = self.alice
        let bob = self.bob
        let carol = self.carol

        let directory = RecipientDirectory { _ in
            RecipientDirectoryReads(
                chatList: { _ in [presentedRow(chatListRow(groupIdHex: "chat", title: "Chat"))] },
                memberIdsPage: { _, groupIdsHex in
                    groupIdsHex.map {
                        AppGroupMemberIdsFfi(
                            groupIdHex: $0,
                            memberIdsHex: [alice, bob],
                            adminIdsHex: []
                        )
                    }
                },
                memberIds: { _, _ in [alice, bob] },
                adminIds: { _, _ in [] }
            )
        }
        await directory.load(using: appState)

        let discoveredCarol = searchResult(carol, radius: 1, field: .displayName, quality: .exact)
        let subscription = RecipientSearchSubscriptionStub(updates: [
            UserSearchUpdateFfi(
                trigger: .resultsFound(radius: 1),
                newResults: [discoveredCarol],
                updatedResults: [],
                totalResultCount: 1
            ),
            UserSearchUpdateFfi(
                trigger: .searchCompleted,
                newResults: [],
                updatedResults: [],
                totalResultCount: 1
            ),
        ])
        let userSearch = RecipientUserSearch(debounce: .zero) { _, _ in
            RecipientUserSearchOperations(searchUsers: { subscription }, accountFollows: { [] })
        }
        userSearch.update(query: "ali", isIdentifierQuery: false, using: appState)
        try await eventually { !userSearch.isSearching }

        let cache = RecipientBrowseCache()
        func results(excluding ids: Set<String> = []) -> [RecipientCandidate] {
            cache.results(directory: directory, query: "ali", excludedAccountIds: ids, userSearch: userSearch)
        }

        // Initially only discovered carol matches because directory profiles are not hydrated yet.
        let initial = results()
        #expect(initial.map(\.accountIdHex) == [carol])

        // Hydrating alice's profile advances directory.searchFieldsVersion and invalidates the cache.
        appState.profileStore.profileProjectionCache[alice] = ProfileDisplayProjection(
            profile: UserProfileMetadataFfi(
                name: nil,
                displayName: "Alice",
                about: nil,
                picture: nil,
                nip05: nil,
                lud16: nil
            ),
            projectedName: nil,
            localAccountLabel: nil
        )
        directory.refreshSearchFields(using: appState)
        let afterProfileHydration = results()
        #expect(afterProfileHydration.map(\.accountIdHex) == [alice, carol])

        // Follow-status update advances userSearch.candidatesVersion and moves carol ahead of alice.
        userSearch.setFollowStatus(accountIdHex: carol, isFollowing: true)
        let afterFollow = results()
        #expect(afterFollow.map(\.accountIdHex) == [carol, alice])
        #expect(afterFollow.first?.isFollowedBySearcher == true)

        // Changing excludedAccountIds invalidates the cache and omits the excluded account.
        let afterExclusion = results(excluding: [alice])
        #expect(afterExclusion.map(\.accountIdHex) == [carol])

        userSearch.cancel()
        #expect(results(excluding: [alice]).isEmpty)
        #expect(results().map(\.accountIdHex) == [alice])

        appState.activeAccountRef = nil
        await directory.load(using: appState)
        #expect(results().isEmpty)
    }

    @MainActor
    @Test(.timeLimit(.minutes(5)))
    func streamedDuplicateChunksKeepBestMatchAndClearCachedCandidatesOnCancel() async throws {
        let finish = TestLatch()
        defer { finish.signal() }
        let coarseBob = searchResult(bob, radius: 2, field: .displayName, quality: .prefix, isFollowedBySearcher: true)
        let betterBob = searchResult(bob, radius: 1, field: .displayName, quality: .prefix)
        let subscription = RecipientSearchSubscriptionStub(updates: [
            UserSearchUpdateFfi(
                trigger: .resultsFound(radius: 2),
                newResults: [coarseBob, coarseBob],
                updatedResults: [],
                totalResultCount: 1
            ),
            UserSearchUpdateFfi(
                trigger: .resultsFound(radius: 1),
                newResults: [betterBob, coarseBob],
                updatedResults: [],
                totalResultCount: 1
            ),
            UserSearchUpdateFfi(
                trigger: .searchCompleted,
                newResults: [],
                updatedResults: [],
                totalResultCount: 1
            ),
        ], beforeCompletion: finish)
        let model = RecipientUserSearch(debounce: .zero) { _, _ in
            RecipientUserSearchOperations(searchUsers: { subscription }, accountFollows: { [] })
        }

        let appState = searchingAppState()
        defer { withExtendedLifetime(appState) {} }
        model.update(query: "bob", isIdentifierQuery: false, using: appState)
        try await subscription.waitUntilCompletionRequested()
        #expect(model.results == [coarseBob])
        // After an unfollow both rows have equal follow status. Radius now wins.
        model.setFollowStatus(accountIdHex: bob, isFollowing: false)
        finish.signal()
        try await eventually { !model.isSearching }

        #expect(model.results == [betterBob])
        #expect(model.candidates.count == 1)
        #expect(model.candidates.first?.accountIdHex == bob)
        #expect(model.candidates.first?.searchRadius == 1)

        model.cancel()
        #expect(model.results.isEmpty)
        #expect(model.candidates.isEmpty)
    }

    @Test func emptyReplacementsLeaveTheAggregateUntouched() {
        let aggregate = [
            searchResult(String(repeating: "a", count: 64), radius: 1, field: .name, quality: .exact)
        ]
        #expect(RecipientUserSearch.applyingReplacements([], to: aggregate) == aggregate)
    }

    private func searchResult(
        _ hex: String,
        radius: UInt8,
        field: MatchedFieldFfi,
        quality: MatchQualityFfi,
        providerRank: Double? = nil,
        isFollowedBySearcher: Bool = false,
        profile: UserProfileMetadataFfi? = nil
    ) -> UserDirectorySearchResultFfi {
        UserDirectorySearchResultFfi(
            accountIdHex: hex,
            npub: candidate(hex).npub,
            radius: radius,
            isFollowedBySearcher: isFollowedBySearcher,
            matchedField: field,
            matchQuality: quality,
            providerRank: providerRank,
            profile: profile
        )
    }
}

private actor RecipientSearchSubscriptionStub: UserSearchSubscriptionProtocol {
    private var updates: [UserSearchUpdateFfi]

    private let beforeCompletion: TestLatch?
    private let completionRequested = TestLatch()

    init(updates: [UserSearchUpdateFfi], beforeCompletion: TestLatch? = nil) {
        self.updates = updates
        self.beforeCompletion = beforeCompletion
    }

    func waitUntilCompletionRequested() async throws {
        try await completionRequested.wait()
    }

    func nextUpdate() async -> UserSearchUpdateFfi? {
        guard !updates.isEmpty else { return nil }
        let update = updates.removeFirst()
        if case .searchCompleted = update.trigger, let beforeCompletion {
            completionRequested.signal()
            do {
                try await beforeCompletion.wait()
            } catch {
                Issue.record(error)
                return nil
            }
        }
        return update
    }
}

private enum MembershipReadFailure: Error {
    case page
    case group
}
