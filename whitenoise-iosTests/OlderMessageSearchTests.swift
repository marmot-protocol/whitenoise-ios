@testable import whitenoise_ios
import MarmotKit
import Testing

@MainActor
struct OlderMessageSearchTests {
    private let search = OlderMessageSearch()
    private let chat = HiddenChat()

    @Test func anEmptiedHistoryLeadsBackToTheNewestMessages() async {
        chat.isInHistory = true
        chat.hasMoreBefore = false

        await search.run(in: chat.calls, pages: 8)
        #expect(!chat.isInHistory)
        #expect(chat.reads.isEmpty)
        #expect(search.phase == .finished)
    }

    @Test func aChatThatCannotGoBackPausesInsteadOfReading() async {
        chat.isInHistory = true
        chat.canReturn = false

        await search.run(in: chat.calls, pages: 8)
        #expect(chat.reads.isEmpty)
        #expect(search.phase == .paused)
    }

    @Test func aSearchGoesOnWhereItPaused() async {
        chat.visible = [1]

        await search.run(in: chat.calls, pages: 2)
        #expect(search.phase == .paused)
        search.resume()
        await search.run(in: chat.calls, pages: 2)
        #expect(chat.reads == [8, 6, 4, 2])
        #expect(chat.shown == 1)
        #expect(search.phase == .looking && search.position == nil)
    }

    @Test func aReadThatFailsPauses() async {
        chat.onRead = { throw AttachmentReadError.unavailable }
        await search.run(in: chat.calls, pages: 8)
        #expect(search.phase == .paused)
    }

    /// The window can be reopening just then.
    @Test func aMessageTheWindowDidNotReachIsFoundAgain() async {
        chat.visible = [5]
        chat.canJump = false

        await search.run(in: chat.calls, pages: 8)
        #expect(search.phase == .paused)
        #expect(chat.jumps == [5])
        // Going back would give up the message as the window's target.
        #expect(chat.returns == 1)

        chat.canJump = true
        search.resume()
        await search.run(in: chat.calls, pages: 8)
        #expect(chat.jumps == [5, 5])
        #expect(chat.shown == 5)
    }

    @Test func aMessageItsNeighborsHideIsPassed() async {
        chat.visible = [5, 2]
        chat.hiddenByNeighbors = [5]

        await search.run(in: chat.calls, pages: 8)
        #expect(chat.jumps == [5, 2])
        #expect(chat.reads == [8, 6, 5, 3])
        #expect(chat.shown == 2)
    }

    /// Unblocking someone brings back messages the search has read. The screen
    /// begins the next search when the generation changes.
    @Test(arguments: [false, true])
    func startingOverEndsASearchWithoutAResult(readFails: Bool) async {
        let generation = search.generation
        chat.onRead = { [chat, search] in
            guard chat.reads.count == 2 else { return }
            chat.visible = [7]
            search.startOver()
            if readFails { throw AttachmentReadError.unavailable }
        }

        await search.run(in: chat.calls, pages: 8)
        #expect(chat.reads == [8, 6] && chat.jumps.isEmpty)
        #expect(search.phase == .looking && search.position == nil)
        #expect(search.generation != generation)

        await search.run(in: chat.calls, pages: 8)
        #expect(chat.reads == [8, 6, 8])
        #expect(chat.shown == 7)
    }

    @Test func aCancelledSearchChangesNothing() async {
        let reading = AsyncTestCheckpoint()
        chat.onRead = { [chat] in
            guard chat.reads.count == 2 else { return }
            await reading.pause()
            throw AttachmentReadError.unavailable
        }

        let run = Task { await search.run(in: chat.calls, pages: 8) }
        await reading.waitUntilPaused()
        run.cancel()
        await reading.release()
        await run.value
        #expect(search.phase == .looking)
        #expect(search.position == chat.position(of: 6))
    }
}

/// Ten messages, 0 to 9. The window holds the last two, and a page the two before a message.
@MainActor
private final class HiddenChat {
    var visible: Set<Int> = []
    /// Shown by a page read on its own, but not by the window.
    var hiddenByNeighbors: Set<Int> = []
    var hasMoreBefore = true
    var isInHistory = false
    var canReturn = true
    var canJump = true
    var onRead: () async throws -> Void = {}

    private(set) var shown: Int?
    private(set) var returns = 0
    private(set) var jumps: [Int] = []
    /// The message each page was read before.
    private(set) var reads: [Int] = []

    func position(of index: Int) -> OlderMessageSearch.Position { .init(record(index)) }

    var calls: OlderMessageSearch.Chat {
        OlderMessageSearch.Chat(
            isEmpty: { self.shown == nil },
            hasError: { false },
            hasMoreBefore: { self.hasMoreBefore },
            hasMoreAfter: { self.isInHistory },
            oldestLoaded: { self.position(of: 8) },
            returnToLatest: {
                self.returns += 1
                if self.canReturn { self.isInHistory = false }
            },
            readPage: { before in
                let end = Int(before.timelineAt)
                self.reads.append(end)
                try await self.onRead()
                let start = max(0, end - 2)
                return TimelinePageFfi(
                    messages: (start..<end).map(self.record), hasMoreBefore: start > 0, hasMoreAfter: true)
            },
            newestVisible: { page in page.messages.last { self.visible.contains(Int($0.timelineAt)) } },
            jump: { id in
                let index = (0..<10).first { self.record($0).messageIdHex == id }!
                self.jumps.append(index)
                guard self.canJump else { return false }
                self.isInHistory = true
                if !self.hiddenByNeighbors.contains(index) { self.shown = index }
                return true
            }
        )
    }

    private func record(_ index: Int) -> TimelineMessageRecordFfi {
        timelineRecord(messageIdHex: hex("a\(index)"), timelineAt: UInt64(index))
    }
}
