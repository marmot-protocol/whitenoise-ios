import Foundation
import MarmotKit
import Observation
import SwiftUI

/// Bounded, sanitized single-line excerpt for a chat-list message-body match.
nonisolated struct ChatListMessageSnippet: Equatable, Sendable {
    let text: String
    /// Character offsets (`lowerBound..<upperBound`) of the matched substring in `text`.
    let highlightRange: Range<Int>?

    static let defaultLeadingContext = 24
    static let defaultTrailingContext = 72
    static let defaultMaxLength = 120

    static func make(
        from body: String,
        query: String,
        leadingContext: Int = defaultLeadingContext,
        trailingContext: Int = defaultTrailingContext,
        maxLength: Int = defaultMaxLength,
        locale: Locale = .current
    ) -> ChatListMessageSnippet? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty,
              let sanitized = ContentSanitizer.messagePreviewLine(body, maxLength: ContentSanitizer.maxMessageLength),
              let matchRange = sanitized.range(
                  of: trimmedQuery,
                  options: [.caseInsensitive],
                  locale: locale
              )
        else { return nil }

        let safeLeading = max(0, leadingContext)
        let safeTrailing = max(0, trailingContext)
        let safeMaxLength = max(16, maxLength)
        let matchLength = sanitized.distance(from: matchRange.lowerBound, to: matchRange.upperBound)

        // Reserve space for up to two ellipsis markers and shrink leading/trailing
        // context first so long queries remain intact and highlighted.
        let minContentBudget = max(1, safeMaxLength - 2)
        let effectiveLeading = min(safeLeading, max(0, minContentBudget - matchLength))
        let effectiveTrailing = min(safeTrailing, max(0, minContentBudget - effectiveLeading - matchLength))

        let windowStart = sanitized.index(
            matchRange.lowerBound,
            offsetBy: -effectiveLeading,
            limitedBy: sanitized.startIndex
        ) ?? sanitized.startIndex
        let windowEnd: String.Index
        if matchLength > minContentBudget {
            windowEnd = sanitized.index(
                matchRange.lowerBound,
                offsetBy: minContentBudget,
                limitedBy: matchRange.upperBound
            ) ?? matchRange.upperBound
        } else {
            windowEnd = sanitized.index(
                matchRange.upperBound,
                offsetBy: effectiveTrailing,
                limitedBy: sanitized.endIndex
            ) ?? sanitized.endIndex
        }

        let hasLeadingEllipsis = windowStart > sanitized.startIndex
        let hasTrailingEllipsis = windowEnd < sanitized.endIndex

        var excerpt = String(sanitized[windowStart..<windowEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let ellipsisBudget = (hasLeadingEllipsis ? 1 : 0) + (hasTrailingEllipsis ? 1 : 0)
        let contentBudget = max(1, safeMaxLength - ellipsisBudget)
        var clippedTrailing = hasTrailingEllipsis
        if excerpt.count > contentBudget {
            excerpt = String(excerpt.prefix(contentBudget))
            clippedTrailing = true
        }

        let displayText = (hasLeadingEllipsis ? "…" : "") + excerpt + (clippedTrailing ? "…" : "")
        let highlight: Range<Int>?
        if let range = displayText.range(
            of: trimmedQuery,
            options: [.caseInsensitive],
            locale: locale
        ) {
            let lower = displayText.distance(from: displayText.startIndex, to: range.lowerBound)
            let upper = displayText.distance(from: displayText.startIndex, to: range.upperBound)
            highlight = lower..<upper
        } else if matchLength > minContentBudget, !excerpt.isEmpty {
            let startOffset = hasLeadingEllipsis ? 1 : 0
            highlight = startOffset..<(startOffset + excerpt.count)
        } else {
            highlight = nil
        }

        return ChatListMessageSnippet(text: displayText, highlightRange: highlight)
    }

    func attributedString(
        highlightColor: Color = .primary
    ) -> AttributedString {
        var result = AttributedString(text)
        guard let highlightRange,
              highlightRange.lowerBound >= 0,
              highlightRange.upperBound <= text.count,
              highlightRange.lowerBound < highlightRange.upperBound,
              let start = text.index(text.startIndex, offsetBy: highlightRange.lowerBound, limitedBy: text.endIndex),
              let end = text.index(start, offsetBy: highlightRange.count, limitedBy: text.endIndex),
              let attrStart = AttributedString.Index(start, within: result),
              let attrEnd = AttributedString.Index(end, within: result)
        else { return result }

        result[attrStart..<attrEnd].font = .subheadline.weight(.semibold)
        result[attrStart..<attrEnd].foregroundColor = highlightColor
        return result
    }
}

/// One older-message match surfaced on a chat-list row.
nonisolated struct ChatListMessageMatch: Equatable, Sendable {
    let groupIdHex: String
    let messageIdHex: String
    let sender: String
    let timelineAt: UInt64
    let retentionExpiresAt: Date?
    let query: String
    let snippet: ChatListMessageSnippet

    init(
        groupIdHex: String,
        messageIdHex: String,
        sender: String,
        timelineAt: UInt64,
        retentionExpiresAt: Date? = nil,
        query: String,
        snippet: ChatListMessageSnippet
    ) {
        self.groupIdHex = groupIdHex
        self.messageIdHex = messageIdHex
        self.sender = sender
        self.timelineAt = timelineAt
        self.retentionExpiresAt = retentionExpiresAt
        self.query = query
        self.snippet = snippet
    }

    func isExpired(at now: Date) -> Bool {
        guard let retentionExpiresAt else { return false }
        return retentionExpiresAt <= now
    }
}

/// Pure eligibility, edit-resolution, and snippet-projection logic for chat-list
/// message-body search.
nonisolated enum ChatListMessageSearchProjection {
    typealias SendableMentionResolver = @Sendable (MarkdownNostrEntityFfi) -> String?

    /// Returns whether a timeline row is eligible for chat-list body search.
    static func isEligible(
        _ record: TimelineMessageRecordFfi,
        blockedAccountIds: Set<String> = [],
        now: Date = .now
    ) -> Bool {
        guard !record.messageIdHex.isEmpty else { return false }
        guard !record.deleted else { return false }
        guard record.invalidationStatus == nil else { return false }
        guard record.groupSystem == nil, record.agentItem == nil else { return false }
        if isExpired(record, at: now) { return false }
        if !blockedAccountIds.isEmpty,
           blockedAccountIds.contains(record.sender.lowercased()) {
            return false
        }
        switch MessageSemantics.classify(kind: record.kind, tags: record.tags) {
        case .chat, .reply, .media, .poll:
            return true
        case .reaction, .delete, .edit, .agentActivity, .agentOperation, .groupSystem, .unsupportedEvent, .unknown:
            return false
        }
    }

    static func expiryDate(for record: TimelineMessageRecordFfi) -> Date? {
        guard let duration = record.retentionSeconds, duration > 0,
              let expiresAt = record.retentionExpiresAt
        else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(expiresAt))
    }

    static func isExpired(_ record: TimelineMessageRecordFfi, at now: Date) -> Bool {
        guard let expiresAt = expiryDate(for: record) else { return false }
        return expiresAt <= now
    }

    /// Uses case-insensitive substring matching to stay aligned with MDK's
    /// `.messageText` and `timelineMessages(search:)` storage filters.
    static func bodyMatches(
        query: String,
        in text: String,
        locale: Locale = .current
    ) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return text.range(of: trimmed, options: [.caseInsensitive], locale: locale) != nil
    }

    /// Extracts the searchable display plaintext for an eligible record.
    static func searchableBody(
        for record: TimelineMessageRecordFfi,
        query: String? = nil,
        blockedAccountIds: Set<String> = [],
        mentionDisplayName: SendableMentionResolver? = nil,
        now: Date = .now,
        locale: Locale = .current
    ) -> String? {
        guard isEligible(record, blockedAccountIds: blockedAccountIds, now: now) else {
            return nil
        }

        switch MessageSemantics.classify(kind: record.kind, tags: record.tags) {
        case .poll:
            // Malformed polls (nil projection) must never expose raw plaintext.
            guard let poll = record.poll else { return nil }
            return ContentSanitizer.messagePreviewLine(
                poll.question,
                maxLength: ContentSanitizer.maxMessageLength
            )
        case .chat, .reply, .media:
            if record.sticker != nil, record.plaintext.isEmpty { return nil }
            guard !record.plaintext.isEmpty else { return nil }
            if RemoteGiphyMedia.parse(wireText: record.plaintext) != nil { return nil }
            if SharedLocationText.location(from: record.plaintext) != nil { return nil }

            let flattened = flattenedBody(
                plaintext: record.plaintext,
                tokens: record.contentTokens,
                mentionDisplayName: mentionDisplayName
            )
            // MarkdownPlainText caps flattening at 1,000 characters; fall back
            // to the full projected plaintext when a longer message matches later.
            if let query,
               !bodyMatches(query: query, in: flattened, locale: locale),
               record.plaintext.count > 1000 {
                let fullPlaintext = projectedPlaintext(
                    record.plaintext,
                    mentionDisplayName: mentionDisplayName
                )
                if bodyMatches(query: query, in: fullPlaintext, locale: locale) {
                    return ContentSanitizer.messagePreviewLine(
                        fullPlaintext,
                        maxLength: ContentSanitizer.maxMessageLength
                    )
                }
            }
            return ContentSanitizer.messagePreviewLine(
                flattened,
                maxLength: ContentSanitizer.maxMessageLength
            )
        case .reaction, .delete, .edit, .agentActivity, .agentOperation, .groupSystem, .unsupportedEvent, .unknown:
            return nil
        }
    }

    /// Returns a match if `record` is eligible and its current plaintext matches `query`.
    static func match(
        in record: TimelineMessageRecordFfi,
        query: String,
        blockedAccountIds: Set<String> = [],
        mentionDisplayName: SendableMentionResolver? = nil,
        now: Date = .now,
        locale: Locale = .current
    ) -> ChatListMessageMatch? {
        guard let body = searchableBody(
            for: record,
            query: query,
            blockedAccountIds: blockedAccountIds,
            mentionDisplayName: mentionDisplayName,
            now: now,
            locale: locale
        ),
            let snippet = ChatListMessageSnippet.make(from: body, query: query, locale: locale)
        else { return nil }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatListMessageMatch(
            groupIdHex: record.groupIdHex,
            messageIdHex: record.messageIdHex,
            sender: record.sender,
            timelineAt: record.timelineAt,
            retentionExpiresAt: expiryDate(for: record),
            query: trimmedQuery,
            snippet: snippet
        )
    }

    /// Edit and delete control state accumulated across backward-paginated pages
    /// (newest page first) so a newer delete or edit suppresses or updates an
    /// older message on a subsequent page.
    struct ControlState: Sendable {
        var deletedTargets: Set<String> = []
        var latestEditsByTarget: [String: TimelineMessageRecordFfi] = [:]

        mutating func absorb(_ records: [TimelineMessageRecordFfi]) {
            // Walk newest-first so ties within a page or across newer->older pages
            // keep the newest edit.
            for record in records.reversed() {
                switch MessageSemantics.classify(kind: record.kind, tags: record.tags) {
                case .delete(let target):
                    deletedTargets.insert(target)
                case .edit(let target):
                    if let existing = latestEditsByTarget[target] {
                        if record.timelineAt > existing.timelineAt {
                            latestEditsByTarget[target] = record
                        }
                    } else {
                        latestEditsByTarget[target] = record
                    }
                default:
                    break
                }
            }
        }
    }

    /// Resolves any raw edit/delete control rows present in a page and returns
    /// the newest eligible match (pages are in ascending display order).
    static func newestMatch(
        in records: [TimelineMessageRecordFfi],
        query: String,
        blockedAccountIds: Set<String> = [],
        mentionDisplayName: SendableMentionResolver? = nil,
        now: Date = .now,
        locale: Locale = .current
    ) -> ChatListMessageMatch? {
        var controlState = ControlState()
        return newestMatch(
            in: records,
            query: query,
            controlState: &controlState,
            blockedAccountIds: blockedAccountIds,
            mentionDisplayName: mentionDisplayName,
            now: now,
            locale: locale
        )
    }

    /// Resolves edit/delete control rows using and updating `controlState`
    /// across backward-paginated pages (newest page first).
    static func newestMatch(
        in records: [TimelineMessageRecordFfi],
        query: String,
        controlState: inout ControlState,
        blockedAccountIds: Set<String> = [],
        mentionDisplayName: SendableMentionResolver? = nil,
        now: Date = .now,
        locale: Locale = .current
    ) -> ChatListMessageMatch? {
        controlState.absorb(records)

        for raw in records.reversed() {
            guard !controlState.deletedTargets.contains(raw.messageIdHex) else { continue }
            var resolved = raw
            if let edit = controlState.latestEditsByTarget[raw.messageIdHex] {
                resolved.plaintext = edit.plaintext
                resolved.contentTokens = edit.contentTokens
            }
            if let found = match(
                in: resolved,
                query: query,
                blockedAccountIds: blockedAccountIds,
                mentionDisplayName: mentionDisplayName,
                now: now,
                locale: locale
            ) {
                return found
            }
        }
        return nil
    }

    private static func flattenedBody(
        plaintext: String,
        tokens: MarkdownDocumentFfi,
        mentionDisplayName: SendableMentionResolver?
    ) -> String {
        guard !tokens.blocks.isEmpty else {
            return projectedPlaintext(plaintext, mentionDisplayName: mentionDisplayName)
        }
        return MarkdownPlainText.flatten(tokens, mentionDisplayName: mentionDisplayName) ?? plaintext
    }

    private static func projectedPlaintext(
        _ plaintext: String,
        mentionDisplayName: SendableMentionResolver?
    ) -> String {
        guard let mentionDisplayName else { return plaintext }
        return CanonicalMentionDisplayProjection.project(plaintext) { npub in
            mentionDisplayName(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
        }.text
    }
}

