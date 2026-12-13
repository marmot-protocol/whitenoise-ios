import Foundation
import MarmotKit
import SwiftUI
import Synchronization
import Testing
@testable import whitenoise_ios

/// Test double for off-MainActor chat-list message search reads.
private final class ChatListMessageSearchClientDouble: ChatListMessageSearchClient {
    struct TimelineCall: Equatable, Sendable {
        let accountRef: String
        let query: TimelineMessageQueryFfi
        let ranOnMainThread: Bool
    }

    private struct State {
        var prefilteredGroupIds: [String]?
        var textMatchedGroupIds: Set<String>?
        var pagesByGroup: [String: [TimelinePageFfi]] = [:]
        var timelineCalls: [TimelineCall] = []
        var customTimelineHandler: (@Sendable (String, TimelineMessageQueryFfi) async throws -> TimelinePageFfi)?
    }

    private let state = Mutex(State())

    func setPrefilteredGroupIds(_ ids: [String]?) {
        state.withLock { $0.prefilteredGroupIds = ids }
    }

    func setTextMatchedGroupIds(_ ids: Set<String>?) {
        state.withLock { $0.textMatchedGroupIds = ids }
    }

    func setPages(_ pages: [TimelinePageFfi], forGroup groupIdHex: String) {
        state.withLock { $0.pagesByGroup[groupIdHex] = pages }
    }

    func setTimelineHandler(
        _ handler: (@Sendable (String, TimelineMessageQueryFfi) async throws -> TimelinePageFfi)?
    ) {
        state.withLock { $0.customTimelineHandler = handler }
    }

    var timelineCalls: [TimelineCall] {
        state.withLock { $0.timelineCalls }
    }

    func messageSearchCandidateGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> [String]? {
        state.withLock { $0.prefilteredGroupIds }
    }

    func textMatchedGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> Set<String>? {
        state.withLock { $0.textMatchedGroupIds }
    }

    func timelineMessages(
        accountRef: String,
        query: TimelineMessageQueryFfi
    ) async throws -> TimelinePageFfi {
        let onMain = Thread.isMainThread
        let (handler, nextPage) = state.withLock { state -> (
            (@Sendable (String, TimelineMessageQueryFfi) async throws -> TimelinePageFfi)?,
            TimelinePageFfi?
        ) in
            state.timelineCalls.append(
                TimelineCall(accountRef: accountRef, query: query, ranOnMainThread: onMain)
            )
            if let handler = state.customTimelineHandler {
                return (handler, nil)
            }
            guard let groupId = query.groupIdHex,
                  var pages = state.pagesByGroup[groupId],
                  !pages.isEmpty
            else {
                return (nil, TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false))
            }
            let page = pages.removeFirst()
            state.pagesByGroup[groupId] = pages
            return (nil, page)
        }
        if let handler {
            return try await handler(accountRef, query)
        }
        return nextPage ?? TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false)
    }
}

struct ChatListSearchTests {

    // MARK: - Basic matching

    @Test func matchingIgnoresCaseAndDiacritics() {
        #expect(ChatListSearch.matches(query: "elodie", in: "Élodie and Alice"))
        #expect(ChatListSearch.matches(query: "ALICE", in: "Élodie and Alice"))
        #expect(!ChatListSearch.matches(query: "bob", in: "Élodie and Alice"))
    }

    @Test func blankSearchMatchesEveryRow() {
        #expect(ChatListSearch.matches(query: "  \n", in: "Anything"))
    }

    @Test func itemSearchHaystackIncludesGroupDescription() {
        let row = chatListRow(
            groupIdHex: hex("a1"),
            title: "Core Team",
            lastMessage: chatListPreview(messageIdHex: hex("b1"), plaintext: "See you tomorrow")
        )
        let item = ChatsListViewModel.Item(
            row: row,
            avatarURL: nil,
            title: "Core Team",
            groupDescription: "Release coordination for Q4"
        )
        #expect(ChatListSearch.matches(query: "coordination", in: item.chatSearchHaystack))
        #expect(ChatListSearch.matches(query: "core", in: item.chatSearchHaystack))
        #expect(!ChatListSearch.matches(query: "tomorrow", in: item.chatSearchHaystack))
        #expect(ChatListSearch.matches(query: "tomorrow", in: item.messageSearchHaystack))
        #expect(ChatListSearch.matches(query: "coordination", in: item.searchHaystack))
    }

    // MARK: - Projection, eligibility, edits, and snippets

    @Test func projectionOmitsDeletedExpiredReactionSystemInvalidatedAndBlockedRows() {
        let now = Date(timeIntervalSince1970: 1_000)
        let groupId = hex("aa")
        let blockedSender = hex("99")

        let deleted = timelineRecord(
            messageIdHex: hex("01"),
            groupIdHex: groupId,
            plaintext: "needle deleted",
            timelineAt: 900,
            deleted: true
        )
        var expired = timelineRecord(
            messageIdHex: hex("02"),
            groupIdHex: groupId,
            plaintext: "needle expired",
            timelineAt: 850
        )
        expired.retentionSeconds = 60
        expired.retentionExpiresAt = 999

        let reaction = timelineRecord(
            messageIdHex: hex("03"),
            groupIdHex: groupId,
            plaintext: "needle reaction",
            kind: MessageSemantics.kindReaction,
            tags: [MessageTagFfi(values: ["e", hex("01")])],
            timelineAt: 840
        )
        let system = timelineRecord(
            messageIdHex: hex("04"),
            groupIdHex: groupId,
            plaintext: "needle system",
            kind: MessageSemantics.kindGroupSystem,
            timelineAt: 830,
            groupSystem: GroupSystemEventFfi(
                provenance: .authenticatedGroupState,
                actorDisplayName: nil,
                subjectDisplayName: nil,
                systemType: "member_joined",
                text: "needle system",
                actorAccountIdHex: hex("11"),
                subjectAccountIdHex: hex("22"),
                name: nil,
                oldName: nil,
                oldRetentionSeconds: nil,
                newRetentionSeconds: nil
            )
        )
        let invalidated = timelineRecord(
            messageIdHex: hex("05"),
            groupIdHex: groupId,
            plaintext: "needle losing branch",
            timelineAt: 820,
            invalidationStatus: "LosingBranch"
        )
        let blocked = timelineRecord(
            messageIdHex: hex("06"),
            groupIdHex: groupId,
            sender: blockedSender,
            plaintext: "needle blocked",
            timelineAt: 810
        )
        let unsupported = timelineRecord(
            messageIdHex: hex("07"),
            groupIdHex: groupId,
            plaintext: "needle unknown event",
            kind: 99_999,
            timelineAt: 805
        )
        let agentOp = timelineRecord(
            messageIdHex: hex("08"),
            groupIdHex: groupId,
            plaintext: "needle agent op",
            kind: MessageSemantics.kindAgentOperation,
            timelineAt: 802
        )
        let validOlder = timelineRecord(
            messageIdHex: hex("09"),
            groupIdHex: groupId,
            plaintext: "found the real needle here",
            timelineAt: 800
        )

        let records = [validOlder, agentOp, unsupported, blocked, invalidated, system, reaction, expired, deleted]
        let match = ChatListMessageSearchProjection.newestMatch(
            in: records,
            query: "needle",
            blockedAccountIds: [blockedSender.lowercased()],
            now: now
        )
        #expect(match?.messageIdHex == validOlder.messageIdHex)
        #expect(match?.timelineAt == 800)
    }

