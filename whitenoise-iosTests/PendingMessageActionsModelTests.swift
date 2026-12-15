import Foundation
import Testing
@testable import whitenoise_ios

@MainActor
struct PendingMessageActionsModelTests {
    private typealias Model = PendingMessageActionsModel<String>

    /// What the screen would know, plus a record of what the model did with it.
    @MainActor
    private final class World {
        var now = Date(timeIntervalSince1970: 1_000)
        var account: String? = "account-1"
        var canSend = true
        var canPresentBlock = true
        var invalid: Set<String> = []
        var mine: Set<String> = []
        var performed: [String] = []
        var timedOut: [Model.Kind] = []
        var duringSend: (String) async -> Void = { _ in }

        lazy var model = Model(now: { [weak self] in self?.now ?? .distantPast })

        var environment: Model.Environment {
            Model.Environment(
                activeAccountRef: { self.account },
                canSend: { self.canSend },
                canPresentBlock: { self.canPresentBlock },
                isStillValid: { !self.invalid.contains($0.payload) },
                isReactionMine: { payload, _ in self.mine.contains(payload) },
                sendReaction: { payload, _ in
                    self.performed.append("start \(payload)")
                    await self.duringSend(payload)
                    self.performed.append("end \(payload)")
                },
                presentBlock: { self.performed.append("block \($0)") },
                reportTimeout: { self.timedOut.append($0) }
            )
        }

        var sent: [String] {
            performed.filter { $0.hasPrefix("start ") }.map { String($0.dropFirst("start ".count)) }
        }

        var queued: [String] { model.entries.map(\.payload) }

        func react(
            _ payload: String,
            emoji: String? = nil,
            adds: Bool = true,
            message: String = "message-1",
            account: String? = "account-1"
        ) {
            // The payload doubles as the emoji so unrelated taps don't replace each other.
            model.enqueue(
                .react(emoji: emoji ?? payload, adds: adds),
                messageIdHex: message, accountRef: account, payload: payload
            )
        }

        func block(_ payload: String, message: String = "message-1") {
            model.enqueue(.block, messageIdHex: message, accountRef: "account-1", payload: payload)
        }

        func run() async throws {
            let task = try #require(model.resume(environment))
            await task.value
        }
    }