/// Protocol seam for off-MainActor chat-list message search reads.
nonisolated protocol ChatListMessageSearchClient: Sendable {
    /// Optional MDK pre-filter returning group IDs in `view` with a matching
    /// visible message. Returns `nil` when MDK presentation is not ready and the
    /// caller should fall back to scanning scoped candidate groups directly.
    func messageSearchCandidateGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> [String]?

    /// Optional MDK text pre-filter returning group IDs in `view` matching
    /// title, group name, description, or direct-chat peer name.
    func textMatchedGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> Set<String>?

    func timelineMessages(
        accountRef: String,
        query: TimelineMessageQueryFfi
    ) async throws -> TimelinePageFfi
}

extension MarmotClient: ChatListMessageSearchClient {
    func messageSearchCandidateGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> [String]? {
        do {
            return try await marmot.chatListQueryIds(
                accountRef: accountRef,
                query: ChatListViewQueryFfi(
                    view: view,
                    filter: [.messageText(text: query)]
                )
            )
        } catch MarmotKitError.ChatPresentationNotReady {
            return nil
        }
    }

    func textMatchedGroupIds(
        accountRef: String,
        view: ChatListViewFfi,
        query: String
    ) async throws -> Set<String>? {
        do {
            let ids = try await marmot.chatListQueryIds(
                accountRef: accountRef,
                query: ChatListViewQueryFfi(
                    view: view,
                    filter: [.text(text: query)]
                )
            )
            return Set(ids)
        } catch MarmotKitError.ChatPresentationNotReady {
            return nil
        }
    }
}

