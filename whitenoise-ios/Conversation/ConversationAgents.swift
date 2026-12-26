import Combine
import Foundation
import MarmotKit

/// The agents in one chat: who they are, what they're doing and waiting for,
/// and the answers and controls this account sends them.
@MainActor
final class ConversationAgents {
    /// The chat the agents are in, read whenever it's needed.
    struct Chat {
        let groupIdHex: () -> String
        let memberCount: () -> Int
        let displayName: (_ accountIdHex: String) -> String
    }

    /// Pending kind-1202 answers and controls until an agent item settles them,
    /// and who answered the settled ones.
    let interactions = AgentInteractionStore()
    let chat: Chat

    private weak var appState: AppState?
    private let timelineStore: TimelineStore
    private let calls: AgentRequestCalls
    private var requestSenderLoadTask: Task<Void, Never>?
    private var stateHydrationTask: Task<Void, Never>?
    private var projectionCancellable: AnyCancellable?
    private var participantsCache: (
        timelineGeneration: Int,
        pendingRevision: Int,
        isTwoPersonChat: Bool,
        participants: [AgentChatParticipant]
    )?

    init(appState: AppState?, timelineStore: TimelineStore, chat: Chat, calls: AgentRequestCalls = .live) {
        self.appState = appState
        self.timelineStore = timelineStore
        self.chat = chat
        self.calls = calls
        timelineStore.onAgentProjectionUpdated = { [weak self] in self?.reconcileInteractions() }
    }

    isolated deinit {
        requestSenderLoadTask?.cancel()
        stateHydrationTask?.cancel()
        projectionCancellable?.cancel()
    }

    private var myAccountId: String? { appState?.activeAccount?.accountIdHex }

    /// Follows the agents' sessions and status, also outside the loaded window.
    func start(accountRef: String) {
        hydrateState(accountRef: accountRef)
        observeProjections(accountRef: accountRef)
    }

    func stop() {
        stateHydrationTask?.cancel()
        stateHydrationTask = nil
        projectionCancellable?.cancel()
        projectionCancellable = nil
    }

    func eventDisplay(for item: TimelineItem) -> AgentEventPresentation.Display? {
        timelineStore.agentEventDisplay(for: item)
    }

    func item(forMessageId messageIdHex: String) -> AgentItemProjection? {
        timelineStore.agentItemProjection(forMessageId: messageIdHex)
    }

    func subagentThread(forTaskMessageId taskMessageIdHex: String) -> AgentSubagentThreadSummary? {
        timelineStore.subagentThreadSummary(forTaskMessageId: taskMessageIdHex)
    }

    func subagentThreadItems(forTaskMessageId taskMessageIdHex: String) -> [TimelineItem] {
        timelineStore.subagentThreadItems(forTaskMessageId: taskMessageIdHex)
    }

    var participants: [AgentChatParticipant] {
        let pendingRevision = interactions.pendingRevision
        guard timelineStore.hasAgentContent || !interactions.pendingByKey.isEmpty else { return [] }
        let generation = timelineStore.timelineProjectionGeneration
        let twoPerson = isTwoPersonChat
        if let cached = participantsCache,
           cached.timelineGeneration == generation,
           cached.pendingRevision == pendingRevision,
           cached.isTwoPersonChat == twoPerson {
            return cached.participants
        }
        let built = timelineStore.agentChatParticipants(
            pendingRequests: Array(interactions.pendingByKey.values),
            isTwoPersonChat: twoPerson
        )
        participantsCache = (generation, pendingRevision, twoPerson, built)
        return built
    }

    /// Primary participant driving the bottom activity bar (prefers one with a
    /// running turn, then one with waiting interactions, then latest session).
    var primaryParticipant: AgentChatParticipant? {
        let participants = participants
        if let running = participants.last(where: { $0.runningTurn != nil }) {
            return running
        }
        if let waiting = participants.last(where: { !$0.waitingInteractions.isEmpty }) {
            return waiting
        }
        if let withSession = participants.last(where: { $0.session != nil }) {
            return withSession
        }
        return participants.last
    }

