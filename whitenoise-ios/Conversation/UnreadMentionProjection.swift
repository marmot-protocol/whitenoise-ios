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
        let orderKey: TimelineHistoryOrderKey?
        let timelineAt: UInt64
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
        readAnchorMessageIdHex: String?,
        readAnchorOrderKey: TimelineHistoryOrderKey?,
        readAnchorTimelineAt: UInt64?,
        firstUnreadMessageIdHex: String?,
        hasKnownUnreadMessages: Bool,
        visitedMessageIDs: Set<String>
    ) -> [String] {
        guard let myAccountIdHex = myAccountIdHex?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !myAccountIdHex.isEmpty,
              !candidates.isEmpty
        else { return [] }

        let anchorIndex = readAnchorMessageIdHex
            .flatMap { $0.isEmpty ? nil : $0 }
            .flatMap { id in candidates.firstIndex { $0.messageIdHex == id } }
        let firstUnreadIndex = firstUnreadMessageIdHex
            .flatMap { $0.isEmpty ? nil : $0 }
            .flatMap { id in candidates.firstIndex { $0.messageIdHex == id } }

        let hasAnyAnchor = readAnchorOrderKey != nil
            || anchorIndex != nil
            || firstUnreadIndex != nil
            || readAnchorTimelineAt != nil
        if !hasAnyAnchor && !hasKnownUnreadMessages {
            return []
        }

        var result: [String] = []
        for (index, candidate) in candidates.enumerated() {
            guard !visitedMessageIDs.contains(candidate.messageIdHex),
                  !candidate.isFromMe,
                  !candidate.isDeleted,
                  candidate.isReadableMessage,
                  isPastReadAnchor(
                      candidate: candidate,
                      index: index,
                      anchorIndex: anchorIndex,
                      firstUnreadIndex: firstUnreadIndex,
                      readAnchorOrderKey: readAnchorOrderKey,
                      readAnchorTimelineAt: readAnchorTimelineAt
                  ),
                  candidate.mentionedAccountIds.contains(where: { $0.lowercased() == myAccountIdHex })
            else { continue }
            result.append(candidate.messageIdHex)
        }
        return result
    }

    private static func isPastReadAnchor(
        candidate: Candidate,
        index: Int,
        anchorIndex: Int?,
        firstUnreadIndex: Int?,
        readAnchorOrderKey: TimelineHistoryOrderKey?,
        readAnchorTimelineAt: UInt64?
    ) -> Bool {
        if let readAnchorOrderKey, !readAnchorOrderKey.isUnresolvedOptimistic {
            if let candidateKey = candidate.orderKey, !candidateKey.isUnresolvedOptimistic {
                return candidateKey > readAnchorOrderKey
            }
        }
        if let anchorIndex {
            return index > anchorIndex
        }
        if let firstUnreadIndex {
            return index >= firstUnreadIndex
        }
        if let readAnchorTimelineAt {
            return candidate.timelineAt > readAnchorTimelineAt
        }
        return true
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
            case .link(_, _, let children, _):
                collectMentions(in: children, into: &ids)
            case .image(_, _, let alt, _):
                collectMentions(in: alt, into: &ids)
            case .text, .softBreak, .hardBreak, .code, .autolink, .math, .timestamp:
                break
            }
        }
    }
}