/// Off-MainActor paginated search over scoped chat message histories.
nonisolated enum ChatListMessageSearchEngine {
    static let defaultPageSize = 25
    static let defaultMaxPagesPerGroup = 8
    static let defaultMaxConcurrentGroups = 4

    struct Cursor: Equatable, Sendable {
        let timelineAt: UInt64
        let messageIdHex: String
    }

    enum GroupSearchOutcome: Equatable, Sendable {
        case matched(ChatListMessageMatch)
        case noMatch
        case failed
    }

    struct Output: Equatable, Sendable {
        let bodyMatchesByGroupId: [String: ChatListMessageMatch]
        let textMatchedGroupIds: Set<String>
        let hadIncompleteReads: Bool

        init(
            bodyMatchesByGroupId: [String: ChatListMessageMatch],
            textMatchedGroupIds: Set<String>,
            hadIncompleteReads: Bool = false
        ) {
            self.bodyMatchesByGroupId = bodyMatchesByGroupId
            self.textMatchedGroupIds = textMatchedGroupIds
            self.hadIncompleteReads = hadIncompleteReads
        }
    }

    /// Searches candidate groups in `view` for `query`. Always runs off-MainActor.
    static func search(
        accountRef: String,
        view: ChatListViewFfi,
        query: String,
        candidateGroupIds: [String],
        blockedAccountIds: Set<String>,
        client: any ChatListMessageSearchClient,
        pageSize: Int = defaultPageSize,
        maxPagesPerGroup: Int = defaultMaxPagesPerGroup,
        maxConcurrentGroups: Int = defaultMaxConcurrentGroups,
        now: Date = .now,
        locale: Locale = .current
    ) async -> Output {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !candidateGroupIds.isEmpty, !Task.isCancelled else {
            return Output(bodyMatchesByGroupId: [:], textMatchedGroupIds: [])
        }

        var hadIncompleteReads = false

        let textMatches: Set<String>
        do {
            if let mdTextMatches = try await client.textMatchedGroupIds(
                accountRef: accountRef,
                view: view,
                query: trimmed
            ) {
                textMatches = mdTextMatches.intersection(candidateGroupIds)
            } else {
                textMatches = []
            }
        } catch is CancellationError {
            return Output(bodyMatchesByGroupId: [:], textMatchedGroupIds: [])
        } catch {
            hadIncompleteReads = true
            textMatches = []
        }

        guard !Task.isCancelled else {
            return Output(bodyMatchesByGroupId: [:], textMatchedGroupIds: [])
        }

        let groupsToScan: [String]
        do {
            if let prefiltered = try await client.messageSearchCandidateGroupIds(
                accountRef: accountRef,
                view: view,
                query: trimmed
            ) {
                let prefilteredSet = Set(prefiltered)
                groupsToScan = candidateGroupIds.filter { prefilteredSet.contains($0) }
            } else {
                groupsToScan = candidateGroupIds
            }
        } catch is CancellationError {
            return Output(bodyMatchesByGroupId: [:], textMatchedGroupIds: [])
        } catch {
            hadIncompleteReads = true
            groupsToScan = candidateGroupIds
        }

        guard !groupsToScan.isEmpty, !Task.isCancelled else {
            return Output(
                bodyMatchesByGroupId: [:],
                textMatchedGroupIds: textMatches,
                hadIncompleteReads: hadIncompleteReads
            )
        }

        let concurrencyLimit = max(1, maxConcurrentGroups)
        var matches: [String: ChatListMessageMatch] = [:]

        await withTaskGroup(of: GroupSearchOutcome.self) { group in
            var nextIndex = 0
            let initialBatch = min(concurrencyLimit, groupsToScan.count)
            while nextIndex < initialBatch {
                let groupId = groupsToScan[nextIndex]
                nextIndex += 1
                group.addTask {
                    await searchGroup(
                        accountRef: accountRef,
                        groupIdHex: groupId,
                        query: trimmed,
                        blockedAccountIds: blockedAccountIds,
                        client: client,
                        pageSize: pageSize,
                        maxPagesPerGroup: maxPagesPerGroup,
                        now: now,
                        locale: locale
                    )
                }
            }

            while let result = await group.next() {
                switch result {
                case .matched(let match):
                    matches[match.groupIdHex] = match
                case .noMatch:
                    break
                case .failed:
                    hadIncompleteReads = true
                }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if nextIndex < groupsToScan.count {
                    let groupId = groupsToScan[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await searchGroup(
                            accountRef: accountRef,
                            groupIdHex: groupId,
                            query: trimmed,
                            blockedAccountIds: blockedAccountIds,
                            client: client,
                            pageSize: pageSize,
                            maxPagesPerGroup: maxPagesPerGroup,
                            now: now,
                            locale: locale
                        )
                    }
                }
            }
        }

        guard !Task.isCancelled else {
            return Output(bodyMatchesByGroupId: [:], textMatchedGroupIds: [])
        }
        return Output(
            bodyMatchesByGroupId: matches,
            textMatchedGroupIds: textMatches,
            hadIncompleteReads: hadIncompleteReads
        )
    }

    /// Paginates backwards through `timelineMessages` for a single chat until
    /// the newest eligible matching message is found or history/cap is exhausted.
    static func searchGroup(
        accountRef: String,
        groupIdHex: String,
        query: String,
        blockedAccountIds: Set<String>,
        client: any ChatListMessageSearchClient,
        pageSize: Int = defaultPageSize,
        maxPagesPerGroup: Int = defaultMaxPagesPerGroup,
        now: Date = .now,
        locale: Locale = .current
    ) async -> GroupSearchOutcome {
        let limit = UInt32(max(1, min(pageSize, 200)))
        var cursor: Cursor?
        var pagesRead = 0
        var controlState = ChatListMessageSearchProjection.ControlState()

        while pagesRead < max(1, maxPagesPerGroup) {
            guard !Task.isCancelled else { return .noMatch }
            let timelineQuery = TimelineMessageQueryFfi(
                groupIdHex: groupIdHex,
                search: query,
                sender: nil,
                since: nil,
                until: nil,
                attachmentType: 0,
                searchWallClock: false,
                cursorGroupId: nil,
                before: cursor?.timelineAt,
                beforeMessageId: cursor?.messageIdHex,
                after: nil,
                afterMessageId: nil,
                limit: limit
            )
            let page: TimelinePageFfi
            do {
                page = try await client.timelineMessages(accountRef: accountRef, query: timelineQuery)
            } catch is CancellationError {
                return .noMatch
            } catch {
                return .failed
            }
            guard !Task.isCancelled else { return .noMatch }
            pagesRead += 1

            if let match = ChatListMessageSearchProjection.newestMatch(
                in: page.messages,
                query: query,
                controlState: &controlState,
                blockedAccountIds: blockedAccountIds,
                now: now,
                locale: locale
            ) {
                return .matched(match)
            }

            guard page.hasMoreBefore, let oldest = page.messages.first else {
                return .noMatch
            }
            let nextCursor = Cursor(timelineAt: oldest.timelineAt, messageIdHex: oldest.messageIdHex)
            guard nextCursor != cursor else { return .noMatch }
            cursor = nextCursor
        }
        return .noMatch
    }
}