    var waitingInteractions: [AgentWaitingInteraction] {
        participants.flatMap(\.waitingInteractions)
    }

    var runningSubagents: [AgentActiveSubagent] {
        participants.flatMap(\.activeSubagents)
    }

    func waitingForText(for projection: AgentItemProjection, isApproval: Bool) -> String? {
        guard let rights = sessionRights(forAgent: projection.sender) else { return nil }
        let holders = isApproval ? rights.approve : rights.prompt
        return AgentRightsPresentation.waitingForText(
            holders: holders,
            myAccountId: myAccountId,
            displayName: { self.chat.displayName($0) },
            isApproval: isApproval
        )
    }

    var latestSessions: [AgentItemProjection] {
        timelineStore.latestAgentSessions()
    }

    /// Liveness status notice for `agentPubkeyHex` (D-199). Only shown in the
    /// owner's two-person chat with the agent.
    func liveness(ofAgent agentPubkeyHex: String) -> AgentItemProjection? {
        guard isTwoPersonChat else { return nil }
        return participants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.livenessNotice
    }

    /// Whether Stop should be offered for `agentPubkeyHex` based on `session.capabilities.interrupt` (D-196).
    func canInterrupt(_ agentPubkeyHex: String) -> Bool {
        participants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.canInterrupt ?? true
    }

    /// Current session item's first-event `messageIdHex` for `agentPubkeyHex`,
    /// used as the optional `e` tag on `set`/`own`/`new_session` requests.
    private func sessionMessageId(forAgent agentPubkeyHex: String) -> String? {
        participants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.session?.messageIdHex
    }

    /// Current session's `rights` for `agentPubkeyHex` (informational only, D-176/D-182).
    private func sessionRights(forAgent agentPubkeyHex: String) -> AgentItemBody.SessionRights? {
        participants.first(where: {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        })?.session?.sessionBody?.rights
    }

