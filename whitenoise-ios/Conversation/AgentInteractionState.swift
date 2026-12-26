import Foundation
import Observation
import MarmotKit

/// The Marmot calls `ConversationViewModel` makes to send kind-1202 agent
/// answers/controls, read back uncertain admissions, and attribute settled
/// kind-1202 requests to their sender.
nonisolated struct AgentRequestCalls: Sendable {
    var sendCustomEvent: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ payload: AgentRequestPayload, _ clientToken: String
    ) async throws -> LocalSendAcceptanceFfi
    var localSendStatus: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ clientToken: String
    ) async throws -> LocalSendStatusFfi?
    var loadKind1202Messages: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ limit: UInt32?
    ) async throws -> [AppMessageRecordFfi] = { appState, accountRef, groupIdHex, limit in
        try await appState.currentMarmotClient().groupMessages(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            limit: limit,
            kinds: [MessageSemantics.kindAgentOperation]
        )
    }
    var loadAgentItemFirstEvents: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String
    ) async throws -> [AppMessageRecordFfi] = { appState, accountRef, groupIdHex in
        try await appState.currentMarmotClient().groupMessages(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            limit: nil,
            kinds: [MessageSemantics.kindAgentActivity]
        )
    }
    var loadTimelinePage: @MainActor (
        AppState, _ accountRef: String, _ query: TimelineMessageQueryFfi
    ) async throws -> TimelinePageFfi = { appState, accountRef, query in
        try await appState.currentMarmotClient().timelineMessages(
            accountRef: accountRef,
            query: query
        )
    }
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    static let live = AgentRequestCalls(
        sendCustomEvent: { appState, accountRef, groupIdHex, payload, clientToken in
            try await appState.currentMarmotClient().sendCustomEventWithClientToken(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                kind: payload.kind,
                tags: payload.tags,
                content: payload.content,
                onlyToMembers: payload.onlyToMembers,
                clientToken: clientToken
            )
        },
        localSendStatus: { appState, accountRef, groupIdHex, clientToken in
            try await appState.currentMarmotClient().localSendStatus(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                clientToken: clientToken
            )
        }
    )
}

extension AgentRequestCalls {
    /// What became of an accepted send. MDK checks who is in the chat as it
    /// encrypts, which is after it accepts, and its events don't replay after a
    /// suspension, so this asks until MDK has decided.
    ///
    /// Nothing marks a send that MDK held until the group settled as gone out,
    /// so a held one is followed while the request `isPending`, and for some
    /// minutes once its chat is closed.
    @MainActor
    func finalStatus(
        _ appState: AppState, accountRef: String, groupIdHex: String, clientToken: String,
        isPending: @MainActor () -> Bool
    ) async -> LocalSendStatusFfi? {
        var delay = Duration.milliseconds(250)
        var readsSinceClosed = 0
        while true {
            do {
                let status = try await localSendStatus(appState, accountRef, groupIdHex, clientToken)
                switch status {
                case .queued, .engineOwned:
                    break
                case .completed(let summary) where summary.acceptDisposition == .acceptedPending:
                    if !isPending() { readsSinceClosed += 1 }
                    guard readsSinceClosed <= 20 else { return status }
                default:
                    return status
                }
            } catch {
                guard Self.isRuntimeAway(error) else { return nil }
            }
            do { try await sleep(delay) } catch { return nil }
            delay = min(delay * 2, .seconds(30))
        }
    }

    /// The runtime is closed or reopening, as it is while the app is in the background.
    private static func isRuntimeAway(_ error: Error) -> Bool {
        if case ForegroundRuntimeMutationError.runtimeUnavailable = error { return true }
        switch error as? MarmotKitError {
        case .RuntimeStopping, .StorageClosed, .Io: return true
        case let error?: return error.isTransientStartupReadinessFailure
        case nil: return false
        }
    }
}

