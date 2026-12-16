import Foundation
import MarmotKit

/// Pure unread-mention projection for a loaded conversation timeline.
/// Mirrors Android's unread-mention jump chip: filters loaded timeline messages
/// strictly past the read anchor, detects self-mentions from MDK's parsed
/// markdown entities (`MarkdownNostrEntityFfi` via `NostrProfileReference.pubkeyHex`),
/// orders oldest-first, and immediately excludes visited mentions.
nonisolated enum UnreadMentionProjection {
    struct Candidate: Equatable {
        let messageIdHex: String
        let isFromMe: Bool
        let isDeleted: Bool
        let isReadableMessage: Bool
        let mentionedAccountIds: Set<String>
        var mentionsViewer: Bool = false
        let orderKey: TimelineHistoryOrderKey?
    }

    private struct ResolvedAnchors {
        let readBoundary: ConversationReadMarker.ReadBoundary
        let watermarkIndex: Int?
        let unplacedFirstUnreadKey: TimelineHistoryOrderKey?
        let unplacedFirstUnreadIndex: Int?
        let readAnchorMessageIdHex: String?
        let readAnchorIndex: Int?
        let firstUnreadMessageIdHex: String?
        let firstUnreadKey: TimelineHistoryOrderKey?
        let firstUnreadIndex: Int?
        let hasMoreAfter: Bool
        let hasKnownUnreadMessages: Bool
    }

    /// Extracts canonical lowercase pubkey hexes for profile mentions embedded
    /// in a parsed markdown document (`nostrMention` and `nostrUri` entities).
    static func mentionedAccountIds(in document: MarkdownDocumentFfi) -> Set<String> {
        var ids = Set<String>()
        collectMentions(in: document.blocks, into: &ids)
        return ids
    }

    /// Returns unread message IDs mentioning `myAccountIdHex` in oldest-first
    /// order (preserving the loaded timeline's order).
    static func unreadMentionMessageIDs(
        in candidates: [Candidate],
        myAccountIdHex: String?,
        readBoundary: ConversationReadMarker.ReadBoundary = .none,
        readAnchorMessageIdHex: String?,
        firstUnreadMessageIdHex: String?,
        unplacedFirstUnreadOrderKey: TimelineHistoryOrderKey? = nil,
        firstUnreadOrderKey: TimelineHistoryOrderKey? = nil,
        hasMoreAfter: Bool = false,
        hasKnownUnreadMessages: Bool,
        visitedMessageIDs: Set<String>
    ) -> [String] {
        guard let myAccountIdHex = myAccountIdHex?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !myAccountIdHex.isEmpty,
              !candidates.isEmpty
        else { return [] }

        let normalizedReadAnchor = normalizedNonEmpty(readAnchorMessageIdHex)
        let normalizedFirstUnread = normalizedNonEmpty(firstUnreadMessageIdHex)
        let watermarkIndex = readBoundary.highestReadWatermark.flatMap { watermark in
            candidates.firstIndex { $0.messageIdHex == watermark.messageIdHex }
        }
        let unplacedFirstUnreadIndex = readBoundary.unplacedSavedMarker?.firstUnreadMessageIdHex
            .flatMap(normalizedNonEmpty)
            .flatMap { id in candidates.firstIndex { $0.messageIdHex == id } }
        let readAnchorIndex = normalizedReadAnchor.flatMap { id in
            candidates.firstIndex { $0.messageIdHex == id }
        }
        let firstUnreadIndex = normalizedFirstUnread.flatMap { id in
            candidates.firstIndex { $0.messageIdHex == id }
        }

        let anchors = ResolvedAnchors(
            readBoundary: readBoundary,
            watermarkIndex: watermarkIndex,
            unplacedFirstUnreadKey: unplacedFirstUnreadOrderKey ?? unplacedFirstUnreadIndex.flatMap { candidates[$0].orderKey },
            unplacedFirstUnreadIndex: unplacedFirstUnreadIndex,
            readAnchorMessageIdHex: normalizedReadAnchor,
            readAnchorIndex: readAnchorIndex,
            firstUnreadMessageIdHex: normalizedFirstUnread,
            firstUnreadKey: firstUnreadOrderKey ?? firstUnreadIndex.flatMap { candidates[$0].orderKey },
            firstUnreadIndex: firstUnreadIndex,
            hasMoreAfter: hasMoreAfter,
            hasKnownUnreadMessages: hasKnownUnreadMessages
        )

        var result: [String] = []
        for (index, candidate) in candidates.enumerated() {
            guard !visitedMessageIDs.contains(candidate.messageIdHex),
                  !candidate.isFromMe,
                  !candidate.isDeleted,
                  candidate.isReadableMessage,
                  isPastReadAnchor(candidate: candidate, index: index, anchors: anchors),
                  candidate.mentionsViewer
                      || candidate.mentionedAccountIds.contains(where: { $0.lowercased() == myAccountIdHex })
            else { continue }
            result.append(candidate.messageIdHex)
        }
        return result
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func isPastReadAnchor(
        candidate: Candidate,
        index: Int,
        anchors: ResolvedAnchors
    ) -> Bool {
        // 1. Honor any newer off-window saved read marker reported by MDK
        //    (e.g. when another linked device read ahead) before consulting an
        //    older local watermark, sharing ConversationReadMarker's exact
        //    fail-closed policy without cross-epoch timestamp comparisons.
        if let unplaced = anchors.readBoundary.unplacedSavedMarker {
            guard allowsCandidate(
                candidate,
                index: index,
                against: unplaced,
                firstUnreadKey: anchors.unplacedFirstUnreadKey,
                firstUnreadIndex: anchors.unplacedFirstUnreadIndex
            ) else {
                return false
            }
            if let watermark = anchors.readBoundary.highestReadWatermark {
                return isStrictlyAfter(
                    candidate: candidate,
                    index: index,
                    watermark: watermark,
                    watermarkIndex: anchors.watermarkIndex
                )
            }
            return true
        }

        // 2. Otherwise use the highest locally resolved canonical watermark.
        if let watermark = anchors.readBoundary.highestReadWatermark {
            return isStrictlyAfter(
                candidate: candidate,
                index: index,
                watermark: watermark,
                watermarkIndex: anchors.watermarkIndex
            )
        }

        // 3. No local watermark yet, but snapshot reported a saved read anchor.
        if let anchorID = anchors.readAnchorMessageIdHex {
            if let anchorIndex = anchors.readAnchorIndex {
                return index > anchorIndex
            }
            let syntheticUnplaced = ConversationReadMarker.UnplacedSavedMarker(
                messageIdHex: anchorID,
                unreadCount: anchors.hasKnownUnreadMessages ? 1 : 0,
                firstUnreadMessageIdHex: anchors.firstUnreadMessageIdHex,
                hasMoreAfter: anchors.hasMoreAfter
            )
            return allowsCandidate(
                candidate,
                index: index,
                against: syntheticUnplaced,
                firstUnreadKey: anchors.firstUnreadKey,
                firstUnreadIndex: anchors.firstUnreadIndex
            )
        }

        // 4. Never-read conversation with no saved read anchor.
        if let firstUnreadKey = anchors.firstUnreadKey,
           !firstUnreadKey.isUnresolvedOptimistic,
           let candidateKey = candidate.orderKey,
           !candidateKey.isUnresolvedOptimistic {
            return candidateKey >= firstUnreadKey
        }
        if let firstUnreadIndex = anchors.firstUnreadIndex {
            return index >= firstUnreadIndex
        }
        return anchors.hasKnownUnreadMessages
    }

    private static func allowsCandidate(
        _ candidate: Candidate,
        index: Int,
        against marker: ConversationReadMarker.UnplacedSavedMarker,
        firstUnreadKey: TimelineHistoryOrderKey?,
        firstUnreadIndex: Int?
    ) -> Bool {
        if let candidateKey = candidate.orderKey, !candidateKey.isUnresolvedOptimistic {
            return ConversationReadMarker.allowsCandidateAgainstUnplacedSavedMarker(
                candidateKey,
                marker: marker,
                firstUnreadKey: firstUnreadKey
            )
        }
        if let firstUnreadIndex {
            return index >= firstUnreadIndex
        }
        return false
    }

    private static func isStrictlyAfter(
        candidate: Candidate,
        index: Int,
        watermark: ConversationReadMarker.Watermark,
        watermarkIndex: Int?
    ) -> Bool {
        if !watermark.orderKey.isUnresolvedOptimistic,
           let candidateKey = candidate.orderKey,
           !candidateKey.isUnresolvedOptimistic {
            return candidateKey > watermark.orderKey
        }
        if let watermarkIndex {
            return index > watermarkIndex
        }
        return false
    }

    private static func collectMentions(in blocks: [MarkdownBlockFfi], into ids: inout Set<String>) {
        for block in blocks {
            switch block {
            case .paragraph(let inlines), .heading(_, let inlines):
                collectMentions(in: inlines, into: &ids)
            case .blockQuote(let nested, _):
                collectMentions(in: nested, into: &ids)
            case .listBlock(_, _, let items):
                for item in items {
                    collectMentions(in: item.blocks, into: &ids)
                }
            case .table(_, let header, let rows):
                for cell in header {
                    collectMentions(in: cell.inlines, into: &ids)
                }
                for row in rows {
                    for cell in row {
                        collectMentions(in: cell.inlines, into: &ids)
                    }
                }
            case .details(let summary, _, let body, _):
                collectMentions(in: summary, into: &ids)
                collectMentions(in: body, into: &ids)
            case .thematicBreak, .codeBlock, .mathBlock:
                break
            }
        }
    }

    private static func collectMentions(in inlines: [MarkdownInlineFfi], into ids: inout Set<String>) {
        for inline in inlines {
            switch inline {
            case .nostrMention(let entity), .nostrUri(let entity):
                if let pubkeyHex = NostrProfileReference.pubkeyHex(fromBech32: entity.bech32) {
                    ids.insert(pubkeyHex.lowercased())
                }
            case .emph(let children), .strong(let children), .strikethrough(let children):
                collectMentions(in: children, into: &ids)
            case .link(_, _, let children, _, _):
                collectMentions(in: children, into: &ids)
            case .image(_, _, let alt, _):
                collectMentions(in: alt, into: &ids)
            case .text, .softBreak, .hardBreak, .code, .autolink, .math, .timestamp:
                break
            }
        }
    }
}