    /// D-041: a secret question may only be answered from the chat when there are
    /// exactly two members (the person and the agent).
    var isTwoPersonChat: Bool {
        AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: chat.memberCount())
    }

    func answeredByName(for projection: AgentItemProjection) -> String? {
        guard let senderHex = interactions.settledByAccountId(for: projection) else { return nil }
        if let me = myAccountId, senderHex.caseInsensitiveCompare(me) == .orderedSame {
            return L10n.string("You")
        }
        return chat.displayName(senderHex)
    }

    func reconcileInteractions() {
        interactions.reconcile(settledEvents: timelineStore.settledAgentEvents)
        let settledWaitingIds = timelineStore.consumeSettledWaitingNotificationIds()
        if !settledWaitingIds.isEmpty,
           let appState,
           let accountRef = appState.activeAccountRef {
            let groupIdHex = chat.groupIdHex()
            Task { @MainActor in
                await appState.notifications.removeDeliveredNotificationsForSettledAgentItems(
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    settledItemMessageIdHexes: settledWaitingIds
                )
            }
        }
        let missing = interactions.unknownSettledEventIds(in: timelineStore.allAgentItemProjections())
        guard !missing.isEmpty else { return }
        loadKind1202RequestSenders(for: missing)
    }

    /// Subscribes synchronously with unlimited demand to MDK's live projection
    /// stream for this conversation so bursts of edits/deletions targeting
    /// off-window `session` and liveness `notice(kind: "status")` items
    /// (heartbeats, model/context updates, settlements) are never dropped.
    private func observeProjections(accountRef: String) {
        guard let appState else { return }
        let groupIdHex = chat.groupIdHex()
        projectionCancellable?.cancel()
        projectionCancellable = appState.attachmentProjectionUpdates.sink { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard event.update.groupIdHex.caseInsensitiveCompare(groupIdHex) == .orderedSame,
                      event.accountIdHex.caseInsensitiveCompare(accountRef) == .orderedSame
                else { return }
                if self.timelineStore.observeOffWindowAgentProjectionUpdate(event.update) {
                    self.reconcileInteractions()
                }
            }
        }
    }

    /// Hydrates MDK's already-folded `session` and liveness `notice(kind: "status")`
    /// records from durable storage so header/sheet controls remain populated even
    /// when their first events sit thousands of messages outside the active window.
    private func hydrateState(accountRef: String) {
        guard let appState else { return }
        let groupIdHex = chat.groupIdHex()
        let calls = calls
        stateHydrationTask?.cancel()
        stateHydrationTask = Task { @MainActor [weak self] in
            guard let records = try? await AgentOffWindowHydration.hydrate(
                groupIdHex: groupIdHex,
                fetchFirstEvents: {
                    try await calls.loadAgentItemFirstEvents(appState, accountRef, groupIdHex)
                },
                fetchTimelinePage: { query in
                    try await calls.loadTimelinePage(appState, accountRef, query)
                }
            ), !Task.isCancelled else { return }
            guard let self else { return }
            if self.timelineStore.applyHydratedAgentRecords(records) {
                self.reconcileInteractions()
            }
        }
    }

    private func loadKind1202RequestSenders(for queriedIds: Set<String>) {
        guard let appState, let accountRef = appState.activeAccountRef else { return }
        let groupIdHex = chat.groupIdHex()
        let calls = calls
        requestSenderLoadTask?.cancel()
        requestSenderLoadTask = Task { @MainActor [weak self] in
            var remaining = queriedIds
            for limit: UInt32 in [200, 2_000, 10_000] {
                guard let records = try? await calls.loadKind1202Messages(
                    appState,
                    accountRef,
                    groupIdHex,
                    limit
                ), !Task.isCancelled else { return }
                guard let self else { return }
                self.interactions.recordRequestSenders(records)
                let resolved = remaining.filter { self.interactions.requestSenderByEventId[$0] != nil }
                if !resolved.isEmpty {
                    self.interactions.markSettledIdsQueried(resolved)
                    remaining.subtract(resolved)
                }
                if remaining.isEmpty {
                    return
                }
                // Fewer rows than requested means durable history is exhausted;
                // mark the remaining IDs queried so we do not re-scan on every update.
                if records.count < Int(limit) {
                    self.interactions.markSettledIdsQueried(remaining)
                    return
                }
            }
            if !remaining.isEmpty {
                self?.interactions.markSettledIdsQueried(remaining)
            }
        }
    }

    func sendApprovalChoice(
        _ choice: AgentItemBody.ApprovalChoice,
        for projection: AgentItemProjection
    ) async {
        let payload = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: projection.sender,
            targetEventIdHex: projection.messageIdHex,
            choiceId: choice.id,
            choiceLabel: choice.label
        )
        await send(
            key: AgentInteractionStore.itemKey(targetEventIdHex: projection.messageIdHex),
            summary: choice.label,
            payload: payload
        )
    }

    func sendQuestionAnswers(
        _ answers: [AgentQuestionReplyPayload],
        for projection: AgentItemProjection,
        containsSecret: Bool,
        summary: String
    ) async {
        if containsSecret && !isTwoPersonChat {
            appState?.present(.error(
                L10n.string("Secret answer"),
                message: L10n.string("Answer it at the terminal.")
            ))
            return
        }
        var payload = AgentRequestBuilder.questionAnswers(
            agentPubkeyHex: projection.sender,
            targetEventIdHex: projection.messageIdHex,
            answers: answers,
            containsSecret: containsSecret,
            nonSecretSummary: containsSecret ? nil : summary
        )
        // Someone may join between the check above and the encryption.
        if containsSecret, let me = myAccountId { payload.onlyToMembers = [me, projection.sender] }
        await send(
            key: AgentInteractionStore.itemKey(targetEventIdHex: projection.messageIdHex),
            summary: containsSecret ? L10n.string("Answer sent") : summary,
            payload: payload
        )
    }

    func sendInterrupt(agentPubkeyHex: String, targetEventIdHex: String?) async {
        let payload = AgentRequestBuilder.interrupt(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex
        )
        await send(
            key: AgentInteractionStore.stopKey(agentPubkeyHex: agentPubkeyHex, targetEventIdHex: targetEventIdHex),
            summary: L10n.string("Stop"),
            payload: payload
        )
    }

    func sendNewSession(agentPubkeyHex: String) async {
        let payload = AgentRequestBuilder.newSession(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await send(
            key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agentPubkeyHex),
            summary: L10n.string("New session"),
            payload: payload
        )
    }

    func sendSetting(
        agentPubkeyHex: String,
        setting: AgentItemBody.SessionSetting,
        value: String
    ) async {
        let displayValue = setting.optionPresentation(for: value).primaryLabel
        let payload = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agentPubkeyHex,
            settingId: setting.id,
            value: value,
            label: setting.label,
            valueDisplayLabel: displayValue,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await send(
            key: AgentInteractionStore.setSettingKey(agentPubkeyHex: agentPubkeyHex, settingId: setting.id),
            summary: "\(setting.label): \(displayValue)",
            payload: payload
        )
    }

    func sendOwnAction(
        agentPubkeyHex: String,
        action: AgentItemBody.SessionAction
    ) async {
        let payload = AgentRequestBuilder.ownAction(
            agentPubkeyHex: agentPubkeyHex,
            actionId: action.id,
            label: action.label,
            targetEventIdHex: sessionMessageId(forAgent: agentPubkeyHex)
        )
        await send(
            key: AgentInteractionStore.ownActionKey(agentPubkeyHex: agentPubkeyHex, actionId: action.id),
            summary: action.label,
            payload: payload
        )
    }

    func recheckRequestStatus(forKey key: String) async {
        guard let pending = interactions.pendingRequest(forKey: key),
              pending.statusUnknown,
              !pending.sendFailed else { return }
        await send(
            key: pending.key,
            summary: pending.summary,
            payload: pending.payload
        )
    }

    private func send(
        key: String,
        summary: String,
        payload: AgentRequestPayload
    ) async {
        guard let appState,
              let accountRef = appState.activeAccountRef,
              let senderId = myAccountId else { return }
        let groupIdHex = chat.groupIdHex()
        let calls = calls
        let announced = appState.runtimeEvents.refusedIntentAnnouncements.secretAnswers[groupIdHex]
        do {
            let acceptance = try await interactions.submit(
                key: key,
                summary: summary,
                senderAccountIdHex: senderId,
                payload: payload,
                checkStatus: { token in
                    try await calls.localSendStatus(appState, accountRef, groupIdHex, token)
                }
            ) { request, token in
                try await calls.sendCustomEvent(appState, accountRef, groupIdHex, request, token)
            }
            guard payload.onlyToMembers != nil, let token = acceptance?.clientToken else { return }
            // On its own, so that leaving the chat doesn't hide a refusal.
            Task { [weak self] in
                let status = await calls.finalStatus(
                    appState, accountRef: accountRef, groupIdHex: groupIdHex, clientToken: token,
                    isPending: { self?.interactions.pendingRequest(forKey: key)?.clientToken == token })
                guard status == .refusedNewMembers || status == .rejected else { return }
                self?.interactions.markUnsent(key: key, token: token)
                // MDK raises an event if it refuses a send it had held, but that
                // is lost while the app is suspended.
                guard status == .refusedNewMembers,
                      appState.runtimeEvents.refusedIntentAnnouncements.secretAnswers[groupIdHex] == announced else { return }
                appState.present(GroupChangeNotice.secretAnswerNotSent)
            }
        } catch is AgentInteractionStore.RefusedForNewMember {
            appState.present(GroupChangeNotice.secretAnswerNotSent)
        } catch {
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't send action"), error: error))
        }
    }
}