/// Tracks in-flight and pending kind-1202 answers and controls for a conversation,
/// enforcing `docs/design/answers-and-controls.md`:
/// - An answer or control stays pending until a later version of some item
///   (or agent message) lists its event id in `settles`.
/// - Tracks who sent settled kind-1202 events so the UI can show who answered.
///
/// Privacy invariant (D-071): never logs request text, secrets, keys, or group ids.
@Observable
@MainActor
final class AgentInteractionStore {
    nonisolated struct PendingRequest: Equatable, Sendable {
        let key: String
        let clientToken: String
        let payload: AgentRequestPayload
        let summary: String
        let senderAccountIdHex: String
        var requestEventIdHex: String?
        var sendFailed: Bool = false
        var statusUnknown: Bool = false
    }

    /// MDK didn't send a request limited to certain members, because someone
    /// else was in the chat.
    nonisolated struct RefusedForNewMember: Error {}

    typealias SendCustomEventOperation = @MainActor (
        _ payload: AgentRequestPayload,
        _ clientToken: String
    ) async throws -> LocalSendAcceptanceFfi

    typealias LocalSendStatusOperation = @MainActor (
        _ clientToken: String
    ) async throws -> LocalSendStatusFfi?

    /// Active pending requests keyed by target/control key.
    private(set) var pendingByKey: [String: PendingRequest] = [:] {
        didSet {
            if pendingByKey != oldValue {
                pendingRevision &+= 1
            }
        }
    }
    /// Monotonic counter bumped whenever `pendingByKey` changes, for caching
    /// per-agent participant projections.
    private(set) var pendingRevision: Int = 0
    /// Known senders (accountIdHex) of kind-1202 request events, keyed by event id.
    private(set) var requestSenderByEventId: [String: String] = [:]
    /// All sender-scoped `(agentPubkeyHex, requestEventIdHex)` settlements observed
    /// across the conversation. Per `features/agents-in-chats.md`, only an event from
    /// the targeted agent settles a request.
    private(set) var settledEvents: Set<AgentSettledEventKey> = []
    /// Event IDs we already asked MDK storage to resolve senders for.
    @ObservationIgnored private var queriedKind1202ForSettledIds: Set<String> = []

    static func itemKey(targetEventIdHex: String) -> String {
        "item:\(targetEventIdHex)"
    }

    static func stopKey(agentPubkeyHex: String, targetEventIdHex: String?) -> String {
        "stop:\(agentPubkeyHex):\(targetEventIdHex ?? "turn")"
    }

    static func newSessionKey(agentPubkeyHex: String) -> String {
        "new_session:\(agentPubkeyHex)"
    }

    static func setSettingKey(agentPubkeyHex: String, settingId: String) -> String {
        "set:\(agentPubkeyHex):\(settingId)"
    }

    static func ownActionKey(agentPubkeyHex: String, actionId: String) -> String {
        "own:\(agentPubkeyHex):\(actionId)"
    }

    func pendingRequest(forKey key: String) -> PendingRequest? {
        pendingByKey[key]
    }

    func pendingRequest(forItemEventId messageIdHex: String) -> PendingRequest? {
        pendingByKey[Self.itemKey(targetEventIdHex: messageIdHex)]
    }

    func pendingRequests(for summary: AgentSubagentThreadSummary?) -> [String: PendingRequest] {
        guard let summary else { return [:] }
        var result: [String: PendingRequest] = [:]
        for item in summary.waitingInteractions {
            if let pending = pendingRequest(forItemEventId: item.messageIdHex) {
                result[item.messageIdHex] = pending
            }
        }
        return result
    }

    func isPending(key: String) -> Bool {
        guard let pending = pendingByKey[key] else { return false }
        return !pending.sendFailed
    }

    /// Repeatable controls stay tappable while `statusUnknown` is true so the
    /// user can trigger a status recheck (and retry if MDK rejected the send).
    func isControlDisabled(key: String) -> Bool {
        guard let pending = pendingByKey[key] else { return false }
        return !pending.sendFailed && !pending.statusUnknown
    }

