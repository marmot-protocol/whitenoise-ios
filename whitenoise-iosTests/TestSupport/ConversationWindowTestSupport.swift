@testable import whitenoise_ios
import Foundation
import MarmotKit

/// The live window of an open chat, without a runtime. A chat can send while it
/// has one. It has no pages to give and nowhere to go, unless a test says what
/// going to the latest messages answers.
///
/// Its only state is that immutable answer, and it must subclass the UniFFI
/// object, whose Sendable conformance is unchecked.
// swiftlint:disable:next no_unchecked_sendable
final class ConversationWindowDouble: ConversationWindowSubscription, @unchecked Sendable {
    typealias Answer = @Sendable () async throws -> ConversationWindowSnapshotFfi

    private let latest: Answer

    init(returnToLatest latest: @escaping Answer = { throw CancellationError() }) {
        self.latest = latest
        super.init(noPointer: .init())
    }

    required init(unsafeFromRawPointer pointer: UnsafeMutableRawPointer) {
        latest = { throw CancellationError() }
        super.init(unsafeFromRawPointer: pointer)
    }

    override func cancel() async {}

    override func page(revision: ConversationWindowRevisionFfi, direction: ConversationPageDirectionFfi,
                       count: UInt32, timeoutMs: UInt32) async throws -> ConversationWindowSnapshotFfi {
        throw CancellationError()
    }

    override func jumpToMessage(revision: ConversationWindowRevisionFfi, messageIdHex: String,
                                timeoutMs: UInt32) async throws -> ConversationWindowSnapshotFfi {
        throw CancellationError()
    }

    override func returnToLatest(revision: ConversationWindowRevisionFfi,
                                 timeoutMs: UInt32) async throws -> ConversationWindowSnapshotFfi {
        try await latest()
    }

    override func setVisibleAnchor(revision: ConversationWindowRevisionFfi, messageIdHex: String,
                                   timeoutMs: UInt32) async throws -> ConversationWindowSnapshotFfi {
        throw CancellationError()
    }
}

extension ConversationViewModel {
    /// Shows `page` the way an open chat shows MDK's window: it replaces what was
    /// there, each row brings its reactions, and the header agrees with the group.
    /// `names` are the window's names for accounts.
    func show(
        _ page: TimelinePageFfi = TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false),
        names: [String: String] = [:]
    ) {
        let me = myAccountId
        let display = groupDisplay
        let isSelfAdmin = me.map(group.admins.contains) ?? false
        var window = conversationWindowSnapshot(
            groupIdHex: group.groupIdHex,
            messages: page.messages.map {
                conversationMessage($0, reactions: conversationReactions($0.reactions, viewer: me))
            },
            identities: names.map {
                ConversationIdentityFfi(
                    accountIdHex: $0.key, displayName: $0.value,
                    avatar: .placeholder(stableSeed: $0.key, source: .peerProfile),
                    hasCachedProfile: true, avatarAsset: nil
                )
            }
        )
        window.header.memberCount = UInt64(display.memberCount)
        window.header.selected.peerId = display.isDirectMessage ? display.otherMember : nil
        window.header.capabilities.isSelfAdmin = isSelfAdmin
        window.header.capabilities.isLastAdmin = isSelfAdmin && group.admins.count == 1
        window.hasMoreBefore = page.hasMoreBefore
        window.hasMoreAfter = page.hasMoreAfter
        attach(ConversationWindowDouble())
        installConversationWindow(window)
    }
}

extension TimelineStore {
    /// Shows exactly these rows.
    func show(_ rows: [TimelineMessageRecordFfi]) {
        applyConversationWindowPage(TimelinePageFfi(messages: rows, hasMoreBefore: false, hasMoreAfter: false))
    }
}

/// The preview a window carries for these reactions.
func conversationReactions(_ summary: TimelineReactionSummaryFfi, viewer: String?) -> ConversationReactionsFfi {
    ConversationReactionsFfi(
        totalCount: summary.byEmoji.reduce(0) { $0 + UInt64($1.count) },
        totalKinds: UInt64(summary.byEmoji.count),
        items: summary.byEmoji.map {
            ConversationReactionFfi(
                emoji: $0.emoji, count: UInt64($0.count), reactors: $0.senders,
                viewerReacted: viewer.map($0.senders.contains) ?? false, reactionMessageIdHex: nil
            )
        },
        omittedKinds: 0
    )
}