/// Pure merger combining fast synchronous chat-list matches with asynchronous
/// group-description and older message-body matches.
nonisolated enum ChatListSearchResultMerger {
    struct Row<Item>: Identifiable {
        let id: String
        let item: Item
        /// Non-nil for matched message bodies carrying a highlighted snippet and
        /// matched message timestamp.
        let bodyMatch: ChatListMessageMatch?
    }

    static func messageRowId(for groupIdHex: String) -> String {
        "message:\(groupIdHex)"
    }

    struct Sections<Item> {
        /// Chats matching by chat/contact title, nickname, group name, or group description.
        let chats: [Item]
        /// Chats matching by message content (latest preview/draft or older message body).
        let messages: [Row<Item>]

        var isEmpty: Bool { chats.isEmpty && messages.isEmpty }

        /// Deduplicated rows across Chats and Messages in visual order, so
        /// keyboard navigation and selection never see duplicate chat IDs.
        func uniqueRows(id: (Item) -> String) -> [Row<Item>] {
            var seen: Set<String> = []
            var rows: [Row<Item>] = []
            rows.reserveCapacity(chats.count + messages.count)
            for item in chats {
                let groupId = id(item)
                if seen.insert(groupId).inserted {
                    rows.append(Row(id: groupId, item: item, bodyMatch: nil))
                }
            }
            for row in messages where seen.insert(id(row.item)).inserted {
                rows.append(row)
            }
            return rows
        }
    }

    static func sections<Item>(
        scopedItems: [Item],
        query: String,
        id: (Item) -> String,
        chatHaystack: (Item) -> String,
        messageHaystack: (Item) -> String,
        textMatchedGroupIds: Set<String>,
        bodyMatchesByGroupId: [String: ChatListMessageMatch],
        locale: Locale = .current
    ) -> Sections<Item> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Sections(chats: scopedItems, messages: [])
        }
        var chats: [Item] = []
        var messages: [Row<Item>] = []
        for item in scopedItems {
            let groupId = id(item)
            if ChatListSearch.matches(query: trimmed, in: chatHaystack(item), locale: locale)
                || textMatchedGroupIds.contains(groupId) {
                chats.append(item)
            }
            if let bodyMatch = bodyMatchesByGroupId[groupId] {
                messages.append(Row(id: messageRowId(for: groupId), item: item, bodyMatch: bodyMatch))
            } else if ChatListSearch.matches(query: trimmed, in: messageHaystack(item), locale: locale) {
                messages.append(Row(id: messageRowId(for: groupId), item: item, bodyMatch: nil))
            }
        }
        return Sections(chats: chats, messages: messages)
    }

    struct NavigationMessageTarget: Equatable, Sendable {
        let messageIdHex: String?
        let unreadMessageIdHex: String?
        let searchHighlightQuery: String?
    }

    /// Resolves the message target and highlight query when opening a chat from
    /// the chat list. Message matches jump directly to the matched message and
    /// highlight the searched text in the opened conversation.
    static func navigationMessageTarget(
        firstUnreadMessageIdHex: String?,
        bodyMatch: ChatListMessageMatch?,
        fallbackMatchedMessageIdHex: String? = nil,
        fallbackSearchQuery: String? = nil
    ) -> NavigationMessageTarget {
        if let bodyMatch {
            return NavigationMessageTarget(
                messageIdHex: bodyMatch.messageIdHex,
                unreadMessageIdHex: nil,
                searchHighlightQuery: bodyMatch.query
            )
        }
        if let fallbackMatchedMessageIdHex,
           let query = fallbackSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
           !query.isEmpty {
            return NavigationMessageTarget(
                messageIdHex: fallbackMatchedMessageIdHex,
                unreadMessageIdHex: nil,
                searchHighlightQuery: query
            )
        }
        return NavigationMessageTarget(
            messageIdHex: firstUnreadMessageIdHex,
            unreadMessageIdHex: firstUnreadMessageIdHex,
            searchHighlightQuery: nil
        )
    }
}