    /// Returns the account ID hex of the person who answered/triggered the item
    /// if any event id in `item.settles` has a known sender.
    func settledByAccountId(for projection: AgentItemProjection) -> String? {
        for eventId in projection.item.settles {
            if let sender = requestSenderByEventId[eventId] {
                return sender
            }
        }
        return nil
    }

    /// Records senders learned from durable kind-1202 records in MDK storage.
    func recordRequestSenders(_ records: [AppMessageRecordFfi]) {
        for record in records where record.kind == MessageSemantics.kindAgentOperation {
            guard !record.messageIdHex.isEmpty, !record.sender.isEmpty else { continue }
            if requestSenderByEventId[record.messageIdHex] != record.sender {
                requestSenderByEventId[record.messageIdHex] = record.sender
            }
        }
    }

    /// Returns settled event IDs whose sender is unknown and has not yet been queried.
    func unknownSettledEventIds(in projections: [AgentItemProjection]) -> Set<String> {
        var missing: Set<String> = []
        for projection in projections {
            for eventId in projection.item.settles {
                if requestSenderByEventId[eventId] == nil && !queriedKind1202ForSettledIds.contains(eventId) {
                    missing.insert(eventId)
                }
            }
        }
        return missing
    }

    func markSettledIdsQueried(_ ids: Set<String>) {
        queriedKind1202ForSettledIds.formUnion(ids)
    }

    /// Reconciles pending requests against the latest sender-scoped settlements
    /// observed across all loaded items and agent messages.
    func reconcile(settledEvents latestSettled: Set<AgentSettledEventKey>) {
        if latestSettled != settledEvents {
            settledEvents = latestSettled
        }
        guard !pendingByKey.isEmpty else { return }
        for (key, pending) in pendingByKey {
            if let eventId = pending.requestEventIdHex,
               let targetAgent = pending.payload.targetAgentPubkeyHex,
               latestSettled.contains(AgentSettledEventKey(agentPubkeyHex: targetAgent, requestEventIdHex: eventId)) {
                pendingByKey.removeValue(forKey: key)
            }
        }
    }

    /// Sends a kind-1202 request, tracking it as pending until settled by an item's `settles`.
    /// When an error leaves admission ambiguous (such as cancellation or worker timeout),
    /// probes `checkStatus` with the same `clientToken` before resending:
    /// - Confirmed admission recovers without sending again.
    /// - Confirmed rejection allows minting a fresh token.
    /// - A missing status (`nil`) never mints a fresh token; only retrying the exact
    ///   same payload reuses the original `clientToken` (which MDK deduplicates).
    @discardableResult
    func submit(
        key: String,
        summary: String,
        senderAccountIdHex: String,
        payload: AgentRequestPayload,
        checkStatus: LocalSendStatusOperation? = nil,
        send: SendCustomEventOperation
    ) async throws -> LocalSendAcceptanceFfi? {
        var reusableToken: String?
        if let existing = pendingByKey[key], !existing.sendFailed {
            guard existing.statusUnknown, let checkStatus else {
                return existing.requestEventIdHex.map {
                    LocalSendAcceptanceFfi(clientToken: existing.clientToken, messageIdHex: $0)
                }
            }
            let status: LocalSendStatusFfi?
            do {
                status = try await checkStatus(existing.clientToken)
            } catch {
                return nil
            }
            guard pendingByKey[key]?.clientToken == existing.clientToken else {
                return nil
            }
            if let resolved = try applySendStatus(
                key: existing.key,
                token: existing.clientToken,
                senderAccountIdHex: existing.senderAccountIdHex,
                status: status,
                ambiguousWhenMissing: true
            ) {
                return resolved
            }
            if pendingByKey[key]?.sendFailed != true {
                guard existing.payload == payload else {
                    return nil
                }
                reusableToken = existing.clientToken
            }
        }

        let token = reusableToken ?? UUID().uuidString
        let pending = PendingRequest(
            key: key,
            clientToken: token,
            payload: payload,
            summary: summary,
            senderAccountIdHex: senderAccountIdHex,
            requestEventIdHex: nil,
            sendFailed: false,
            statusUnknown: false
        )
        pendingByKey[key] = pending
        do {
            let acceptance = try await send(payload, token)
            recordAccepted(
                key: key,
                token: token,
                messageIdHex: acceptance.messageIdHex,
                senderAccountIdHex: senderAccountIdHex
            )
            return acceptance
        } catch {
            if let checkStatus {
                do {
                    let status = try await checkStatus(token)
                    if let recovered = try applySendStatus(
                        key: key,
                        token: token,
                        senderAccountIdHex: senderAccountIdHex,
                        status: status,
                        ambiguousWhenMissing: MediaSubmissionRecovery.isAmbiguousWithoutStatus(error)
                    ) {
                        return recovered
                    }
                } catch let refusal as RefusedForNewMember {
                    throw refusal
                } catch {
                    if pendingByKey[key]?.clientToken == token {
                        pendingByKey[key]?.sendFailed = false
                        pendingByKey[key]?.statusUnknown = true
                    }
                }
            } else if pendingByKey[key]?.clientToken == token {
                let ambiguous = MediaSubmissionRecovery.isAmbiguousWithoutStatus(error)
                pendingByKey[key]?.sendFailed = !ambiguous
                pendingByKey[key]?.statusUnknown = ambiguous
            }
            throw error
        }
    }

