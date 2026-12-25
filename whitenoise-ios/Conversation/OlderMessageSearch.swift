import MarmotKit
import Observation

/// Looks for the newest message a chat can show when every loaded one is
/// hidden, for example because someone you blocked wrote them. Rows ask for
/// older pages themselves, but here there are none. It reads the pages beside
/// the chat's window, which keeps following new messages, and moves the window
/// only once it has found a message.
@MainActor
@Observable
final class OlderMessageSearch {
    nonisolated enum Phase {
        case looking
        /// Enough pages for now. The user decides whether to go on.
        case paused
        /// Every older message is hidden too.
        case finished
    }

    nonisolated struct Position: Equatable {
        let timelineAt: UInt64
        let messageIdHex: String

        init(_ record: TimelineMessageRecordFfi) {
            timelineAt = record.timelineAt
            messageIdHex = record.messageIdHex
        }
    }

    struct Chat {
        let isEmpty: () -> Bool
        let hasError: () -> Bool
        let hasMoreBefore: () -> Bool
        let hasMoreAfter: () -> Bool
        let oldestLoaded: () -> Position?
        let returnToLatest: () async -> Void
        let readPage: (_ before: Position) async throws -> TimelinePageFfi
        let newestVisible: (TimelinePageFfi) -> TimelineMessageRecordFfi?
        /// Returns whether the window holds the message now.
        let jump: (_ messageIdHex: String) async -> Bool
    }

    private enum End { case over, startedOver }

    /// Pages to read before the user decides whether to go on.
    nonisolated static let pagesAtOnce = 8

    private(set) var phase = Phase.looking
    /// The oldest message read so far.
    @ObservationIgnored private(set) var position: Position?
    /// Advances when what was read so far no longer counts.
    @ObservationIgnored private var generation = 0

    func resume() {
        phase = .looking
    }

    func startOver() {
        // The chat observes the phase, and this runs for every window it installs.
        if phase != .looking { phase = .looking }
        position = nil
        generation &+= 1
    }

    func run(in chat: Chat, pages: Int) async {
        while await attempt(in: chat, pages: pages) == .startedOver {}
    }

    private func attempt(in chat: Chat, pages: Int) async -> End {
        let generation = generation
        func endAfterWaiting() -> End? {
            if Task.isCancelled || !chat.isEmpty() || chat.hasError() { return .over }
            return generation == self.generation ? nil : .startedOver
        }

        await chat.returnToLatest()
        if let end = endAfterWaiting() { return end }
        guard !chat.hasMoreAfter() else { return pause() }
        guard position != nil || chat.hasMoreBefore() else {
            phase = .finished
            return .over
        }
        for _ in 0..<pages {
            guard let before = position ?? chat.oldestLoaded() else { break }
            let page: TimelinePageFfi
            do {
                page = try await chat.readPage(before)
            } catch {
                return error is CancellationError || Task.isCancelled ? .over : pause()
            }
            if let end = endAfterWaiting() { return end }
            guard let found = chat.newestVisible(page) else {
                if page.hasMoreBefore, let oldest = page.messages.first {
                    position = Position(oldest)
                    continue
                }
                guard !chat.hasMoreAfter() else { return pause() }
                phase = .finished
                position = nil
                return .over
            }
            let landed = await chat.jump(found.messageIdHex)
            guard chat.isEmpty() else {
                position = nil
                return .over
            }
            if let end = endAfterWaiting() { return end }
            // The window is reopening. It keeps the message as its target, so
            // it opens there. If not, the next search finds it again.
            guard landed else { return pause() }
            // The messages next to it there hide it after all.
            position = Position(found)
            await chat.returnToLatest()
            if let end = endAfterWaiting() { return end }
            guard !chat.hasMoreAfter() else { return pause() }
        }
        return pause()
    }

    private func pause() -> End {
        phase = .paused
        return .over
    }
}