    @Test func projectionResolvesEditsAndSkipsSupersededOriginalText() {
        let groupId = hex("aa")
        let original = timelineRecord(
            messageIdHex: hex("10"),
            groupIdHex: groupId,
            plaintext: "secret old phrase",
            timelineAt: 100
        )
        let edit = timelineRecord(
            messageIdHex: hex("11"),
            groupIdHex: groupId,
            plaintext: "updated clean phrase",
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: ["e", hex("10")])],
            timelineAt: 150
        )

        // Superseded original text must no longer match.
        let oldMatch = ChatListMessageSearchProjection.newestMatch(
            in: [original, edit],
            query: "secret"
        )
        #expect(oldMatch == nil)

        // Edited text matches and points at the original message row.
        let newMatch = ChatListMessageSearchProjection.newestMatch(
            in: [original, edit],
            query: "updated"
        )
        #expect(newMatch?.messageIdHex == original.messageIdHex)
        #expect(newMatch?.timelineAt == original.timelineAt)
        #expect(newMatch?.snippet.text.contains("updated") == true)
    }

    @Test func projectionHandlesPollsAndRejectsMalformedPollsAndWireEnvelopes() {
        let malformedPoll = timelineRecord(
            messageIdHex: hex("20"),
            plaintext: "hidden poll payload",
            kind: MessageSemantics.kindPoll,
            timelineAt: 100
        )
        #expect(ChatListMessageSearchProjection.match(in: malformedPoll, query: "hidden") == nil)

        var validPoll = timelineRecord(
            messageIdHex: hex("21"),
            plaintext: "raw fallback",
            kind: MessageSemantics.kindPoll,
            timelineAt: 101
        )
        validPoll.poll = PollProjectionFfi(
            question: "Lunch spot for Friday?",
            options: [],
            pollType: .singleChoice,
            participants: 0,
            localSelection: [],
            creator: hex("11"),
            endsAt: nil,
            open: true
        )
        let pollMatch = ChatListMessageSearchProjection.match(in: validPoll, query: "friday")
        #expect(pollMatch?.messageIdHex == validPoll.messageIdHex)

        let location = timelineRecord(
            messageIdHex: hex("22"),
            plaintext: SharedLocationText.value(latitude: 37.7749, longitude: -122.4194),
            timelineAt: 102
        )
        #expect(ChatListMessageSearchProjection.match(in: location, query: "maps") == nil)
    }

    @Test func snippetBoundsLongTextAndHighlightsMatchedRange() throws {
        let prefix = String(repeating: "alpha ", count: 30)
        let suffix = String(repeating: "omega ", count: 30)
        let body = "\(prefix)\u{202E}Élodie\u{202C} \(suffix)"

        let snippet = try #require(ChatListMessageSnippet.make(
            from: body,
            query: "élodie",
            leadingContext: 16,
            trailingContext: 24,
            maxLength: 80
        ))
        #expect(snippet.text.count <= 80)
        #expect(snippet.text.hasPrefix("…"))
        #expect(snippet.text.hasSuffix("…"))
        #expect(!snippet.text.contains("\u{202E}"))
        let range = try #require(snippet.highlightRange)
        let start = snippet.text.index(snippet.text.startIndex, offsetBy: range.lowerBound)
        let end = snippet.text.index(snippet.text.startIndex, offsetBy: range.upperBound)
        #expect(String(snippet.text[start..<end]) == "Élodie")
        let attributed = snippet.attributedString()
        #expect(String(attributed.characters) == snippet.text)

        // Body search aligns with MDK's case-insensitive literal filter (no diacritic folding).
        #expect(ChatListMessageSnippet.make(from: "Meet at the Café", query: "cafe") == nil)
        #expect(ChatListMessageSnippet.make(from: "Meet at the Café", query: "CAFÉ") != nil)
    }

    @Test func snippetPreservesHighlightForLongAndOverlongQueries() {
        let leading = String(repeating: "prefix ", count: 10)
        let longQuery = String(repeating: "abcdefghij", count: 10) // 100 chars > 96
        let body = "\(leading)\(longQuery) trailing words"

        let longSnippet = ChatListMessageSnippet.make(
            from: body,
            query: longQuery,
            leadingContext: 24,
            trailingContext: 72,
            maxLength: 120
        )
        #expect(longSnippet != nil)
        guard let longSnippet else { return }
        #expect(longSnippet.text.count <= 120)
        #expect(longSnippet.highlightRange != nil)
        if let range = longSnippet.highlightRange {
            let start = longSnippet.text.index(longSnippet.text.startIndex, offsetBy: range.lowerBound)
            let end = longSnippet.text.index(longSnippet.text.startIndex, offsetBy: range.upperBound)
            #expect(String(longSnippet.text[start..<end]) == longQuery)
        }

        let overlongQuery = String(repeating: "x", count: 140)
        let overlongSnippet = ChatListMessageSnippet.make(
            from: "before \(overlongQuery) after",
            query: overlongQuery,
            maxLength: 80
        )
        #expect(overlongSnippet != nil)
        #expect(overlongSnippet?.highlightRange != nil)
        #expect((overlongSnippet?.text.count ?? 0) <= 80)
    }

    @Test func makeRequestHoldsUntilActiveAccountBlockListLoads() {
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "bob",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        // While the active account's block snapshot has not loaded yet, body search holds.
        let held = ChatListMessageSearchController.makeRequest(
            isActive: true,
            isFiltering: true,
            isRuntimeAvailable: true,
            context: context,
            query: "roadmap",
            candidateGroupIds: [hex("a1")],
            blockedAccountIds: nil
        )
        #expect(held == nil)

        // Once the active account's block list arrives, the request uses it.
        let ready = ChatListMessageSearchController.makeRequest(
            isActive: true,
            isFiltering: true,
            isRuntimeAvailable: true,
            context: context,
            query: "roadmap",
            candidateGroupIds: [hex("a1")],
            blockedAccountIds: [hex("99")]
        )
        #expect(ready?.blockedAccountIds == [hex("99")])
        #expect(ready?.context == context)
    }

    @Test func pagingAppliesDeleteAndEditControlRowsAcrossPages() async {
        let groupId = hex("ac")
        let deletedTarget = hex("41")
        let editedTarget = hex("42")
        let survivingOlder = hex("43")

        // Page 1 (newer) holds delete and edit control rows targeting messages on page 2 (older).
        let deleteControl = timelineRecord(
            messageIdHex: hex("51"),
            groupIdHex: groupId,
            plaintext: "",
            kind: MessageSemantics.kindDelete,
            tags: [MessageTagFfi(values: ["e", deletedTarget])],
            timelineAt: 600
        )
        let editControl = timelineRecord(
            messageIdHex: hex("52"),
            groupIdHex: groupId,
            plaintext: "updated clean phrase",
            kind: MessageSemantics.kindEdit,
            tags: [MessageTagFfi(values: ["e", editedTarget])],
            timelineAt: 610
        )
        let deletedOriginal = timelineRecord(
            messageIdHex: deletedTarget,
            groupIdHex: groupId,
            plaintext: "secret deleted message",
            timelineAt: 300
        )
        let editedOriginal = timelineRecord(
            messageIdHex: editedTarget,
            groupIdHex: groupId,
            plaintext: "secret superseded message",
            timelineAt: 250
        )
        let olderValid = timelineRecord(
            messageIdHex: survivingOlder,
            groupIdHex: groupId,
            plaintext: "secret older surviving message",
            timelineAt: 200
        )

        // Searching for "secret" must skip both the page-1 deleted message and the
        // page-1 superseded edit on page 2, landing on the surviving older message.
        let secretClient = ChatListMessageSearchClientDouble()
        secretClient.setPages([
            TimelinePageFfi(messages: [deleteControl, editControl], hasMoreBefore: true, hasMoreAfter: false),
            TimelinePageFfi(messages: [olderValid, editedOriginal, deletedOriginal], hasMoreBefore: false, hasMoreAfter: true)
        ], forGroup: groupId)

        let secretOutcome = await ChatListMessageSearchEngine.searchGroup(
            accountRef: "owner",
            groupIdHex: groupId,
            query: "secret",
            blockedAccountIds: [],
            client: secretClient,
            pageSize: 10,
            maxPagesPerGroup: 4
        )
        guard case .matched(let secretMatch) = secretOutcome else {
            Issue.record("Expected surviving older match, got \(secretOutcome)")
            return
        }
        #expect(secretMatch.messageIdHex == survivingOlder)
        #expect(secretMatch.timelineAt == 200)

        // Searching for the replacement text from the page-1 edit matches the page-2 message.
        let editClient = ChatListMessageSearchClientDouble()
        editClient.setPages([
            TimelinePageFfi(messages: [deleteControl, editControl], hasMoreBefore: true, hasMoreAfter: false),
            TimelinePageFfi(messages: [olderValid, editedOriginal, deletedOriginal], hasMoreBefore: false, hasMoreAfter: true)
        ], forGroup: groupId)

        let editOutcome = await ChatListMessageSearchEngine.searchGroup(
            accountRef: "owner",
            groupIdHex: groupId,
            query: "updated",
            blockedAccountIds: [],
            client: editClient,
            pageSize: 10,
            maxPagesPerGroup: 4
        )
        guard case .matched(let editMatch) = editOutcome else {
            Issue.record("Expected cross-page edited match, got \(editOutcome)")
            return
        }
        #expect(editMatch.messageIdHex == editedTarget)
        #expect(editMatch.timelineAt == 250)
        #expect(editMatch.snippet.text.contains("updated"))
    }

    @Test func blockedDirectPeerStatusTextExcludedFromMessageSearch() {
        let row = chatListRow(
            groupIdHex: hex("a9"),
            title: "Mallory",
            lastMessage: chatListPreview(messageIdHex: hex("b9"), plaintext: "Earlier text"),
            conversationKind: .direct
        )
        let item = ChatsListViewModel.Item(
            row: row,
            avatarURL: nil,
            title: "Mallory",
            isDirectMessage: true,
            isBlockedDirectPeer: true
        )
        #expect(item.isBlockedDirectPeer)
        #expect(item.previewText == L10n.string("You blocked this user"))
        #expect(!ChatListSearch.matches(query: "blocked", in: item.messageSearchHaystack))
        #expect(!ChatListSearch.matches(query: "blocked", in: item.searchHaystack))
        #expect(ChatListSearch.matches(query: "mallory", in: item.chatSearchHaystack))
    }

    @Test func bodyOnlyMatchUsesMatchedMessageTimestampNotChatLatestTimestamp() {
        let row = chatListRow(
            groupIdHex: hex("a2"),
            title: "Project Chat",
            lastMessage: chatListPreview(messageIdHex: hex("b2"), plaintext: "Latest message", timelineAt: 9_000)
        )
        let item = ChatsListViewModel.Item(row: row, avatarURL: nil, title: "Project Chat")
        let snippet = ChatListMessageSnippet.make(from: "Older invoice attached", query: "invoice")!
        let match = ChatListMessageMatch(
            groupIdHex: item.id,
            messageIdHex: hex("c2"),
            sender: hex("11"),
            timelineAt: 1_234,
            query: "invoice",
            snippet: snippet
        )

        #expect(ChatRow.timestampDate(for: item, bodyMatch: nil) == Date(timeIntervalSince1970: 9_000))
        #expect(ChatRow.timestampDate(for: item, bodyMatch: match) == Date(timeIntervalSince1970: 1_234))
    }

    @Test func sectionsSeparateChatsAndMessagesWhilePreservingFastSyncResults() throws {
        let directChatRow = chatListRow(
            groupIdHex: hex("01"),
            title: "Alpha Alice",
            conversationKind: .direct
        )
        let groupChatRow = chatListRow(
            groupIdHex: hex("02"),
            title: "Alpha Team",
            conversationKind: .group
        )
        let previewOnlyRow = chatListRow(
            groupIdHex: hex("03"),
            title: "General",
            lastMessage: chatListPreview(messageIdHex: hex("b3"), plaintext: "alpha release notes"),
            conversationKind: .group
        )
        let olderBodyRow = chatListRow(
            groupIdHex: hex("04"),
            title: "Bob",
            conversationKind: .direct
        )
        let descMatchGroupRow = chatListRow(
            groupIdHex: hex("05"),
            title: "Ops",
            conversationKind: .group
        )

        let items = [
            ChatsListViewModel.Item(row: directChatRow, avatarURL: nil, title: "Alpha Alice", isDirectMessage: true),
            ChatsListViewModel.Item(row: groupChatRow, avatarURL: nil, title: "Alpha Team", isDirectMessage: false),
            ChatsListViewModel.Item(row: previewOnlyRow, avatarURL: nil, title: "General", isDirectMessage: false),
            ChatsListViewModel.Item(row: olderBodyRow, avatarURL: nil, title: "Bob", isDirectMessage: true),
            ChatsListViewModel.Item(row: descMatchGroupRow, avatarURL: nil, title: "Ops", isDirectMessage: false)
        ]

        // While async search is pending: title hits -> Chats, preview hits -> Messages.
        let pending = ChatListSearchResultMerger.sections(
            scopedItems: items,
            query: "alpha",
            id: \.id,
            chatHaystack: \.chatSearchHaystack,
            messageHaystack: \.messageSearchHaystack,
            textMatchedGroupIds: [],
            bodyMatchesByGroupId: [:]
        )
        #expect(pending.chats.map(\.id) == [hex("01"), hex("02")])
        try #require(pending.messages.map(\.item.id) == [hex("03")])
        #expect(pending.messages[0].bodyMatch == nil)

        // Once async search finishes, Chats holds direct & group title/description hits,
        // and Messages holds matching message bodies across all chats.
        let groupBodyMatch = ChatListMessageMatch(
            groupIdHex: hex("02"),
            messageIdHex: hex("92"),
            sender: hex("11"),
            timelineAt: 300,
            query: "alpha",
            snippet: ChatListMessageSnippet.make(from: "alpha kickoff", query: "alpha")!
        )
        let directOlderBodyMatch = ChatListMessageMatch(
            groupIdHex: hex("04"),
            messageIdHex: hex("94"),
            sender: hex("11"),
            timelineAt: 200,
            query: "alpha",
            snippet: ChatListMessageSnippet.make(from: "older alpha message", query: "alpha")!
        )
        let completed = ChatListSearchResultMerger.sections(
            scopedItems: items,
            query: "alpha",
            id: \.id,
            chatHaystack: \.chatSearchHaystack,
            messageHaystack: \.messageSearchHaystack,
            textMatchedGroupIds: [hex("05")],
            bodyMatchesByGroupId: [hex("02"): groupBodyMatch, hex("04"): directOlderBodyMatch]
        )
        try #require(completed.chats.map(\.id) == [hex("01"), hex("02"), hex("05")])
        try #require(completed.messages.map(\.item.id) == [hex("02"), hex("03"), hex("04")])
        #expect(completed.messages[0].bodyMatch == groupBodyMatch)
        #expect(completed.messages[1].bodyMatch == nil)
        #expect(completed.messages[2].bodyMatch == directOlderBodyMatch)

        // Message rows use section-qualified IDs so overlap with Chats never collides in List.
        #expect(completed.messages[0].id != completed.chats[1].id)
        #expect(completed.messages[0].id == ChatListSearchResultMerger.messageRowId(for: hex("02")))

        // uniqueRows deduplicates overlapping chats in Chats -> Messages order.
        let unique = completed.uniqueRows(id: \.id)
        #expect(unique.map(\.item.id) == [hex("01"), hex("02"), hex("05"), hex("03"), hex("04")])
        #expect(unique.last?.bodyMatch == directOlderBodyMatch)
    }

    // MARK: - Pagination & fallback

    @Test func pagingWalksBackwardsPastIneligibleMatchesUntilOlderEligibleHit() async throws {
        let groupId = hex("aa")
        let client = ChatListMessageSearchClientDouble()
        let newestIneligible = timelineRecord(
            messageIdHex: hex("30"),
            groupIdHex: groupId,
            plaintext: "roadmap deleted",
            timelineAt: 500,
            deleted: true
        )
        let olderEligible = timelineRecord(
            messageIdHex: hex("20"),
            groupIdHex: groupId,
            plaintext: "Q3 roadmap milestone",
            timelineAt: 200
        )
        client.setPages([
            TimelinePageFfi(messages: [newestIneligible], hasMoreBefore: true, hasMoreAfter: false),
            TimelinePageFfi(messages: [olderEligible], hasMoreBefore: false, hasMoreAfter: true)
        ], forGroup: groupId)

        let outcome = await ChatListMessageSearchEngine.searchGroup(
            accountRef: "owner",
            groupIdHex: groupId,
            query: "roadmap",
            blockedAccountIds: [],
            client: client,
            pageSize: 10,
            maxPagesPerGroup: 4
        )

        guard case .matched(let match) = outcome else {
            Issue.record("Expected matched outcome, got \(outcome)")
            return
        }
        #expect(match.messageIdHex == olderEligible.messageIdHex)
        #expect(match.timelineAt == 200)
        let calls = client.timelineCalls
        try #require(calls.count == 2)
        #expect(calls[0].query.before == nil)
        #expect(calls[1].query.before == newestIneligible.timelineAt)
        #expect(calls[1].query.beforeMessageId == newestIneligible.messageIdHex)
    }

    @Test func searchFallsBackToCandidateGroupsWhenPrefilterIsNotReadyAndRespectsScope() async {
        let inScopeGroup = hex("a1")
        let outOfScopeGroup = hex("a2")
        let client = ChatListMessageSearchClientDouble()
        client.setPrefilteredGroupIds(nil)
        client.setPages([
            TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("51"),
                        groupIdHex: inScopeGroup,
                        plaintext: "budget review",
                        timelineAt: 300
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        ], forGroup: inScopeGroup)
        client.setPages([
            TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("52"),
                        groupIdHex: outOfScopeGroup,
                        plaintext: "budget archived",
                        timelineAt: 400
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        ], forGroup: outOfScopeGroup)

        let output = await ChatListMessageSearchEngine.search(
            accountRef: "owner",
            view: .chats,
            query: "budget",
            candidateGroupIds: [inScopeGroup],
            blockedAccountIds: [],
            client: client
        )

        #expect(Set(output.bodyMatchesByGroupId.keys) == [inScopeGroup])
        #expect(output.bodyMatchesByGroupId[outOfScopeGroup] == nil)
    }

    // MARK: - Off-MainActor, debounce, cancellation, stale-generation, invalidation

    @Test @MainActor func controllerRunsTimelineReadsOffMainActorAndCancelsDebouncedQueries() async throws {
        let sleeper = ControlledSleeper()
        let client = ChatListMessageSearchClientDouble()
        let groupId = hex("b1")
        client.setPages([
            TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("61"),
                        groupIdHex: groupId,
                        plaintext: "final query match",
                        timelineAt: 700
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        ], forGroup: groupId)

        let controller = ChatListMessageSearchController(
            debounceDuration: .milliseconds(200),
            sleep: { try await sleeper.sleep($0) }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        controller.update(
            request: .init(context: context, query: "fin", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await eventually { sleeper.sleepingCount == 1 }

        // Typing a newer query cancels the debounced first query before it hits storage.
        controller.update(
            request: .init(context: context, query: "final", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await eventually { sleeper.cancelledCount == 1 && sleeper.sleepingCount == 1 }
        #expect(client.timelineCalls.isEmpty)

        // Reordering candidate IDs for the same set must not cancel the in-flight search.
        let secondGroup = hex("b2")
        let twoGroupClient = ChatListMessageSearchClientDouble()
        let twoGroupController = ChatListMessageSearchController(
            debounceDuration: .milliseconds(200),
            sleep: { try await sleeper.sleep($0) }
        )
        twoGroupController.update(
            request: .init(context: context, query: "final", candidateGroupIds: [groupId, secondGroup], blockedAccountIds: []),
            clientProvider: { twoGroupClient }
        )
        try await eventually { sleeper.sleepingCount == 2 }
        twoGroupController.update(
            request: .init(context: context, query: "final", candidateGroupIds: [secondGroup, groupId], blockedAccountIds: []),
            clientProvider: { twoGroupClient }
        )
        #expect(sleeper.cancelledCount == 1)

        sleeper.releaseAll()
        try await eventually { !controller.isSearching && !twoGroupController.isSearching }

        #expect(controller.bodyMatchesByGroupId[groupId]?.messageIdHex == hex("61"))
        #expect(client.timelineCalls.allSatisfy { $0.query.search == "final" && !$0.ranOnMainThread })
    }

    @Test @MainActor func staleInFlightGenerationCannotOverwriteNewerQueryResults() async throws {
        let groupId = hex("c1")
        let firstStarted = TestLatch()
        let releaseFirst = TestLatch()
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, query in
            if query.search == "first" {
                firstStarted.signal()
                await releaseFirst.hold()
                return TimelinePageFfi(
                    messages: [
                        timelineRecord(
                            messageIdHex: hex("71"),
                            groupIdHex: groupId,
                            plaintext: "first stale result",
                            timelineAt: 100
                        )
                    ],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("72"),
                        groupIdHex: groupId,
                        plaintext: "second fresh result",
                        timelineAt: 200
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(debounceDuration: .zero)
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        let firstTask = controller.update(
            request: .init(context: context, query: "first", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await firstStarted.wait()

        // Supersede while first is still blocked in flight.
        let secondTask = controller.update(
            request: .init(context: context, query: "second", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        await secondTask?.value
        #expect(!controller.isSearching)
        #expect(controller.bodyMatchesByGroupId[groupId]?.messageIdHex == hex("72"))

        // Release the older query, wait for its task to finish, and verify it never overwrites the newer result.
        releaseFirst.signal()
        await firstTask?.value
        #expect(controller.bodyMatchesByGroupId[groupId]?.messageIdHex == hex("72"))
    }

    @Test @MainActor func controllerDropsExpiredSnippetsAndRefreshesWithOlderMatch() async throws {
        final class Clock: Sendable {
            private let current = Mutex(Date(timeIntervalSince1970: 1_000))
            var now: Date { current.withLock { $0 } }
            func set(_ date: Date) { current.withLock { $0 = date } }
        }

        let clock = Clock()
        let sleeper = ControlledSleeper()
        let groupId = hex("d2")
        let client = ChatListMessageSearchClientDouble()
        var expiring = timelineRecord(
            messageIdHex: hex("82"),
            groupIdHex: groupId,
            plaintext: "expiring roadmap note",
            timelineAt: 950
        )
        expiring.retentionSeconds = 60
        expiring.retentionExpiresAt = 1_010
        let olderPermanent = timelineRecord(
            messageIdHex: hex("83"),
            groupIdHex: groupId,
            plaintext: "permanent roadmap note",
            timelineAt: 800
        )
        client.setTimelineHandler { _, _ in
            TimelinePageFfi(
                messages: [olderPermanent, expiring],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(
            debounceDuration: .zero,
            sleep: { try await sleeper.sleep($0) },
            now: { clock.now }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )
        let initialTask = controller.update(
            request: .init(context: context, query: "roadmap", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        await initialTask?.value
        #expect(controller.bodyMatchesByGroupId[groupId]?.messageIdHex == expiring.messageIdHex)
        #expect(controller.bodyMatchesByGroupId[groupId]?.retentionExpiresAt == Date(timeIntervalSince1970: 1_010))

        // Wait for the expiry timer to park, then advance the clock past expiry and release it.
        try await eventually { sleeper.sleepingCount == 1 }
        clock.set(Date(timeIntervalSince1970: 1_010))
        sleeper.releaseAll()
        try await eventually {
            controller.bodyMatchesByGroupId[groupId]?.messageIdHex == olderPermanent.messageIdHex
        }
        #expect(controller.bodyMatchesByGroupId[groupId]?.retentionExpiresAt == nil)
    }

    @Test @MainActor func failedTimelineReadRetainsOtherGroupsAndAllowsRetry() async throws {
        enum SampleError: Error { case transient }
        let failingGroup = hex("d3")
        let healthyGroup = hex("d4")
        let shouldFail = Mutex(true)
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, query in
            if query.groupIdHex == failingGroup {
                if shouldFail.withLock({ $0 }) {
                    throw SampleError.transient
                }
                return TimelinePageFfi(
                    messages: [
                        timelineRecord(
                            messageIdHex: hex("84"),
                            groupIdHex: failingGroup,
                            plaintext: "recovered invoice",
                            timelineAt: 600
                        )
                    ],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("85"),
                        groupIdHex: healthyGroup,
                        plaintext: "healthy invoice",
                        timelineAt: 500
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(debounceDuration: .zero)
        let request = ChatListMessageSearchController.Request(
            context: .init(accountRef: "owner", runtimeGeneration: 1, erasureGeneration: 0, view: .chats),
            query: "invoice",
            candidateGroupIds: [failingGroup, healthyGroup],
            blockedAccountIds: []
        )

        let firstTask = controller.update(request: request, clientProvider: { client })
        await firstTask?.value
        #expect(controller.hadIncompleteResults)
        #expect(controller.bodyMatchesByGroupId[healthyGroup]?.messageIdHex == hex("85"))
        #expect(controller.bodyMatchesByGroupId[failingGroup] == nil)

        // Retrying the exact same request must re-run because the previous read was incomplete.
        shouldFail.withLock { $0 = false }
        let retryTask = controller.update(request: request, clientProvider: { client })
        await retryTask?.value
        #expect(!controller.hadIncompleteResults)
        #expect(controller.bodyMatchesByGroupId[failingGroup]?.messageIdHex == hex("84"))
        #expect(controller.bodyMatchesByGroupId[healthyGroup]?.messageIdHex == hex("85"))
    }

    @Test @MainActor func blockingSenderDropsRetainedSnippetImmediately() async throws {
        let groupId = hex("d5")
        let blockedSender = hex("ab")
        let sleeper = ControlledSleeper()
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, _ in
            TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("86"),
                        groupIdHex: groupId,
                        sender: blockedSender,
                        plaintext: "blocked sender note",
                        timelineAt: 700
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(
            debounceDuration: .milliseconds(200),
            sleep: { try await sleeper.sleep($0) }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )
        let firstTask = controller.update(
            request: .init(context: context, query: "note", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        await firstTask?.value
        #expect(controller.bodyMatchesByGroupId[groupId]?.sender == blockedSender)

        // Blocking the sender while the search stays open drops their snippet before debounce finishes.
        let blockedTask = controller.update(
            request: .init(
                context: context,
                query: "note",
                candidateGroupIds: [groupId],
                blockedAccountIds: [blockedSender.uppercased()]
            ),
            clientProvider: { client }
        )
        #expect(controller.bodyMatchesByGroupId[groupId] == nil)
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        await blockedTask?.value
        #expect(controller.bodyMatchesByGroupId[groupId] == nil)
    }

    @Test @MainActor func inFlightSearchDoesNotRestoreGroupRemovedMidScan() async throws {
        let removedGroup = hex("d6")
        let keptGroup = hex("d7")
        let started = TestLatch()
        let release = TestLatch()
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, query in
            if query.groupIdHex == removedGroup {
                started.signal()
                await release.hold()
                return TimelinePageFfi(
                    messages: [
                        timelineRecord(
                            messageIdHex: hex("87"),
                            groupIdHex: removedGroup,
                            plaintext: "deleted group match",
                            timelineAt: 400
                        )
                    ],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("88"),
                        groupIdHex: keptGroup,
                        plaintext: "kept group match",
                        timelineAt: 500
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(debounceDuration: .zero)
        let task = controller.update(
            request: .init(
                context: .init(accountRef: "owner", runtimeGeneration: 1, erasureGeneration: 0, view: .chats),
                query: "match",
                candidateGroupIds: [removedGroup, keptGroup],
                blockedAccountIds: []
            ),
            clientProvider: { client }
        )
        try await started.wait()

        controller.removeGroup(removedGroup)
        release.signal()
        await task?.value

        #expect(controller.bodyMatchesByGroupId[removedGroup] == nil)
        #expect(controller.bodyMatchesByGroupId[keptGroup]?.messageIdHex == hex("88"))
    }

    @Test @MainActor func invalidatesOnScopeAccountRemovalAndDestructiveWipe() async throws {
        let groupId = hex("d1")
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, _ in
            TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("81"),
                        groupIdHex: groupId,
                        plaintext: "invoice copy",
                        timelineAt: 500
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let sleeper = ControlledSleeper()
        let controller = ChatListMessageSearchController(
            debounceDuration: .milliseconds(200),
            sleep: { try await sleeper.sleep($0) }
        )
        let activeContext = ChatListMessageSearchController.ScopeContext(
            accountRef: "alice",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )
        controller.update(
            request: .init(context: activeContext, query: "invoice", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { !controller.isSearching }
        #expect(controller.bodyMatchesByGroupId[groupId] != nil)

        // Chat removal drops only that chat's result immediately.
        controller.removeGroup(groupId)
        #expect(controller.bodyMatchesByGroupId[groupId] == nil)

        // Repopulate and switch scope (Active -> Archived): stale results clear immediately before debounce completes.
        controller.update(
            request: .init(context: activeContext, query: "invoice", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { !controller.isSearching && controller.bodyMatchesByGroupId[groupId] != nil }

        let archivedContext = ChatListMessageSearchController.ScopeContext(
            accountRef: "alice",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .archived
        )
        controller.update(
            request: .init(context: archivedContext, query: "invoice", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        #expect(controller.bodyMatchesByGroupId.isEmpty)

        // Account switch clears results immediately.
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { !controller.isSearching && controller.bodyMatchesByGroupId[groupId] != nil }
        let otherAccountContext = ChatListMessageSearchController.ScopeContext(
            accountRef: "bob",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .archived
        )
        controller.update(
            request: .init(context: otherAccountContext, query: "invoice", candidateGroupIds: [groupId], blockedAccountIds: []),
            clientProvider: { client }
        )
        #expect(controller.bodyMatchesByGroupId.isEmpty)

        // Destructive wipe invalidation clears all state.
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { !controller.isSearching && controller.bodyMatchesByGroupId[groupId] != nil }
        controller.invalidate()
        #expect(controller.bodyMatchesByGroupId.isEmpty)
        #expect(controller.activeQuery.isEmpty)
        #expect(!controller.isSearching)
    }

    // MARK: - Target navigation & centering

    @Test @MainActor func targetNavigationCentersBodyMatchAndPreservesUnreadForOrdinaryOpens() {
        let snippet = ChatListMessageSnippet.make(from: "The name of my mum is chike", query: "Th")!
        let match = ChatListMessageMatch(
            groupIdHex: hex("e1"),
            messageIdHex: hex("f1"),
            sender: hex("11"),
            timelineAt: 500,
            query: "Th",
            snippet: snippet
        )

        let bodyTarget = ChatListSearchResultMerger.navigationMessageTarget(
            firstUnreadMessageIdHex: hex("aa"),
            bodyMatch: match
        )
        #expect(bodyTarget.messageIdHex == hex("f1"))
        #expect(bodyTarget.unreadMessageIdHex == nil)
        #expect(bodyTarget.searchHighlightQuery == "Th")

        let fallbackPreviewTarget = ChatListSearchResultMerger.navigationMessageTarget(
            firstUnreadMessageIdHex: hex("aa"),
            bodyMatch: nil,
            fallbackMatchedMessageIdHex: hex("f2"),
            fallbackSearchQuery: "  The name of my mum  "
        )
        #expect(fallbackPreviewTarget.messageIdHex == hex("f2"))
        #expect(fallbackPreviewTarget.unreadMessageIdHex == nil)
        #expect(fallbackPreviewTarget.searchHighlightQuery == "The name of my mum")

        let ordinaryTarget = ChatListSearchResultMerger.navigationMessageTarget(
            firstUnreadMessageIdHex: hex("aa"),
            bodyMatch: nil
        )
        #expect(ordinaryTarget.messageIdHex == hex("aa"))
        #expect(ordinaryTarget.unreadMessageIdHex == hex("aa"))
        #expect(ordinaryTarget.searchHighlightQuery == nil)

        // ConversationSearchHighlightPolicy highlights only the jumped-to message in yellow
        // and yields to active in-conversation search (cyan).
        let jumpedRow = ConversationSearchHighlightPolicy.selection(
            rowItemID: "row-1",
            rowMessageIdHex: hex("f1"),
            inConversationSearchActive: false,
            inConversationSearchQuery: nil,
            inConversationMatchingIDs: [],
            jumpTargetMessageIdHex: hex("f1"),
            jumpSearchQuery: "Th"
        )
        #expect(jumpedRow == .init(query: "Th", isChatListJump: true))

        let otherRow = ConversationSearchHighlightPolicy.selection(
            rowItemID: "row-2",
            rowMessageIdHex: hex("f9"),
            inConversationSearchActive: false,
            inConversationSearchQuery: nil,
            inConversationMatchingIDs: [],
            jumpTargetMessageIdHex: hex("f1"),
            jumpSearchQuery: "Th"
        )
        #expect(otherRow == .init(query: nil, isChatListJump: false))

        let inConversationOverride = ConversationSearchHighlightPolicy.selection(
            rowItemID: "row-1",
            rowMessageIdHex: hex("f1"),
            inConversationSearchActive: true,
            inConversationSearchQuery: "chike",
            inConversationMatchingIDs: ["row-1"],
            jumpTargetMessageIdHex: hex("f1"),
            jumpSearchQuery: "Th"
        )
        #expect(inConversationOverride == .init(query: "chike", isChatListJump: false))

        // Highlighting applies to letters ("Th"), words ("chike"), and full sentences.
        let body = AttributedString("The name of my mum is chike")
        for query in ["Th", "chike", "The name of my mum is chike"] {
            let highlighted = body.highlightingTimelineMatches(query)
            let markedText = highlighted.runs
                .filter { $0[TimelineMatchAttribute.self] == true }
                .map { String(highlighted[$0.range].characters) }
                .joined()
            #expect(markedText.localizedCaseInsensitiveCompare(query) == .orderedSame)
        }

        // Explicit target jump centers the message; first-unread keeps unread divider at top.
        #expect(
            TimelineInitialTargetScrollPolicy.initialItemAnchor(
                anchorKind: .message,
                openingMessageId: hex("f1")
            ) == .center
        )
        #expect(
            TimelineInitialTargetScrollPolicy.initialItemAnchor(
                anchorKind: .firstUnread,
                openingMessageId: nil
            ) == .top
        )

        // Explicit jump gets a distinct view identity so even an already-open split chat re-centers.
        let jumpNav1 = ChatsListView.ChatNavigationTarget(
            groupIdHex: hex("e1"),
            messageIdHex: hex("f1"),
            unreadMessageIdHex: nil
        )
        let jumpNav2 = ChatsListView.ChatNavigationTarget(
            groupIdHex: hex("e1"),
            messageIdHex: hex("f1"),
            unreadMessageIdHex: nil
        )
        #expect(ChatDestinationIdentity.viewId(for: jumpNav1) != ChatDestinationIdentity.viewId(for: jumpNav2))

        let ordinaryNav = ChatsListView.ChatNavigationTarget(
            groupIdHex: hex("e1"),
            messageIdHex: hex("aa"),
            unreadMessageIdHex: hex("aa")
        )
        #expect(ChatDestinationIdentity.viewId(for: ordinaryNav) == hex("e1"))

        // Preserving navigationId keeps a jump's view identity stable across reader restoration.
        let restoredJump = ChatsListView.ChatNavigationTarget(
            groupIdHex: jumpNav1.groupIdHex,
            messageIdHex: hex("f9"),
            unreadMessageIdHex: jumpNav1.unreadMessageIdHex,
            navigationId: jumpNav1.navigationId
        )
        #expect(ChatDestinationIdentity.viewId(for: restoredJump) == ChatDestinationIdentity.viewId(for: jumpNav1))

        // NavigationState.presentChat forwards the exact target message ID.
        let nav = NavigationState()
        _ = nav.presentChat(groupIdHex: hex("e1"), messageIdHex: "  \(hex("f1"))  ")
        #expect(nav.pendingChatId == hex("e1"))
        #expect(nav.pendingChatMessageIdHex == hex("f1"))
    }

    @Test @MainActor func retentionDeadlineDropsRetainedSnippetWhileReplacementReadIsPending() async throws {
        final class Clock: Sendable {
            private let current = Mutex(Date(timeIntervalSince1970: 1_000))
            var now: Date { current.withLock { $0 } }
            func set(_ date: Date) { current.withLock { $0 = date } }
        }

        let clock = Clock()
        let sleeper = ControlledSleeper()
        let groupA = hex("e2")
        let groupB = hex("e3")
        let holdSecondSearch = TestLatch()
        let secondSearchStarted = TestLatch()
        let client = ChatListMessageSearchClientDouble()

        var expiringA = timelineRecord(
            messageIdHex: hex("91"),
            groupIdHex: groupA,
            plaintext: "expiring deadline match",
            timelineAt: 950
        )
        expiringA.retentionSeconds = 60
        expiringA.retentionExpiresAt = 1_010

        client.setTimelineHandler { _, query in
            if query.groupIdHex == groupB {
                secondSearchStarted.signal()
                await holdSecondSearch.hold()
                return TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false)
            }
            return TimelinePageFfi(messages: [expiringA], hasMoreBefore: false, hasMoreAfter: false)
        }

        let controller = ChatListMessageSearchController(
            debounceDuration: .zero,
            sleep: { try await sleeper.sleep($0) },
            now: { clock.now }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        let firstTask = controller.update(
            request: .init(context: context, query: "deadline", candidateGroupIds: [groupA], blockedAccountIds: []),
            clientProvider: { client }
        )
        await firstTask?.value
        #expect(controller.bodyMatchesByGroupId[groupA]?.messageIdHex == expiringA.messageIdHex)
        try await eventually { sleeper.sleepingCount == 1 }

        // A new chat joins the scope before expiry; the replacement search stays pending.
        clock.set(Date(timeIntervalSince1970: 1_005))
        let pendingTask = controller.update(
            request: .init(context: context, query: "deadline", candidateGroupIds: [groupA, groupB], blockedAccountIds: []),
            clientProvider: { client }
        )
        try await secondSearchStarted.wait()
        #expect(controller.isSearching)
        #expect(controller.bodyMatchesByGroupId[groupA]?.messageIdHex == expiringA.messageIdHex)

        // The deadline arrives while the replacement read is still pending: expired snippet must vanish immediately.
        clock.set(Date(timeIntervalSince1970: 1_010))
        sleeper.releaseAll()
        try await eventually { controller.bodyMatchesByGroupId[groupA] == nil }
        #expect(controller.isSearching)

        holdSecondSearch.signal()
        await pendingTask?.value
        #expect(controller.bodyMatchesByGroupId[groupA] == nil)
    }

    @Test @MainActor func commitRescansGroupWhenMatchExpiresDuringBackgroundScan() async throws {
        final class Clock: Sendable {
            private let current = Mutex(Date(timeIntervalSince1970: 1_000))
            var now: Date { current.withLock { $0 } }
            func set(_ date: Date) { current.withLock { $0 = date } }
        }

        let clock = Clock()
        let groupA = hex("e4")
        let groupB = hex("e5")
        let client = ChatListMessageSearchClientDouble()

        var expiringA = timelineRecord(
            messageIdHex: hex("92"),
            groupIdHex: groupA,
            plaintext: "roadmap expiring mid scan",
            timelineAt: 950
        )
        expiringA.retentionSeconds = 60
        expiringA.retentionExpiresAt = 1_010
        let olderValidA = timelineRecord(
            messageIdHex: hex("93"),
            groupIdHex: groupA,
            plaintext: "roadmap older permanent hit",
            timelineAt: 800
        )
        let validB = timelineRecord(
            messageIdHex: hex("94"),
            groupIdHex: groupB,
            plaintext: "roadmap group B hit",
            timelineAt: 900
        )

        let firstScanForA = Mutex(true)
        client.setTimelineHandler { _, query in
            if query.groupIdHex == groupA {
                let isFirst = firstScanForA.withLock { flag -> Bool in
                    let was = flag
                    flag = false
                    return was
                }
                if isFirst {
                    // Advance past groupA's expiry before commit happens.
                    clock.set(Date(timeIntervalSince1970: 1_010))
                }
                return TimelinePageFfi(
                    messages: [olderValidA, expiringA],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(messages: [validB], hasMoreBefore: false, hasMoreAfter: false)
        }

        let controller = ChatListMessageSearchController(
            debounceDuration: .zero,
            now: { clock.now }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        let task = controller.update(
            request: .init(context: context, query: "roadmap", candidateGroupIds: [groupA, groupB], blockedAccountIds: []),
            clientProvider: { client }
        )
        await task?.value

        // Group B publishes immediately and group A re-scans automatically to surface its older valid match.
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == validB.messageIdHex)
        try await eventually {
            controller.bodyMatchesByGroupId[groupA]?.messageIdHex == olderValidA.messageIdHex
        }
    }

    @Test @MainActor func removingUnrelatedChatDoesNotCancelInFlightExpiryReplacement() async throws {
        final class Clock: Sendable {
            private let current = Mutex(Date(timeIntervalSince1970: 1_000))
            var now: Date { current.withLock { $0 } }
            func set(_ date: Date) { current.withLock { $0 = date } }
        }

        let clock = Clock()
        let sleeper = ControlledSleeper()
        let groupA = hex("e6")
        let groupB = hex("e7")
        let replacementStarted = TestLatch()
        let releaseReplacement = TestLatch()
        let client = ChatListMessageSearchClientDouble()

        var expiringA = timelineRecord(
            messageIdHex: hex("95"),
            groupIdHex: groupA,
            plaintext: "sprint expiring hit",
            timelineAt: 950
        )
        expiringA.retentionSeconds = 60
        expiringA.retentionExpiresAt = 1_010
        let olderValidA = timelineRecord(
            messageIdHex: hex("96"),
            groupIdHex: groupA,
            plaintext: "sprint older hit",
            timelineAt: 800
        )
        let validB = timelineRecord(
            messageIdHex: hex("97"),
            groupIdHex: groupB,
            plaintext: "sprint group B",
            timelineAt: 900
        )

        let groupACalls = Mutex(0)
        client.setTimelineHandler { _, query in
            if query.groupIdHex == groupA {
                let callNumber = groupACalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callNumber >= 2 {
                    replacementStarted.signal()
                    await releaseReplacement.hold()
                }
                return TimelinePageFfi(
                    messages: [olderValidA, expiringA],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(messages: [validB], hasMoreBefore: false, hasMoreAfter: false)
        }

        let controller = ChatListMessageSearchController(
            debounceDuration: .zero,
            sleep: { try await sleeper.sleep($0) },
            now: { clock.now }
        )
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        let task = controller.update(
            request: .init(context: context, query: "sprint", candidateGroupIds: [groupA, groupB], blockedAccountIds: []),
            clientProvider: { client }
        )
        await task?.value
        #expect(controller.bodyMatchesByGroupId[groupA]?.messageIdHex == expiringA.messageIdHex)
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == validB.messageIdHex)

        // Trigger expiry replacement read for group A and hold it in flight.
        try await eventually { sleeper.sleepingCount == 1 }
        clock.set(Date(timeIntervalSince1970: 1_010))
        sleeper.releaseAll()
        try await replacementStarted.wait()

        // Removing unrelated group B must NOT cancel group A's in-flight replacement read.
        controller.removeGroup(groupB)
        #expect(controller.bodyMatchesByGroupId[groupB] == nil)

        releaseReplacement.signal()
        try await eventually {
            controller.bodyMatchesByGroupId[groupA]?.messageIdHex == olderValidA.messageIdHex
        }
        #expect(controller.bodyMatchesByGroupId[groupB] == nil)
    }

    @Test @MainActor func invalidateGroupRefreshesEditedOrDeletedChatWithoutDisturbingOtherGroups() async throws {
        let groupA = hex("e8")
        let groupB = hex("e9")
        let groupAContent = Mutex("original target phrase")
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, query in
            if query.groupIdHex == groupA {
                let text = groupAContent.withLock { $0 }
                guard !text.isEmpty else {
                    return TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false)
                }
                return TimelinePageFfi(
                    messages: [
                        timelineRecord(
                            messageIdHex: hex("98"),
                            groupIdHex: groupA,
                            plaintext: text,
                            timelineAt: 600
                        )
                    ],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("99"),
                        groupIdHex: groupB,
                        plaintext: "unchanged target phrase",
                        timelineAt: 500
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(debounceDuration: .zero)
        let context = ChatListMessageSearchController.ScopeContext(
            accountRef: "owner",
            runtimeGeneration: 1,
            erasureGeneration: 0,
            view: .chats
        )

        let task = controller.update(
            request: .init(context: context, query: "target", candidateGroupIds: [groupA, groupB], blockedAccountIds: []),
            clientProvider: { client }
        )
        await task?.value
        #expect(controller.bodyMatchesByGroupId[groupA]?.messageIdHex == hex("98"))
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("99"))
        let callsBeforeInvalidation = client.timelineCalls.filter { $0.query.groupIdHex == groupB }.count

        // Simulate another member deleting the matched message in group A.
        groupAContent.withLock { $0 = "" }
        controller.invalidateGroup(groupA)
        #expect(controller.bodyMatchesByGroupId[groupA] == nil)
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("99"))

        try await eventually {
            client.timelineCalls.filter { $0.query.groupIdHex == groupA }.count == 2
        }
        #expect(controller.bodyMatchesByGroupId[groupA] == nil)
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("99"))
        #expect(client.timelineCalls.filter { $0.query.groupIdHex == groupB }.count == callsBeforeInvalidation)

        // Verify event-to-invalidation mapping and account matching.
        let groupUpdateEvent = MarmotEventFfi.groupStateUpdated(
            accountIdHex: hex("aa"),
            accountLabel: "owner",
            groupIdHex: groupA
        )
        let invalidation = try #require(ChatListSearchInvalidation.from(groupUpdateEvent))
        #expect(invalidation.kind == .groupStateChanged)
        #expect(invalidation.groupIdHex == groupA)
        #expect(invalidation.matches(accountRef: "owner", accountIdHex: nil))
        #expect(invalidation.matches(accountRef: nil, accountIdHex: hex("aa").uppercased()))
        #expect(!invalidation.matches(accountRef: "other", accountIdHex: hex("bb")))
    }

    @Test @MainActor func incompleteSearchEmptyStateAndRetryPreserveQueryAndPartialResults() async throws {
        #expect(ChatListSearchEmptyState.resolve(isSearching: true, hadIncompleteResults: true) == .searching)
        #expect(ChatListSearchEmptyState.resolve(isSearching: false, hadIncompleteResults: true) == .incomplete)
        #expect(ChatListSearchEmptyState.resolve(isSearching: false, hadIncompleteResults: false) == .noResults)

        enum SampleError: Error { case transient }
        let groupA = hex("ea")
        let groupB = hex("eb")
        let shouldFailA = Mutex(true)
        let client = ChatListMessageSearchClientDouble()
        client.setTimelineHandler { _, query in
            if query.groupIdHex == groupA {
                if shouldFailA.withLock({ $0 }) { throw SampleError.transient }
                return TimelinePageFfi(
                    messages: [
                        timelineRecord(
                            messageIdHex: hex("a1"),
                            groupIdHex: groupA,
                            plaintext: "budget recovered",
                            timelineAt: 600
                        )
                    ],
                    hasMoreBefore: false,
                    hasMoreAfter: false
                )
            }
            return TimelinePageFfi(
                messages: [
                    timelineRecord(
                        messageIdHex: hex("a2"),
                        groupIdHex: groupB,
                        plaintext: "budget partial",
                        timelineAt: 500
                    )
                ],
                hasMoreBefore: false,
                hasMoreAfter: false
            )
        }

        let controller = ChatListMessageSearchController(debounceDuration: .zero)
        let request = ChatListMessageSearchController.Request(
            context: .init(accountRef: "owner", runtimeGeneration: 1, erasureGeneration: 0, view: .chats),
            query: "budget",
            candidateGroupIds: [groupA, groupB],
            blockedAccountIds: []
        )
        let firstTask = controller.update(request: request, clientProvider: { client })
        await firstTask?.value
        #expect(controller.hadIncompleteResults)
        #expect(controller.activeQuery == "budget")
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("a2"))

        shouldFailA.withLock { $0 = false }
        let retryTask = controller.retry(clientProvider: { client })
        // Partial result and query remain preserved while the retry runs.
        #expect(controller.activeQuery == "budget")
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("a2"))
        await retryTask?.value
        #expect(!controller.hadIncompleteResults)
        #expect(controller.bodyMatchesByGroupId[groupA]?.messageIdHex == hex("a1"))
        #expect(controller.bodyMatchesByGroupId[groupB]?.messageIdHex == hex("a2"))
    }

    @Test func fastMessageSearchUsesEligiblePreviewContentOnly() {
        // Poll: ordinary chat row shows "📊 Poll: ...", but searchable preview indexes only the raw question.
        let pollRow = chatListRow(
            groupIdHex: hex("ec"),
            title: "Team",
            lastMessage: chatListPreview(
                messageIdHex: hex("b1"),
                plaintext: "Lunch spot for Friday?",
                kind: MessageSemantics.kindPoll
            )
        )
        let pollItem = ChatsListViewModel.Item(row: pollRow, avatarURL: nil, title: "Team")
        #expect(pollItem.previewText == MessagePreview.pollPreview(question: "Lunch spot for Friday?"))
        #expect(pollItem.searchablePreviewText == "Lunch spot for Friday?")
        #expect(!ChatListSearch.matches(query: "poll", in: pollItem.messageSearchHaystack))
        #expect(ChatListSearch.matches(query: "friday", in: pollItem.messageSearchHaystack))

        // Empty-plaintext poll: row shows fallback label, searchable preview is nil.
        let emptyPollRow = chatListRow(
            groupIdHex: hex("ed"),
            title: "Team",
            lastMessage: chatListPreview(
                messageIdHex: hex("b2"),
                plaintext: "",
                kind: MessageSemantics.kindPoll
            )
        )
        let emptyPollItem = ChatsListViewModel.Item(row: emptyPollRow, avatarURL: nil, title: "Team")
        #expect(emptyPollItem.previewText == L10n.string("New message"))
        #expect(emptyPollItem.searchablePreviewText == nil)
        #expect(!ChatListSearch.matches(query: "new message", in: emptyPollItem.messageSearchHaystack))
        #expect(!ChatListSearch.matches(query: "poll", in: emptyPollItem.messageSearchHaystack))

        // Deleted message: row shows deletion notice, searchable preview is nil.
        var deletedPreview = chatListPreview(messageIdHex: hex("b3"), plaintext: "hidden")
        deletedPreview.deleted = true
        let deletedItem = ChatsListViewModel.Item(
            row: chatListRow(groupIdHex: hex("ee"), title: "Team", lastMessage: deletedPreview),
            avatarURL: nil,
            title: "Team"
        )
        #expect(deletedItem.previewText != nil)
        #expect(deletedItem.searchablePreviewText == nil)
        #expect(deletedItem.messageSearchHaystack.isEmpty)

        // Group system event: row shows system preview, searchable preview is nil.
        var systemPreview = chatListPreview(
            messageIdHex: hex("b4"),
            plaintext: "",
            kind: MessageSemantics.kindGroupSystem
        )
        systemPreview.groupSystem = GroupSystemEventFfi(
            provenance: .authenticatedGroupState,
            actorDisplayName: "Alice",
            subjectDisplayName: "Bob",
            systemType: "member_joined",
            text: "Alice added Bob",
            actorAccountIdHex: hex("11"),
            subjectAccountIdHex: hex("22"),
            name: nil,
            oldName: nil,
            oldRetentionSeconds: nil,
            newRetentionSeconds: nil
        )
        let systemItem = ChatsListViewModel.Item(
            row: chatListRow(groupIdHex: hex("ef"), title: "Team", lastMessage: systemPreview),
            avatarURL: nil,
            title: "Team"
        )
        #expect(systemItem.previewText != nil)
        #expect(systemItem.searchablePreviewText == nil)
        #expect(systemItem.messageSearchHaystack.isEmpty)
    }

    @Test func selectionReconciliationDropsExpiredBodyOnlySearchResult() {
        let survivingGroup = hex("f1")
        let expiredBodyOnlyGroup = hex("f2")

        let beforeExpiry: Set<String> = [survivingGroup, expiredBodyOnlyGroup]
        let selected: Set<String> = [expiredBodyOnlyGroup]
        #expect(ChatListSelection.reconcile(selected, visibleIds: beforeExpiry) == [expiredBodyOnlyGroup])

        // Once the body-only match expires and disappears from visibleRowIds, selection clears.
        let afterExpiry: Set<String> = [survivingGroup]
        #expect(ChatListSelection.reconcile(selected, visibleIds: afterExpiry).isEmpty)
    }
}

@MainActor
@Suite(.serialized, .marmotRuntimeConcurrencyLimit)
struct ChatListMessageSearchBindingTests {
    @Test func olderMessageBodyFoundEndToEndThroughMarmotStorage() async throws {
        try await withTestClient { client in
            let defaults = try #require(UserDefaults(suiteName: "ChatListMessageSearchTests.\(UUID())"))
            let store = ConversationDraftStore(
                legacyFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let state = AppState.test(
                client: client,
                conversationDraftStore: store,
                accountDefaults: defaults,
                erasureDefaults: defaults
            )
            state.setPhase(.ready)
            let watchdog = MarmotFixtureWatchdog.start("Chat-list search binding did not complete", breaking: client)
            defer { watchdog.cancel() }

            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            let group = try await client.createGroupWithOptionsDetailed(
                accountRef: account.label,
                name: "General",
                memberRefs: [],
                options: CreateGroupOptionsFfi(
                    description: "Release coordination for Q4",
                    initialImage: nil,
                    disappearingMessageSecs: 0
                )
            ).requireCreated()

            func send(_ text: String) async throws -> String {
                let revision = try await store.prepareSend(
                    ConversationDraftSnapshot(canonicalText: text, replyToMessageIdHex: nil, mediaAttachments: []),
                    accountRef: account.label,
                    groupIdHex: group.groupIdHex
                )
                let accepted = try await client.sendDraftWithClientToken(
                    accountRef: account.label,
                    revision: revision,
                    attachments: [],
                    clientToken: UUID().uuidString
                )
                await store.finishSend(accountRef: account.label, groupIdHex: group.groupIdHex, accepted: true)
                return accepted.messageIdHex
            }

            let olderMessageId = try await send("Quarterly audit checklist for September")
            let olderRow = try #require(try await client.presentedChatListRow(
                accountRef: account.label,
                groupIdHex: group.groupIdHex
            ))
            let olderSecond = try #require(olderRow.row.lastMessage?.timelineAt)
            // MDK timestamps are whole seconds; wait for the next second so the follow-up
            // message sorts strictly newer than the audit message instead of tie-breaking by ID.
            try await eventually(timeout: .seconds(3)) {
                UInt64(Date().timeIntervalSince1970) > olderSecond
            }
            let newerMessageId = try await send("Thanks, see you tomorrow")

            let row = try #require(try await client.presentedChatListRow(
                accountRef: account.label,
                groupIdHex: group.groupIdHex
            ))
            let latestMessageId = try #require(row.row.lastMessage?.messageIdHex)
            #expect(latestMessageId == newerMessageId)
            #expect(latestMessageId != olderMessageId)

            let output = await ChatListMessageSearchEngine.search(
                accountRef: account.label,
                view: .chats,
                query: "AUDIT",
                candidateGroupIds: [group.groupIdHex],
                blockedAccountIds: [],
                client: client
            )

            #expect(!output.hadIncompleteReads)
            let match = try #require(output.bodyMatchesByGroupId[group.groupIdHex])
            #expect(match.messageIdHex == olderMessageId)
            #expect(match.messageIdHex != latestMessageId)
            #expect(match.snippet.text.localizedCaseInsensitiveContains("audit"))

            // MDK's live .text query matches group descriptions without a separate host cache.
            let descriptionOutput = await ChatListMessageSearchEngine.search(
                accountRef: account.label,
                view: .chats,
                query: "coordination",
                candidateGroupIds: [group.groupIdHex],
                blockedAccountIds: [],
                client: client
            )
            #expect(!descriptionOutput.hadIncompleteReads)
            #expect(descriptionOutput.textMatchedGroupIds.contains(group.groupIdHex))
        }
    }
}