    private func recordAccepted(
        key: String,
        token: String,
        messageIdHex: String,
        senderAccountIdHex: String
    ) {
        if !messageIdHex.isEmpty {
            requestSenderByEventId[messageIdHex] = senderAccountIdHex
        }
        guard let existing = pendingByKey[key], existing.clientToken == token else { return }
        if !messageIdHex.isEmpty,
           let targetAgent = existing.payload.targetAgentPubkeyHex,
           settledEvents.contains(AgentSettledEventKey(agentPubkeyHex: targetAgent, requestEventIdHex: messageIdHex)) {
            pendingByKey.removeValue(forKey: key)
        } else {
            pendingByKey[key]?.requestEventIdHex = messageIdHex.isEmpty ? nil : messageIdHex
            pendingByKey[key]?.sendFailed = false
            pendingByKey[key]?.statusUnknown = false
        }
    }

    /// Marks an accepted request that MDK then didn't send.
    func markUnsent(key: String, token: String) {
        guard pendingByKey[key]?.clientToken == token else { return }
        pendingByKey[key]?.sendFailed = true
    }

    private func applySendStatus(
        key: String,
        token: String,
        senderAccountIdHex: String,
        status: LocalSendStatusFfi?,
        ambiguousWhenMissing: Bool
    ) throws -> LocalSendAcceptanceFfi? {
        guard pendingByKey[key]?.clientToken == token else { return nil }
        switch status {
        case .queued(let messageIdHex), .engineOwned(let messageIdHex):
            recordAccepted(
                key: key,
                token: token,
                messageIdHex: messageIdHex,
                senderAccountIdHex: senderAccountIdHex
            )
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: messageIdHex)
        case .completed(let summary):
            let messageIdHex = summary.messageIds.first ?? ""
            recordAccepted(
                key: key,
                token: token,
                messageIdHex: messageIdHex,
                senderAccountIdHex: senderAccountIdHex
            )
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: messageIdHex)
        case .rejected, .refusedNewMembers:
            pendingByKey[key]?.sendFailed = true
            pendingByKey[key]?.statusUnknown = false
            if status == .refusedNewMembers { throw RefusedForNewMember() }
            return nil
        case nil:
            pendingByKey[key]?.sendFailed = !ambiguousWhenMissing
            pendingByKey[key]?.statusUnknown = ambiguousWhenMissing
            return nil
        }
    }

    func clearFailed(key: String) {
        if pendingByKey[key]?.sendFailed == true {
            pendingByKey.removeValue(forKey: key)
        }
    }
}