    @Test func enqueueKeepsTapOrderAndStampsEachDeadline() {
        let world = World()
        let start = world.now
        #expect(world.model.nextDeadline == nil)

        world.react("first")
        world.now = start.addingTimeInterval(1)
        world.block("second")

        #expect(world.queued == ["first", "second"])
        #expect(world.model.entries.map(\.deadline) == [
            start.addingTimeInterval(Model.timeout),
            start.addingTimeInterval(1 + Model.timeout)
        ])
        #expect(world.model.nextDeadline == start.addingTimeInterval(Model.timeout))
    }

    @Test(arguments: [true, false])
    func newReactionReplacesTheSameEmojiOnTheSameMessage(adds: Bool) {
        let world = World()
        world.react("old", emoji: "👍")
        world.react("other emoji", emoji: "🔥")
        world.react("other message", emoji: "👍", message: "message-2")
        world.block("block")

        world.react("new", emoji: "👍", adds: adds)

        #expect(world.queued.sorted() == ["block", "new", "other emoji", "other message"])
    }

    @Test func newBlockReplacesAnyQueuedBlock() {
        let world = World()
        world.block("old")
        world.react("reaction")

        world.block("new", message: "message-2")

        #expect(world.queued == ["reaction", "new"])
    }

    @Test func supersedingAReactionRemovesOnlyThatEmojiOnThatMessage() {
        let world = World()
        world.react("target", emoji: "👍")
        world.react("other emoji", emoji: "🔥")
        world.react("other message", emoji: "👍", message: "message-2")
        world.block("block")

        world.model.supersedeReaction("👍", messageIdHex: "message-1")

        #expect(world.queued == ["other emoji", "other message", "block"])
    }

    @Test func supersedingTheBlockKeepsQueuedReactions() {
        let world = World()
        world.react("first")
        world.block("block")
        world.react("second", message: "message-2")

        world.model.supersedeBlock()

        #expect(world.queued == ["first", "second"])
    }

    @Test func supersedingAMessagesReactionsKeepsOtherMessagesAndTheBlock() {
        let world = World()
        world.react("thumb", emoji: "👍")
        world.react("fire", emoji: "🔥", adds: false)
        world.react("other message", emoji: "👍", message: "message-2")
        world.block("block")

        world.model.supersedeReactions(messageIdHex: "message-1")

        #expect(world.queued == ["other message", "block"])
    }

    @Test func readyBlockDoesNotWaitBehindAReactionSend() async throws {
        let world = World()
        world.canPresentBlock = false
        world.react("first")
        world.block("block")
        world.duringSend = { _ in
            world.canPresentBlock = true

            #expect(world.model.resume(world.environment) == nil)
            #expect(world.performed == ["start first", "block block"])
        }

        try await world.run()
        try await world.run()

        #expect(world.performed == ["start first", "block block", "end first"])
        #expect(world.queued.isEmpty)
    }

    @Test func readyEntriesRunOneAtATimeInTapOrder() async throws {
        let world = World()
        world.duringSend = { _ in await Task.yield() }
        world.react("first")
        world.block("second")
        world.react("third")

        try await world.run()

        #expect(world.performed == ["block second", "start first", "end first", "start third", "end third"])
        #expect(world.queued.isEmpty)
    }

    @Test func entriesThatAreNotReadyStayQueuedForALaterResume() async throws {
        let world = World()
        world.canSend = false
        world.react("reaction")
        world.block("block")

        try await world.run()
        #expect(world.performed == ["block block"])
        #expect(world.queued == ["reaction"])

        world.canSend = true
        world.canPresentBlock = false
        world.block("later block")
        try await world.run()
        #expect(world.sent == ["reaction"])
        #expect(world.queued == ["later block"])
    }

    @Test func entriesFromAnotherOrNoAccountAreDroppedSilently() async throws {
        let world = World()
        world.react("other account", account: "account-2")
        world.react("no account", account: nil)
        world.now.addTimeInterval(Model.timeout)

        try await world.run()

        #expect(world.performed.isEmpty)
        #expect(world.timedOut.isEmpty)
        #expect(world.queued.isEmpty)

        world.account = nil
        world.react("signed out", account: nil)
        try await world.run()
        #expect(world.performed.isEmpty)
        #expect(world.queued.isEmpty)
    }

    @Test func expiredEntriesAreReportedAndNeverExecuted() async throws {
        let world = World()
        let start = world.now
        world.react("expired")
        world.block("expired block")
        world.now = start.addingTimeInterval(1)
        world.react("alive")
        world.now = start.addingTimeInterval(Model.timeout)

        try await world.run()

        #expect(world.timedOut == [.react(emoji: "expired", adds: true), .block])
        #expect(world.performed == ["start alive", "end alive"])
        #expect(world.queued.isEmpty)
    }

    @Test func resumeDuringARunStartsNothingButStillDropsAndExpires() async throws {
        let world = World()
        world.react("first")
        world.react("stale")
        world.duringSend = { payload in
            guard payload == "first" else { return }
            world.now.addTimeInterval(Model.timeout)
            world.canSend = false
            world.react("foreign", account: "account-2")
            world.react("fresh")

            #expect(world.model.resume(world.environment) == nil)
            #expect(world.queued == ["fresh"])
            #expect(world.timedOut == [.react(emoji: "stale", adds: true)])
            #expect(world.sent == ["first"])
        }

        try await world.run()

        #expect(world.sent == ["first"])
        #expect(world.queued == ["fresh"])
    }

    @Test func losingSendReadinessDuringARunKeepsTheRestQueued() async throws {
        let world = World()
        world.react("first")
        world.react("second")
        world.duringSend = { _ in world.canSend = false }

        try await world.run()
        #expect(world.sent == ["first"])
        #expect(world.queued == ["second"])

        world.canSend = true
        try await world.run()
        #expect(world.sent == ["first", "second"])
    }

    @Test func switchingAccountDuringARunDropsTheRest() async throws {
        let world = World()
        world.react("first")
        world.react("second")
        world.canPresentBlock = false
        world.block("block")
        world.duringSend = { _ in
            world.account = "account-2"
            world.canPresentBlock = true
        }

        try await world.run()

        #expect(world.performed == ["start first", "end first"])
        #expect(world.timedOut.isEmpty)
        #expect(world.queued.isEmpty)
    }

    @Test func deadlinePassingDuringARunTimesOutTheRest() async throws {
        let world = World()
        world.react("first")
        world.react("second")
        world.duringSend = { _ in world.now.addTimeInterval(Model.timeout) }

        try await world.run()

        #expect(world.sent == ["first"])
        #expect(world.timedOut == [.react(emoji: "second", adds: true)])
        #expect(world.queued.isEmpty)
    }

    @Test func entriesSupersededOrReplacedDuringARunAreNotSent() async throws {
        let world = World()
        world.react("first")
        world.react("superseded")
        world.react("replaced", emoji: "👍")
        world.canPresentBlock = false
        world.block("old block")
        world.duringSend = { payload in
            guard payload == "first" else { return }
            world.model.supersedeReaction("superseded", messageIdHex: "message-1")
            world.react("replacement", emoji: "👍")
            world.block("new block")
            world.canPresentBlock = true
        }

        try await world.run()
        // Taps made mid-run may run in that run or the next one.
        try await world.run()

        #expect(world.sent == ["first", "replacement"])
        #expect(world.performed.filter { $0.hasPrefix("block ") } == ["block new block"])
        #expect(world.queued.isEmpty)
    }

    @Test func invalidEntriesAreDiscardedWithoutRunning() async throws {
        let world = World()
        world.invalid = ["reaction", "block"]
        world.react("reaction")
        world.block("block")

        try await world.run()

        #expect(world.performed.isEmpty)
        #expect(world.timedOut.isEmpty)
        #expect(world.queued.isEmpty)
    }

    @Test func reactionIsSentOnlyWhenItWouldStillChangeSomething() async throws {
        let world = World()
        world.mine = ["add mine", "remove mine"]
        world.react("add mine", adds: true)
        world.react("remove mine", adds: false)
        world.react("add missing", adds: true)
        world.react("remove missing", adds: false)

        try await world.run()

        #expect(world.sent == ["remove mine", "add missing"])
        #expect(world.queued.isEmpty)
    }
}