/// MainActor coordinator for debounced, cancellable chat-list message search.
@MainActor
@Observable
final class ChatListMessageSearchController {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    struct ScopeContext: Equatable, Sendable {
        let accountRef: String?
        let runtimeGeneration: Int
        let erasureGeneration: Int
        let view: ChatListViewFfi
    }

    struct Request: Equatable, Sendable {
        let context: ScopeContext
        let query: String
        /// Scoped chats eligible for body search. Equality compares membership
        /// so live row reorders do not cancel an in-flight search.
        let candidateGroupIds: [String]
        let blockedAccountIds: Set<String>

        static func == (lhs: Request, rhs: Request) -> Bool {
            lhs.context == rhs.context
                && lhs.query == rhs.query
                && lhs.blockedAccountIds == rhs.blockedAccountIds
                && Set(lhs.candidateGroupIds) == Set(rhs.candidateGroupIds)
        }
    }

    private(set) var bodyMatchesByGroupId: [String: ChatListMessageMatch] = [:]
    private(set) var textMatchedGroupIds: Set<String> = []
    private(set) var isSearching = false
    private(set) var hadIncompleteResults = false
    private(set) var activeQuery = ""

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var activeClient: (any ChatListMessageSearchClient)?
    @ObservationIgnored private var removedGroupIds: Set<String> = []
    @ObservationIgnored private var lastContext: ScopeContext?
    @ObservationIgnored private var lastRequest: Request?
    @ObservationIgnored private let debounceDuration: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let maxPagesPerGroup: Int

