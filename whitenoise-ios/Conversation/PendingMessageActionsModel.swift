import Foundation
import Observation

/// Reactions and a block tapped before the app was ready. Runs them one at a
/// time once it is, and drops each at its deadline or on an account switch.
@MainActor
@Observable
final class PendingMessageActionsModel<Payload> {
    // Avoid the isolated-deinit task-local crash on older Swift runtimes (including iOS 26.2).
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    enum Kind: Equatable {
        /// `adds` is what the tap meant, so a change from elsewhere cannot flip it.
        case react(emoji: String, adds: Bool)
        case block
    }

    struct Entry {
        let kind: Kind
        let messageIdHex: String
        let accountRef: String?
        let deadline: Date
        let payload: Payload
    }

    /// What the screen knows and does; read live before every step.
    struct Environment {
        var activeAccountRef: () -> String?
        var canSend: () -> Bool
        var canPresentBlock: () -> Bool
        var isStillValid: (Entry) -> Bool
        var isReactionMine: (Payload, String) -> Bool
        var sendReaction: (Payload, String) async -> Void
        var presentBlock: (Payload) -> Void
        var reportTimeout: (Kind) -> Void
    }

    static var timeout: TimeInterval { 10 }

    private(set) var entries: [Entry] = []
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var isRunning = false

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var nextDeadline: Date? { entries.map(\.deadline).min() }

    /// The latest tap wins: a reaction replaces a queued reaction with the same emoji
    /// on the same message, and a block replaces any queued block.
    func enqueue(_ kind: Kind, messageIdHex: String, accountRef: String?, payload: Payload) {
        entries.removeAll { existing in
            switch (existing.kind, kind) {
            case let (.react(old, _), .react(new, _)): existing.messageIdHex == messageIdHex && old == new
            case (.block, .block): true
            default: false
            }
        }
        entries.append(Entry(
            kind: kind, messageIdHex: messageIdHex, accountRef: accountRef,
            deadline: now().addingTimeInterval(Self.timeout), payload: payload
        ))
    }

    /// Drops queued reactions with this emoji on this message, whichever way they were set.
    func supersedeReaction(_ emoji: String, messageIdHex: String) {
        guard entries.contains(where: { entry in
            if case let .react(existing, _) = entry.kind { return existing == emoji && entry.messageIdHex == messageIdHex }
            return false
        }) else { return }
        entries.removeAll { entry in
            if case let .react(existing, _) = entry.kind { return existing == emoji && entry.messageIdHex == messageIdHex }
            return false
        }
    }

    /// The latest tap wins: drops a queued block.
    func supersedeBlock() {
        guard entries.contains(where: { $0.kind == .block }) else { return }
        entries.removeAll { $0.kind == .block }
    }

    /// Drops every queued reaction on this message; a queued block stays.
    func supersedeReactions(messageIdHex: String) {
        func isReactionOnMessage(_ entry: Entry) -> Bool {
            if case .react = entry.kind { return entry.messageIdHex == messageIdHex }
            return false
        }
        guard entries.contains(where: isReactionOnMessage) else { return }
        entries.removeAll(where: isReactionOnMessage)
    }

    @discardableResult
    func resume(_ environment: Environment) -> Task<Void, Never>? {
        prune(environment)
        // A ready block runs now rather than waiting behind a reaction send.
        if environment.canPresentBlock(), let index = entries.firstIndex(where: { $0.kind == .block }) {
            let entry = entries.remove(at: index)
            if environment.isStillValid(entry) { environment.presentBlock(entry.payload) }
        }
        guard !isRunning else { return nil }
        isRunning = true
        return Task { @MainActor in
            defer { isRunning = false }
            while true {
                prune(environment)
                guard let index = entries.firstIndex(where: { entry in
                    switch entry.kind {
                    case .react: environment.canSend()
                    case .block: environment.canPresentBlock()
                    }
                }) else { break }
                let entry = entries.remove(at: index)
                guard environment.isStillValid(entry) else { continue }
                switch entry.kind {
                case .react(let emoji, let adds):
                    guard environment.isReactionMine(entry.payload, emoji) != adds else { continue }
                    await environment.sendReaction(entry.payload, emoji)
                case .block:
                    environment.presentBlock(entry.payload)
                }
            }
        }
    }

    /// Drops entries from another account silently and expired ones with a timeout report.
    private func prune(_ environment: Environment) {
        let account = environment.activeAccountRef()
        let time = now()
        func isForeign(_ entry: Entry) -> Bool { entry.accountRef == nil || entry.accountRef != account }
        func isExpired(_ entry: Entry) -> Bool { !isForeign(entry) && entry.deadline <= time }
        guard entries.contains(where: { isForeign($0) || isExpired($0) }) else { return }
        let expired = entries.filter(isExpired)
        entries.removeAll { isForeign($0) || isExpired($0) }
        for entry in expired {
            environment.reportTimeout(entry.kind)
        }
    }
}