    init(
        debounceDuration: Duration = .milliseconds(220),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        pageSize: Int = ChatListMessageSearchEngine.defaultPageSize,
        maxPagesPerGroup: Int = ChatListMessageSearchEngine.defaultMaxPagesPerGroup
    ) {
        self.debounceDuration = debounceDuration
        self.sleep = sleep
        self.now = now
        self.pageSize = pageSize
        self.maxPagesPerGroup = maxPagesPerGroup
    }

    /// Builds a body-search request only once search is active, runtime work is
    /// permitted, and the active account's block-list snapshot has loaded.
    nonisolated static func makeRequest(
        isActive: Bool,
        isFiltering: Bool,
        isRuntimeAvailable: Bool,
        context: ScopeContext,
        query: String,
        candidateGroupIds: [String],
        blockedAccountIds: Set<String>?
    ) -> Request? {
        guard isActive,
              isFiltering,
              isRuntimeAvailable,
              let blockedAccountIds
        else { return nil }
        return Request(
            context: context,
            query: query,
            candidateGroupIds: candidateGroupIds,
            blockedAccountIds: blockedAccountIds
        )
    }

    @discardableResult
    func update(
        request: Request,
        clientProvider: () throws -> any ChatListMessageSearchClient
    ) -> Task<Void, Never>? {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let accountRef = request.context.accountRef,
              !accountRef.isEmpty,
              !request.candidateGroupIds.isEmpty
        else {
            invalidate()
            return nil
        }

        let currentNow = now()
        let normalizedBlocked = Set(request.blockedAccountIds.map { $0.lowercased() })
        let normalizedRequest = Request(
            context: request.context,
            query: trimmed,
            candidateGroupIds: request.candidateGroupIds,
            blockedAccountIds: normalizedBlocked
        )
        let hasExpiredMatches = bodyMatchesByGroupId.values.contains { $0.isExpired(at: currentNow) }
        if normalizedRequest == lastRequest, !hadIncompleteResults, !hasExpiredMatches, searchTask != nil || !isSearching {
            return searchTask
        }

        if lastContext != normalizedRequest.context || activeQuery != normalizedRequest.query {
            bodyMatchesByGroupId = [:]
            textMatchedGroupIds = []
        } else {
            let allowed = Set(normalizedRequest.candidateGroupIds)
            bodyMatchesByGroupId = bodyMatchesByGroupId.filter { groupId, match in
                allowed.contains(groupId)
                    && !normalizedBlocked.contains(match.sender.lowercased())
                    && !match.isExpired(at: currentNow)
            }
            textMatchedGroupIds = textMatchedGroupIds.intersection(allowed)
        }
        lastContext = normalizedRequest.context
        lastRequest = normalizedRequest

        guard let client = try? clientProvider() else {
            invalidate()
            return nil
        }

        generation &+= 1
        let currentGeneration = generation
        searchTask?.cancel()
        expiryTask?.cancel()
        expiryTask = nil
        activeClient = client
        removedGroupIds = []
        hadIncompleteResults = false
        isSearching = true
        activeQuery = trimmed

        let debounce = debounceDuration
        let sleeper = sleep
        let nowProvider = now
        let pageSize = pageSize
        let maxPagesPerGroup = maxPagesPerGroup
        let view = normalizedRequest.context.view
        let candidates = normalizedRequest.candidateGroupIds
        let blocked = normalizedRequest.blockedAccountIds

        let task = Task { @MainActor [weak self] in
            do {
                if debounce > .zero {
                    try await sleeper(debounce)
                }
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }

            let detached = Task.detached(priority: .utility) {
                await ChatListMessageSearchEngine.search(
                    accountRef: accountRef,
                    view: view,
                    query: trimmed,
                    candidateGroupIds: candidates,
                    blockedAccountIds: blocked,
                    client: client,
                    pageSize: pageSize,
                    maxPagesPerGroup: maxPagesPerGroup,
                    now: nowProvider()
                )
            }
            let output = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }

            guard !Task.isCancelled, self.generation == currentGeneration else { return }
            let commitNow = nowProvider()
            let allowed = Set(self.lastRequest?.candidateGroupIds ?? candidates)
            let currentBlocked = self.lastRequest?.blockedAccountIds ?? blocked
            let removed = self.removedGroupIds
            self.bodyMatchesByGroupId = output.bodyMatchesByGroupId.filter { groupId, match in
                allowed.contains(groupId)
                    && !removed.contains(groupId)
                    && !currentBlocked.contains(match.sender.lowercased())
                    && !match.isExpired(at: commitNow)
            }
            self.textMatchedGroupIds = output.textMatchedGroupIds.filter {
                allowed.contains($0) && !removed.contains($0)
            }
            self.hadIncompleteResults = output.hadIncompleteReads
            self.isSearching = false
            self.searchTask = nil
            self.scheduleExpiryRefresh(generation: currentGeneration)
        }
        searchTask = task
        return task
    }

    func removeGroup(_ groupIdHex: String) {
        removedGroupIds.insert(groupIdHex)
        bodyMatchesByGroupId.removeValue(forKey: groupIdHex)
        textMatchedGroupIds.remove(groupIdHex)
        if let last = lastRequest {
            let remaining = last.candidateGroupIds.filter { $0 != groupIdHex }
            lastRequest = Request(
                context: last.context,
                query: last.query,
                candidateGroupIds: remaining,
                blockedAccountIds: last.blockedAccountIds
            )
        }
        if searchTask == nil {
            scheduleExpiryRefresh(generation: generation)
        }
    }

    func invalidate() {
        generation &+= 1
        searchTask?.cancel()
        searchTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        activeClient = nil
        removedGroupIds = []
        lastContext = nil
        lastRequest = nil
        bodyMatchesByGroupId = [:]
        textMatchedGroupIds = []
        hadIncompleteResults = false
        isSearching = false
        activeQuery = ""
    }

    private func scheduleExpiryRefresh(generation targetGeneration: UInt64) {
        expiryTask?.cancel()
        expiryTask = nil
        guard generation == targetGeneration,
              let earliest = bodyMatchesByGroupId.values.compactMap(\.retentionExpiresAt).min()
        else { return }
        let delay = earliest.timeIntervalSince(now())
        let sleeper = sleep
        expiryTask = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await sleeper(.seconds(delay))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.generation == targetGeneration else { return }
            await self.refreshExpiredMatches(generation: targetGeneration)
        }
    }

    private func refreshExpiredMatches(generation targetGeneration: UInt64) async {
        let currentNow = now()
        let expiredGroupIds = bodyMatchesByGroupId.compactMap { groupId, match in
            match.isExpired(at: currentNow) ? groupId : nil
        }
        guard !expiredGroupIds.isEmpty else {
            scheduleExpiryRefresh(generation: targetGeneration)
            return
        }
        for groupId in expiredGroupIds {
            bodyMatchesByGroupId.removeValue(forKey: groupId)
        }

        guard searchTask == nil,
              let request = lastRequest,
              let accountRef = request.context.accountRef,
              let client = activeClient
        else {
            scheduleExpiryRefresh(generation: targetGeneration)
            return
        }

        let allowed = Set(request.candidateGroupIds)
        let groupsToRefresh = expiredGroupIds.filter { allowed.contains($0) && !removedGroupIds.contains($0) }
        guard !groupsToRefresh.isEmpty else {
            scheduleExpiryRefresh(generation: targetGeneration)
            return
        }

        let query = request.query
        let view = request.context.view
        let blocked = request.blockedAccountIds
        let pageSize = pageSize
        let maxPagesPerGroup = maxPagesPerGroup
        let nowProvider = now

        let detached = Task.detached(priority: .utility) {
            await ChatListMessageSearchEngine.search(
                accountRef: accountRef,
                view: view,
                query: query,
                candidateGroupIds: groupsToRefresh,
                blockedAccountIds: blocked,
                client: client,
                pageSize: pageSize,
                maxPagesPerGroup: maxPagesPerGroup,
                now: nowProvider()
            )
        }
        let output = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }

        guard !Task.isCancelled, generation == targetGeneration else { return }
        let commitNow = nowProvider()
        let currentAllowed = Set(lastRequest?.candidateGroupIds ?? [])
        let currentBlocked = lastRequest?.blockedAccountIds ?? blocked
        for (groupId, match) in output.bodyMatchesByGroupId
            where currentAllowed.contains(groupId)
            && !removedGroupIds.contains(groupId)
            && !currentBlocked.contains(match.sender.lowercased())
            && !match.isExpired(at: commitNow) {
            bodyMatchesByGroupId[groupId] = match
        }
        if output.hadIncompleteReads {
            hadIncompleteResults = true
        }
        scheduleExpiryRefresh(generation: targetGeneration)
    }
}
