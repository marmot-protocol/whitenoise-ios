import Combine
import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// A chat with agents that exists only as rows.
@MainActor
private struct AgentChat {
    let store: TimelineStore
    let agents: ConversationAgents

    init(groupIdHex: String = hex("bb"), memberCount: Int = 3, appState: AppState? = nil, calls: AgentRequestCalls = .live) {
        store = TimelineStore(appState: appState, groupIdHex: groupIdHex)
        agents = ConversationAgents(
            appState: appState,
            timelineStore: store,
            chat: .init(groupIdHex: { groupIdHex }, memberCount: { memberCount }, displayName: { $0 }),
            calls: calls
        )
    }
}

struct AgentItemSupportTests {

    // MARK: - Item body parsing (all 11 types + fallback + cuts + privacy)

    @Test func parsesAllElevenItemTypesAndUnknownFallback() throws {
        // 1. turn
        let turn = AgentItemBody.parse(
            fieldsJson: #"{"type":"turn","body":{"started_by":"user","duration_ms":9341,"usage":{"input_tokens":31085,"output_tokens":71}}}"#,
            expectedType: "turn"
        )
        guard case .turn(let turnBody) = turn else {
            Issue.record("Expected .turn")
            return
        }
        #expect(turnBody.startedBy == "user")
        #expect(turnBody.durationMs == 9341)
        #expect(turnBody.usage?.inputTokens == 31085)
        #expect(turnBody.usage?.outputTokens == 71)

        // 2. tool (command + edit)
        let cmdTool = AgentItemBody.parse(
            fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"python3 greet.py","cwd":"/work/demo","exit_code":0,"duration_ms":12,"output":"Hello, world\n"}}"#,
            expectedType: "tool"
        )
        guard case .tool(let cmd) = cmdTool else {
            Issue.record("Expected .tool")
            return
        }
        #expect(cmd.kind == .command)
        #expect(cmd.command == "python3 greet.py")
        #expect(cmd.exitCode == 0)
        #expect(cmd.output == "Hello, world\n")

        let editTool = AgentItemBody.parse(
            fieldsJson: #"{"type":"tool","body":{"kind":"edit","name":"apply_patch","changes":[{"path":"/work/demo/greet.py","change":"update","diff":"-old\n+new\n"}]}}"#,
            expectedType: "tool"
        )
        guard case .tool(let edit) = editTool else {
            Issue.record("Expected edit .tool")
            return
        }
        #expect(edit.kind == .edit)
        #expect(edit.changes.count == 1)
        #expect(edit.changes[0].path == "/work/demo/greet.py")
        #expect(edit.changes[0].change == "update")

        // 3. reasoning
        #expect(AgentItemBody.parse(fieldsJson: #"{"type":"reasoning","body":{}}"#, expectedType: "reasoning") == .reasoning)

        // 4. approval
        let approval = AgentItemBody.parse(
            fieldsJson: #"{"type":"approval","body":{"subject":"exec-1","choices":[{"id":"c0","label":"Allow once","effect":"allow"},{"id":"c1","label":"Deny","effect":"deny"}]}}"#,
            expectedType: "approval"
        )
        guard case .approval(let approvalBody) = approval else {
            Issue.record("Expected .approval")
            return
        }
        #expect(approvalBody.choices.count == 2)
        #expect(approvalBody.choices[0].isAllow)
        #expect(approvalBody.choices[1].isDeny)

        // 5. question
        let question = AgentItemBody.parse(
            fieldsJson: #"{"type":"question","body":{"answer_via":"request","questions":[{"id":"q0","header":"Greeting","text":"Which greeting?","multiple":false,"allow_text":true,"secret":true,"options":[{"id":"o0","label":"Hello","description":"Friendly"}]}]}}"#,
            expectedType: "question"
        )
        guard case .question(let questionBody) = question else {
            Issue.record("Expected .question")
            return
        }
        #expect(!questionBody.isAnsweredByMessage)
        #expect(questionBody.hasSecretQuestion)
        #expect(questionBody.questions.first?.options.first?.label == "Hello")

        // 6. plan
        let plan = AgentItemBody.parse(
            fieldsJson: #"{"type":"plan","body":{"entries":[{"text":"Write tests","state":"done"},{"text":"Ship build","state":"running"}]}}"#,
            expectedType: "plan"
        )
        guard case .plan(let planBody) = plan else {
            Issue.record("Expected .plan")
            return
        }
        #expect(planBody.entries.count == 2)
        #expect(planBody.entries[0].state == "done")

        // 7. task
        let task = AgentItemBody.parse(
            fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Update tests"}}"#,
            expectedType: "task"
        )
        guard case .task(let taskBody) = task else {
            Issue.record("Expected .task")
            return
        }
        #expect(taskBody.kind == "subagent")
        #expect(taskBody.description == "Update tests")

        // 8. notice (refused)
        let notice = AgentItemBody.parse(
            fieldsJson: #"{"type":"notice","body":{"kind":"refused","reason":"not_allowed"}}"#,
            expectedType: "notice"
        )
        guard case .notice(let noticeBody) = notice else {
            Issue.record("Expected .notice")
            return
        }
        #expect(noticeBody.kind == "refused")
        #expect(noticeBody.reason == "not_allowed")

        // 9. error
        let error = AgentItemBody.parse(
            fieldsJson: #"{"type":"error","body":{"request":"turn/start","code":-32600,"will_retry":true}}"#,
            expectedType: "error"
        )
        guard case .error(let errorBody) = error else {
            Issue.record("Expected .error")
            return
        }
        #expect(errorBody.code == -32600)
        #expect(errorBody.willRetry == true)

        // 10. session
        let session = AgentItemBody.parse(
            fieldsJson: #"{"type":"session","body":{"harness_version":"0.169.0","settings":[{"id":"model","label":"Model","value":"gpt-6.1-sol","options":["gpt-6.1-sol","o4"],"approve":false}],"actions":[{"id":"compact","label":"Compact"}],"commands":[{"name":"help","description":"Show help","hint":""}]}}"#,
            expectedType: "session"
        )
        guard case .session(let sessionBody) = session else {
            Issue.record("Expected .session")
            return
        }
        #expect(sessionBody.harnessVersion == "0.169.0")
        #expect(sessionBody.settings.first?.options?.count == 2)
        #expect(sessionBody.actions.first?.id == "compact")
        #expect(sessionBody.commands.first?.name == "help")

        // 11. message + unknown fallback
        #expect(AgentItemBody.parse(fieldsJson: #"{"type":"message","body":{"phase":"commentary"}}"#, expectedType: "message")
                == .message(.init(phase: "commentary", parent: nil)))
        #expect(AgentItemBody.parse(fieldsJson: #"{"type":"future_type","body":{"foo":1}}"#, expectedType: "future_type") == .unknown)
        #expect(AgentItemBody.parse(fieldsJson: "not json", expectedType: "tool") == .unknown)
    }

    @Test func parsesCutTagsAndRedactsDebugDescription() {
        let secret = "super-secret-command-arg"
        let item = makeAgentItem(
            itemType: "tool",
            state: .done,
            title: "Ran a command",
            fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"\#(secret)"}}"#
        )
        let projection = AgentItemProjection.parse(
            messageIdHex: hex("01"),
            sender: hex("aa"),
            item: item,
            firstEventMissing: true,
            thread: nil,
            plaintext: secret,
            tags: [
                MessageTagFfi(values: ["cut", "output", "81920"]),
                MessageTagFfi(values: ["cut", "diffs", "3"]),
            ]
        )
        #expect(projection.firstEventMissing)
        #expect(projection.cuts.count == 2)
        #expect(projection.cuts[0].field == "output")
        #expect(projection.cuts[0].value == 81920)
        #expect(projection.cuts[1].field == "diffs")
        #expect(projection.cuts[1].value == 3)

        // Privacy (D-071): debugDescription never leaks plaintext, command, sender, or event id.
        let debug = projection.debugDescription
        #expect(!debug.contains(secret))
        #expect(!debug.contains(hex("01")))
        #expect(!debug.contains(hex("aa")))
    }

    // MARK: - Kind 1202 Request Builder & Secret Privacy Policy

    @Test func requestBuilderMatchesWireFormatForAllActions() throws {
        let agent = hex("aa")
        let target = hex("bb")

        // Approval choice
        let approval = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: agent,
            targetEventIdHex: target,
            choiceId: "c0",
            choiceLabel: "Allow once"
        )
        #expect(approval.kind == 1202)
        #expect(approval.content == "Allow once")
        #expect(approval.tags.contains(["p", agent]))
        #expect(approval.tags.contains(["e", target]))
        let approvalDetails = try decodeJSONObject(approval.tags.first(where: { $0.first == "details" })?[1])
        #expect(approvalDetails["action"] as? String == "choice")
        #expect(approvalDetails["choice"] as? String == "c0")

        // Secret question answer MUST NOT put secret text in content
        let secretReply = AgentRequestBuilder.questionAnswers(
            agentPubkeyHex: agent,
            targetEventIdHex: target,
            answers: [AgentQuestionReplyPayload(question: "pw", options: [], text: "hunter2")],
            containsSecret: true,
            nonSecretSummary: "hunter2"
        )
        #expect(secretReply.content == "Answered")
        #expect(!secretReply.content.contains("hunter2"))
        let qDetails = try decodeJSONObject(secretReply.tags.first(where: { $0.first == "details" })?[1])
        #expect(qDetails["action"] as? String == "questions")
        let qList = try #require(qDetails["questions"] as? [[String: Any]])
        #expect(qList.count == 1)
        #expect(qList[0]["question"] as? String == "pw")
        #expect(qList[0]["text"] as? String == "hunter2")

        // Interrupt with target turn
        let stop = AgentRequestBuilder.interrupt(agentPubkeyHex: agent, targetEventIdHex: target)
        #expect(stop.content == "Stop")
        #expect(stop.tags.contains(["e", target]))
        let stopDetails = try decodeJSONObject(stop.tags.first(where: { $0.first == "details" })?[1])
        #expect(stopDetails["action"] as? String == "interrupt")

        // New session (no e tag)
        let newSession = AgentRequestBuilder.newSession(agentPubkeyHex: agent)
        #expect(!newSession.tags.contains(where: { $0.first == "e" }))
        let nsDetails = try decodeJSONObject(newSession.tags.first(where: { $0.first == "details" })?[1])
        #expect(nsDetails["action"] as? String == "new_session")

        // Set setting
        let setModel = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agent,
            settingId: "model",
            value: "gpt-6.1-sol",
            label: "Model"
        )
        #expect(setModel.content == "Model: gpt-6.1-sol")
        let setDetails = try decodeJSONObject(setModel.tags.first(where: { $0.first == "details" })?[1])
        #expect(setDetails["action"] as? String == "set")
        #expect(setDetails["setting"] as? String == "model")
        #expect(setDetails["value"] as? String == "gpt-6.1-sol")

        // Own action
        let compact = AgentRequestBuilder.ownAction(agentPubkeyHex: agent, actionId: "compact", label: "Compact")
        let ownDetails = try decodeJSONObject(compact.tags.first(where: { $0.first == "details" })?[1])
        #expect(ownDetails["action"] as? String == "own")
        #expect(ownDetails["id"] as? String == "compact")
    }

    @Test func secretQuestionsAreOnlyAllowedInTwoPersonChats() {
        #expect(!AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: 0))
        #expect(!AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: 1))
        #expect(AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: 2))
        #expect(!AgentQuestionPrivacyPolicy.canAnswerSecretQuestionInChat(memberCount: 3))
    }

    @Test func commentaryTagIsDetectedOnAgentWords() {
        let commentaryTags = [
            MessageTagFfi(values: ["turn", "t1"]),
            MessageTagFfi(values: ["phase", "commentary"]),
        ]
        let finalTags = [
            MessageTagFfi(values: ["turn", "t1"]),
        ]
        #expect(MessageSemantics.isAgentCommentary(tags: commentaryTags))
        #expect(!MessageSemantics.isAgentCommentary(tags: finalTags))
    }

    // MARK: - Pending -> Settled lifecycle

    @MainActor
    @Test func pendingRequestClearsOnlyWhenEventIdAppearsInSettles() async throws {
        let store = AgentInteractionStore()
        let agent = hex("aa")
        let approvalId = hex("10")
        let requestId = hex("99")
        let me = hex("22")

        let payload = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: agent,
            targetEventIdHex: approvalId,
            choiceId: "c0",
            choiceLabel: "Allow once"
        )
        let key = AgentInteractionStore.itemKey(targetEventIdHex: approvalId)
        _ = try await store.submit(
            key: key,
            summary: "Allow once",
            senderAccountIdHex: me,
            payload: payload
        ) { _, token in
            LocalSendAcceptanceFfi(clientToken: token, messageIdHex: requestId)
        }

        // Still pending before any item from the targeted agent settles it.
        #expect(store.isPending(key: key))
        store.reconcile(settledEvents: [
            AgentSettledEventKey(agentPubkeyHex: agent, requestEventIdHex: hex("88")),
            // Another member/agent naming `requestId` in `settles` MUST NOT clear pending state.
            AgentSettledEventKey(agentPubkeyHex: hex("bb"), requestEventIdHex: requestId),
        ])
        #expect(store.isPending(key: key))

        // Clears once the targeted agent lists `requestId` in `settles`.
        store.reconcile(settledEvents: [
            AgentSettledEventKey(agentPubkeyHex: agent, requestEventIdHex: requestId)
        ])
        #expect(!store.isPending(key: key))

        // Sender is known for the settled item.
        let settledItem = AgentItemProjection.parse(
            messageIdHex: approvalId,
            sender: agent,
            item: makeAgentItem(
                version: 2,
                itemType: "approval",
                state: .done,
                title: "Allow this command?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow once","effect":"allow"}],"answer":{"choice":"c0"}}}"#,
                settles: [requestId]
            ),
            firstEventMissing: false,
            thread: nil,
            plaintext: "Answered: Allow once",
            tags: []
        )
        #expect(store.settledByAccountId(for: settledItem) == me)
    }

    // MARK: - TimelineStore: in-place edits, old Hermes fallback, subagent threads, running turns

    @MainActor
    @Test func timelineUpdatesToolInPlaceAndKeepsPlainKind1201Visible() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Agent Chat", id: hex("bb")))
        let agent = hex("aa")
        let toolId = hex("01")
        let legacyHermesId = hex("02")

        let runningTool = timelineRecord(
            messageIdHex: toolId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "python3 greet.py",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["v", "1"]), MessageTagFfi(values: ["state", "running"])],
            timelineAt: 10,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "tool",
                state: .running,
                title: "Running a command",
                fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"python3 greet.py"}}"#
            )
        )
        // Old Hermes kind 1201 with no `agent_item` and non-JSON plain text must still show.
        let legacyHermes = timelineRecord(
            messageIdHex: legacyHermesId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Hermes is searching files...",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 11,
            agentItem: nil
        )

        viewModel.show(TimelinePageFfi(messages: [runningTool, legacyHermes], hasMoreBefore: false, hasMoreAfter: false))

        #expect(viewModel.timeline.count == 2)
        #expect(viewModel.agents.item(forMessageId: toolId)?.item.state == .running)
        #expect(viewModel.agents.item(forMessageId: legacyHermesId) == nil)
        #expect(AgentEventPresentation.plainFallbackDisplay(for: ConversationViewModel.appMessageRecord(from: legacyHermes)).primaryText == "Hermes is searching files...")

        // Tool transitions running -> done in place (same messageIdHex, version 2).
        let doneTool = timelineRecord(
            messageIdHex: toolId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "python3 greet.py",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["v", "2"]), MessageTagFfi(values: ["state", "done"])],
            timelineAt: 10,
            agentItem: makeAgentItem(
                version: 2,
                itemType: "tool",
                state: .done,
                title: "Ran a command",
                fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"python3 greet.py","exit_code":0,"output":"Hello\n"}}"#
            )
        )
        viewModel.show(TimelinePageFfi(messages: [doneTool, legacyHermes], hasMoreBefore: false, hasMoreAfter: false))
        #expect(viewModel.timeline.count == 2)
        let updated = try #require(viewModel.agents.item(forMessageId: toolId))
        #expect(updated.item.version == 2)
        #expect(updated.item.state == .done)
    }

    @MainActor
    @Test func subagentThreadHidesChildItemsFromMainChatAndSurfacesWaitingApprovalOnTaskRow() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Codex", id: hex("bb")))
        let agent = hex("aa")
        let turnId = hex("10")
        let taskId = hex("20")
        let childToolId = hex("21")
        let childApprovalId = hex("22")
        let childWordsId = hex("23")

        let turnRecord = timelineRecord(
            messageIdHex: turnId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 1,
            agentItem: makeAgentItem(
                itemType: "turn",
                state: .running,
                title: "Working",
                fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
            )
        )
        let taskRecord = timelineRecord(
            messageIdHex: taskId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Update the tests",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 2,
            agentItem: makeAgentItem(
                itemId: "task:sub1",
                itemType: "task",
                state: .running,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Update the tests"}}"#
            )
        )
        let threadRef = TimelineThreadRefFfi(rootMessageIdHex: taskId, parentMessageIdHex: taskId)
        let childTool = timelineRecord(
            messageIdHex: childToolId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "pytest",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["subagent", "task:sub1"])],
            timelineAt: 3,
            thread: threadRef,
            agentItem: makeAgentItem(
                itemId: "tool:sub1",
                itemType: "tool",
                state: .running,
                title: "Running a command",
                fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"pytest"}}"#
            )
        )
        let childApproval = timelineRecord(
            messageIdHex: childApprovalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "pytest",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["subagent", "task:sub1"])],
            timelineAt: 4,
            thread: threadRef,
            agentItem: makeAgentItem(
                itemId: "approval:sub1",
                itemType: "approval",
                state: .waiting,
                title: "Allow this command?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow once","effect":"allow"}]}}"#,
                alerts: true
            )
        )
        let childWords = timelineRecord(
            messageIdHex: childWordsId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "All tests pass.",
            kind: MessageSemantics.kindComment,
            tags: [
                MessageTagFfi(values: ["E", taskId, "", agent]),
                MessageTagFfi(values: ["K", "1201"]),
                MessageTagFfi(values: ["P", agent]),
                MessageTagFfi(values: ["e", taskId, "", agent]),
                MessageTagFfi(values: ["k", "1201"]),
            ],
            timelineAt: 5,
            thread: threadRef
        )

        viewModel.show(TimelinePageFfi(
            messages: [turnRecord, taskRecord, childTool, childApproval, childWords],
            hasMoreBefore: false,
            hasMoreAfter: false
        ))

        // Main timeline hides the running turn (surfaced in the bottom activity bar)
        // and keeps only the subagent task row — child items live in the thread.
        let mainIds = viewModel.timeline.compactMap { item -> String? in
            if case .message(let r, _) = item.kind { return r.messageIdHex }
            return nil
        }
        #expect(mainIds == [taskId])

        // Running turn is surfaced for the easy-to-reach Stop bar.
        #expect(viewModel.agents.participants.compactMap(\.runningTurn).map(\.messageIdHex) == [turnId])

        // Subagent thread holds all 3 child rows and bubbles the waiting approval up to the task row.
        let summary = try #require(viewModel.agents.subagentThread(forTaskMessageId: taskId))
        #expect(summary.totalEntryCount == 3)
        #expect(summary.directChildMessageIds == [childToolId, childApprovalId, childWordsId])
        #expect(summary.waitingInteractions.map(\.messageIdHex) == [childApprovalId])
        #expect(viewModel.agents.subagentThreadItems(forTaskMessageId: taskId).count == 3)
        #expect(viewModel.agents.waitingInteractions.compactMap(\.parentSubagentTask?.messageIdHex) == [taskId])
        #expect(viewModel.agents.waitingInteractions.map(\.item.messageIdHex) == [childApprovalId])
    }

    // MARK: - CodeRabbit regressions: secret questions, draft insertion, session target, ambiguous sends

    @Test func secretQuestionWithMessageAnswerRequiresTerminalAndMissingMetadataFailsClosed() {
        let secretViaMessage = AgentItemBody.Question(
            answerVia: "message",
            questions: [.init(id: "q1", text: "API key", secret: true)],
            answer: [.init(question: "q1", text: "sk-secret")]
        )
        #expect(secretViaMessage.requiresTerminalForSecrets(isTwoPersonChat: true))
        #expect(secretViaMessage.requiresTerminalForSecrets(isTwoPersonChat: false))
        #expect(secretViaMessage.isAnswerSecret(.init(question: "q1", text: "sk-secret")))

        let secretViaRequest = AgentItemBody.Question(
            answerVia: "request",
            questions: [.init(id: "q1", text: "API key", secret: true)]
        )
        #expect(!secretViaRequest.requiresTerminalForSecrets(isTwoPersonChat: true))
        #expect(secretViaRequest.requiresTerminalForSecrets(isTwoPersonChat: false))

        let missingMetadata = AgentItemBody.Question(
            answerVia: "request",
            questions: [.init(id: "q-nonsecret", text: "Env", secret: false)],
            answer: [.init(question: "q-missing", text: "leaked")]
        )
        #expect(missingMetadata.isAnswerSecret(.init(question: "q-missing", text: "leaked")))
        #expect(!missingMetadata.isAnswerSecret(.init(question: "q-nonsecret", text: "prod")))
    }

    @Test func agentDraftInsertionPreservesNonEmptyDraftAndSkipsActiveEdits() {
        #expect(AgentDraftInsertion.inserting("/compact", into: "", isEditingMessage: false) == "/compact")
        #expect(AgentDraftInsertion.inserting("/compact", into: "   ", isEditingMessage: false) == "/compact")
        #expect(AgentDraftInsertion.inserting("/compact", into: "existing note", isEditingMessage: false) == "existing note\n/compact")
        #expect(AgentDraftInsertion.inserting("/compact", into: "existing ", isEditingMessage: false) == "existing /compact")
        #expect(AgentDraftInsertion.inserting("/compact", into: "editing old msg", isEditingMessage: true) == nil)
        #expect(AgentDraftInsertion.inserting("   ", into: "", isEditingMessage: false) == nil)
    }

    @Test func agentSessionSelectionDoesNotSilentlySwitchWhenTargetLeavesTimeline() {
        let agentA = hex("aa")
        let agentB = hex("bb")
        let sessionB = AgentItemProjection.parse(
            messageIdHex: hex("02"),
            sender: agentB,
            item: makeAgentItem(itemType: "session", state: .running, title: "Session B", fieldsJson: #"{"type":"session","body":{}}"#),
            firstEventMissing: false,
            thread: nil,
            plaintext: "",
            tags: []
        )

        #expect(
            AgentSessionSelection.resolve(sessions: [sessionB], selectedAgentPubkeyHex: nil, initialAgentPubkeyHex: nil)
                == .selected(sessionB)
        )
        #expect(
            AgentSessionSelection.resolve(sessions: [sessionB], selectedAgentPubkeyHex: nil, initialAgentPubkeyHex: agentA)
                == .unavailable(targetPubkeyHex: agentA, alternatives: [sessionB])
        )
        #expect(
            AgentSessionSelection.resolve(sessions: [sessionB], selectedAgentPubkeyHex: agentB, initialAgentPubkeyHex: agentA)
                == .selected(sessionB)
        )
        #expect(
            AgentSessionSelection.resolve(sessions: [], selectedAgentPubkeyHex: nil, initialAgentPubkeyHex: nil)
                == .empty
        )
    }

    @MainActor
    @Test func agentInteractionStoreKeepsAmbiguousErrorPendingAndProbesStatusBeforeRetry() async throws {
        let store = AgentInteractionStore()
        let agent = hex("aa")
        let me = hex("22")
        let key = AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)
        let payload = AgentRequestBuilder.newSession(agentPubkeyHex: agent)

        var sendCount = 0
        var probeStatus: LocalSendStatusFfi?
        do {
            _ = try await store.submit(
                key: key,
                summary: "New Session",
                senderAccountIdHex: me,
                payload: payload,
                checkStatus: { _ in probeStatus }
            ) { _, _ in
                sendCount += 1
                throw CancellationError()
            }
            Issue.record("Expected CancellationError to rethrow when status is unknown")
        } catch is CancellationError {}

        // Still pending while status is unknown, but controls stay enabled for recheck.
        #expect(store.isPending(key: key))
        #expect(!store.isControlDisabled(key: key))
        #expect(store.pendingRequest(forKey: key)?.statusUnknown == true)

        // If the follow-up status probe throws, keep pending and do not mint a duplicate send.
        struct ProbeError: Error {}
        _ = try await store.submit(
            key: key,
            summary: "New Session",
            senderAccountIdHex: me,
            payload: payload,
            checkStatus: { _ in throw ProbeError() }
        ) { _, _ in
            sendCount += 1
            return LocalSendAcceptanceFfi(clientToken: "t2", messageIdHex: hex("77"))
        }
        #expect(sendCount == 1)
        #expect(store.pendingRequest(forKey: key)?.statusUnknown == true)

        // Once MDK confirms rejection, a fresh submission is allowed.
        probeStatus = .rejected
        let retriedId = hex("88")
        let accepted = try await store.submit(
            key: key,
            summary: "New Session",
            senderAccountIdHex: me,
            payload: payload,
            checkStatus: { _ in probeStatus }
        ) { _, token in
            sendCount += 1
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: retriedId)
        }
        #expect(sendCount == 2)
        #expect(accepted?.messageIdHex == retriedId)
        #expect(store.pendingRequest(forKey: key)?.statusUnknown == false)
        #expect(store.isControlDisabled(key: key))
    }

    @MainActor
    @Test func agentInteractionStoreRecoversCompletedQueuedAndEngineOwnedStatusesAndSettles() async throws {
        let store = AgentInteractionStore()
        let agent = hex("aa")
        let me = hex("22")
        let payload = AgentRequestBuilder.newSession(agentPubkeyHex: agent)

        let completedId = hex("c1")
        let completedKey = AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)
        let recoveredCompleted = try await store.submit(
            key: completedKey,
            summary: "New Session",
            senderAccountIdHex: me,
            payload: payload,
            checkStatus: { _ in
                .completed(summary: SendSummaryFfi(published: 1, messageIds: [completedId]))
            }
        ) { _, _ in
            throw CancellationError()
        }
        #expect(recoveredCompleted?.messageIdHex == completedId)
        #expect(store.pendingRequest(forKey: completedKey)?.requestEventIdHex == completedId)
        #expect(store.isControlDisabled(key: completedKey))
        store.reconcile(settledEvents: [
            AgentSettledEventKey(agentPubkeyHex: agent, requestEventIdHex: completedId)
        ])
        #expect(!store.isPending(key: completedKey))

        let queuedId = hex("c2")
        let queuedKey = AgentInteractionStore.stopKey(agentPubkeyHex: agent, targetEventIdHex: hex("11"))
        let recoveredQueued = try await store.submit(
            key: queuedKey,
            summary: "Stop",
            senderAccountIdHex: me,
            payload: payload,
            checkStatus: { _ in .queued(messageIdHex: queuedId) }
        ) { _, _ in
            throw CancellationError()
        }
        #expect(recoveredQueued?.messageIdHex == queuedId)
        #expect(store.pendingRequest(forKey: queuedKey)?.requestEventIdHex == queuedId)

        let engineOwnedId = hex("c3")
        let engineOwnedKey = AgentInteractionStore.ownActionKey(agentPubkeyHex: agent, actionId: "compact")
        let recoveredEngineOwned = try await store.submit(
            key: engineOwnedKey,
            summary: "Compact",
            senderAccountIdHex: me,
            payload: payload,
            checkStatus: { _ in .engineOwned(messageIdHex: engineOwnedId) }
        ) { _, _ in
            throw CancellationError()
        }
        #expect(recoveredEngineOwned?.messageIdHex == engineOwnedId)
        #expect(store.pendingRequest(forKey: engineOwnedKey)?.requestEventIdHex == engineOwnedId)
    }

    @MainActor
    @Test func approvalCardRetryRecoversAmbiguousSendUsingOriginalTokenAndFreshTokenAfterRejection() async throws {
        let appState = AppState.test()
        let me = hex("22")
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "acct-1", accountIdHex: me, localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "acct-1"

        let agent = hex("aa")
        let approvalId = hex("12")
        let key = AgentInteractionStore.itemKey(targetEventIdHex: approvalId)
        let choice = AgentItemBody.ApprovalChoice(id: "c0", label: "Allow once", effect: "allow")
        let approvalProjection = AgentItemProjection.parse(
            messageIdHex: approvalId,
            sender: agent,
            item: makeAgentItem(
                itemId: "approval:1",
                itemType: "approval",
                state: .waiting,
                title: "Allow this command?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow once","effect":"allow"}]}}"#
            ),
            firstEventMissing: false,
            thread: nil,
            plaintext: "git status",
            tags: []
        )

        var capturedTokens: [String] = []
        var probedTokens: [String] = []
        var statusToReturn: LocalSendStatusFfi?
        var shouldFailSend = true

        let calls = AgentRequestCalls(
            sendCustomEvent: { _, accountRef, groupIdHex, payload, token in
                #expect(accountRef == "acct-1")
                #expect(groupIdHex == hex("bb"))
                #expect(payload.kind == MessageSemantics.kindAgentOperation)
                capturedTokens.append(token)
                if shouldFailSend {
                    throw CancellationError()
                }
                return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("99"))
            },
            localSendStatus: { _, accountRef, groupIdHex, token in
                #expect(accountRef == "acct-1")
                #expect(groupIdHex == hex("bb"))
                probedTokens.append(token)
                return statusToReturn
            }
        )
        let chat = AgentChat(appState: appState, calls: calls)

        // Initial approval tap fails ambiguously with nil status -> card shows Pending / Retry.
        await chat.agents.sendApprovalChoice(choice, for: approvalProjection)
        let firstToken = try #require(capturedTokens.first)
        #expect(capturedTokens == [firstToken])
        #expect(probedTokens == [firstToken])
        #expect(chat.agents.interactions.pendingRequest(forKey: key)?.statusUnknown == true)
        #expect(chat.agents.interactions.pendingRequest(forKey: key)?.sendFailed == false)

        // Pending-row Retry when status is still `nil` reuses `firstToken` (no duplicate token).
        statusToReturn = nil
        await chat.agents.recheckRequestStatus(forKey: key)
        #expect(capturedTokens == [firstToken, firstToken])
        #expect(probedTokens == [firstToken, firstToken, firstToken])
        #expect(chat.agents.interactions.pendingRequest(forKey: key)?.statusUnknown == true)

        // When Retry succeeds on the same `nil` path, it admits under `firstToken` and clears statusUnknown.
        shouldFailSend = false
        await chat.agents.recheckRequestStatus(forKey: key)
        #expect(capturedTokens == [firstToken, firstToken, firstToken])
        #expect(chat.agents.interactions.pendingRequest(forKey: key)?.statusUnknown == false)
        #expect(chat.agents.interactions.pendingRequest(forKey: key)?.requestEventIdHex == hex("99"))
        #expect(chat.agents.interactions.isControlDisabled(key: key))

        // On a second approval where MDK explicitly reports `.rejected`, Retry mints a fresh token.
        let secondApprovalId = hex("13")
        let secondKey = AgentInteractionStore.itemKey(targetEventIdHex: secondApprovalId)
        let secondProjection = AgentItemProjection.parse(
            messageIdHex: secondApprovalId,
            sender: agent,
            item: makeAgentItem(
                itemId: "approval:2",
                itemType: "approval",
                state: .waiting,
                title: "Allow build?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow once","effect":"allow"}]}}"#
            ),
            firstEventMissing: false,
            thread: nil,
            plaintext: "swift build",
            tags: []
        )
        capturedTokens.removeAll()
        probedTokens.removeAll()
        statusToReturn = nil
        shouldFailSend = true

        await chat.agents.sendApprovalChoice(choice, for: secondProjection)
        let rejectedToken = try #require(capturedTokens.first)
        #expect(chat.agents.interactions.pendingRequest(forKey: secondKey)?.statusUnknown == true)

        statusToReturn = .rejected
        shouldFailSend = false
        await chat.agents.recheckRequestStatus(forKey: secondKey)
        #expect(probedTokens == [rejectedToken, rejectedToken])
        #expect(capturedTokens.count == 2)
        #expect(capturedTokens[1] != rejectedToken)
        #expect(chat.agents.interactions.pendingRequest(forKey: secondKey)?.requestEventIdHex == hex("99"))
    }

    private func question(_ messageIdHex: String, from agent: String) -> AgentItemProjection {
        AgentItemProjection.parse(
            messageIdHex: messageIdHex,
            sender: agent,
            item: makeAgentItem(
                itemType: "question",
                state: .waiting,
                title: "Password?",
                fieldsJson: #"{"type":"question","body":{"answer_via":"request","questions":[]}}"#
            ),
            firstEventMissing: false,
            thread: nil,
            plaintext: "",
            tags: []
        )
    }

    /// The app looks for a two-person chat when the answer is sent. MDK looks at
    /// the accounts again as it encrypts, so someone who joins between the two
    /// receives nothing.
    @MainActor
    @Test func onlyASecretAnswerIsLimitedToTheTwoPeopleInTheChat() async {
        let chat = AgentAnswerChat()
        await chat.answer(question(hex("12"), from: chat.agent), containsSecret: true)
        await chat.answer(question(hex("13"), from: chat.agent), containsSecret: false)
        #expect(chat.sent.map(\.onlyToMembers) == [[chat.me, chat.agent], nil])
    }

    /// MDK checks the accounts after it has accepted the answer, so the refusal
    /// can be there at once or later. No event is certain to announce it.
    @MainActor
    @Test(arguments: [
        .success(.refusedNewMembers),
        .success(.queued(messageIdHex: hex("99"))),
        .failure(ForegroundRuntimeMutationError.runtimeUnavailable),
        .failure(MarmotKitError.RuntimeStopping),
        .failure(MarmotKitError.StorageClosed(details: "suspended")),
    ] as [Result<LocalSendStatusFfi, any Error>])
    func aRefusedSecretAnswerSaysWhyAndIsNotSentAgain(firstRead: Result<LocalSendStatusFfi, any Error>) async throws {
        let chat = AgentAnswerChat(statusReads: [firstRead, .success(.refusedNewMembers)])
        await chat.answer(question(hex("12"), from: chat.agent), containsSecret: true)
        try await eventually { chat.appState.activeToast?.title == GroupChangeNotice.secretAnswerNotSent.title }
        #expect(chat.pending(question: hex("12"))?.sendFailed == true)
        #expect(chat.sent.count == 1)
    }

    /// What MDK says of an answer it holds until the group settles.
    private static let held = LocalSendStatusFfi.completed(summary: SendSummaryFfi(
        published: 0, messageIds: [hex("99")], acceptDisposition: .acceptedPending, maintenanceDisposition: .ready))

    /// MDK holds an answer while the group settles, and raises an event if it
    /// then refuses it. That is lost if the app is suspended meanwhile.
    @MainActor
    @Test(arguments: [true, false])
    func aRefusedHeldAnswerFailsItsCardAndSaysWhyOnce(eventArrives: Bool) async throws {
        let chat = AgentAnswerChat(statusReads: [.success(Self.held), .success(.refusedNewMembers)])
        let host = RuntimeEventHostDouble(account: chat.appState.accounts[0], toastState: chat.appState.toastState)
        chat.beforeNextRead = {
            guard eventArrives, chat.statusReads.count == 1 else { return }
            chat.appState.runtimeEvents.handle(.groupEvent(
                accountIdHex: chat.me, accountLabel: "acct-1", groupIdHex: hex("bb"),
                event: .queuedIntentRefused(
                    intentIdHex: hex("77"), intentKind: "app_message", reason: "app_message_new_members",
                    artifact: nil, sizeClass: nil)), generation: 1, host: host)
            #expect(chat.appState.activeToast?.title == GroupChangeNotice.secretAnswerNotSent.title)
            chat.appState.dismissToast()
        }
        defer { chat.beforeNextRead = {} }
        await chat.answer(question(hex("12"), from: chat.agent), containsSecret: true)
        try await eventually { chat.pending(question: hex("12"))?.sendFailed == true }
        #expect(chat.appState.activeToast?.title == (eventArrives ? nil : GroupChangeNotice.secretAnswerNotSent.title))
        #expect(chat.sent.count == 1)
    }

    @MainActor
    @Test(arguments: [.queued(messageIdHex: hex("99")), held])
    func aSecretAnswerRefusedAfterLeavingTheChatStillSaysSo(firstStatus: LocalSendStatusFfi) async throws {
        let chat = AgentAnswerChat(statusReads: [.success(firstStatus), .success(.refusedNewMembers)])
        let left = TestLatch()
        chat.beforeNextRead = { try? await left.wait() }
        await chat.answer(question(hex("12"), from: chat.agent), containsSecret: true)
        weak var closed = chat.agents
        chat.agents = nil
        try await eventually { closed == nil }

        left.signal()
        try await eventually { chat.appState.activeToast?.title == GroupChangeNotice.secretAnswerNotSent.title }
    }

    /// How long MDK held it while the chat was open doesn't count.
    @MainActor
    @Test func anAnswerHeldForLongIsStillFollowedOnceItsChatCloses() async {
        var reads = 0
        let calls = AgentRequestCalls(
            sendCustomEvent: { _, _, _, _, token in LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("99")) },
            localSendStatus: { _, _, _, _ in
                reads += 1
                return reads < 110 ? Self.held : .refusedNewMembers
            },
            sleep: { _ in }
        )
        let outcome = await calls.finalStatus(
            AppState.test(), accountRef: "acct-1", groupIdHex: hex("bb"), clientToken: "t", isPending: { reads < 100 })
        #expect(outcome == .refusedNewMembers)
    }

    /// Asking MDK stops once it has decided, or can't say. Nothing says that an
    /// answer it held has gone out, so that has to end by itself.
    @MainActor
    @Test func followingAnAnswerEndsWithoutADecisionWhenMDKCannotSay() async {
        for (read, asksAgain) in [
            (.success(nil), false), (.failure(MarmotKitError.UnknownAccount(accountRef: "acct-1")), false),
            (.success(Self.held), true),
        ] as [(Result<LocalSendStatusFfi?, any Error>, Bool)] {
            var reads = 0
            let calls = AgentRequestCalls(
                sendCustomEvent: { _, _, _, _, token in LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("99")) },
                localSendStatus: { _, _, _, _ in
                    reads += 1
                    return try read.get()
                },
                sleep: { _ in }
            )
            let outcome = await calls.finalStatus(
                AppState.test(), accountRef: "acct-1", groupIdHex: hex("bb"), clientToken: "t", isPending: { !asksAgain })
            #expect(outcome == (try? read.get()))
            #expect(asksAgain ? reads > 1 : reads == 1)
        }
    }

    /// The limit is what keeps a secret from someone who just joined, so this
    /// runs the app's own send and its wait for the outcome against MDK.
    @MainActor
    @Test(.marmotRuntimeConcurrencyLimit)
    func mdkRefusesAnAnswerLimitedToOthersThanTheMembers() async throws {
        try await withTestClient { client in
            try await client.startRuntime()
            let relays = ["wss://relay.invalid.test"]
            let me = try await client.marmot.createIdentityWithProfile(defaultRelays: relays, bootstrapRelays: relays).account
            let group = try await client.createGroupWithOptionsDetailed(
                accountRef: me.label, name: "Agent", memberRefs: [],
                options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
            ).requireCreated()
            let appState = AppState.test(client: client)
            // The group holds only this account. Each answers another question,
            // since MDK takes an identical event only once.
            let cases: [(question: String, limit: [String]?, isRefused: Bool)] = [
                (hex("12"), [hex("aa")], true), (hex("13"), [me.accountIdHex], false), (hex("14"), nil, false),
            ]
            for (question, limit, isRefused) in cases {
                var payload = AgentRequestBuilder.questionAnswers(
                    agentPubkeyHex: hex("aa"), targetEventIdHex: question, answers: [], containsSecret: true)
                payload.onlyToMembers = limit
                let calls = AgentRequestCalls.live
                let sent = try await calls.sendCustomEvent(
                    appState, me.label, group.groupIdHex, payload, UUID().uuidString)
                let outcome = await calls.finalStatus(
                    appState, accountRef: me.label, groupIdHex: group.groupIdHex, clientToken: sent.clientToken,
                    isPending: { isRefused })
                let wasSent = if case .completed(let summary) = outcome { summary.acceptDisposition != .acceptedPending } else { false }
                #expect(outcome == .refusedNewMembers ? isRefused : wasSent && !isRefused,
                        "limited to \(limit?.count ?? 0) accounts")
            }
        }
    }

    /// A send can fail with its outcome unclear. MDK is asked what became of it
    /// right away, and again when the user retries. A rejected answer goes out
    /// again, but not one refused for a new member.
    @MainActor
    @Test(arguments: [true, false])
    func anUnclearSecretAnswerIsNotResentOnceRefused(refusedAtOnce: Bool) async {
        let chat = AgentAnswerChat(statusReads: refusedAtOnce ? [.success(.refusedNewMembers)] : [])
        chat.sendError = CancellationError()
        await chat.answer(question(hex("12"), from: chat.agent), containsSecret: true)
        if !refusedAtOnce {
            #expect(chat.pending(question: hex("12"))?.statusUnknown == true)
            chat.sendError = nil
            chat.statusReads = [.success(.refusedNewMembers)]
            await chat.agents?.recheckRequestStatus(
                forKey: AgentInteractionStore.itemKey(targetEventIdHex: hex("12")))
        }
        #expect(chat.pending(question: hex("12"))?.sendFailed == true)
        #expect(chat.pending(question: hex("12"))?.statusUnknown == false)
        #expect(chat.appState.activeToast?.title == GroupChangeNotice.secretAnswerNotSent.title)
        #expect(chat.sent.count == 1)
    }

    @MainActor
    @Test func deletingStructuredAgentItemsMasksProjectionsAndExcludesWaitingSummaries() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Agent Chat", id: hex("bb")))
        let agent = hex("aa")
        let sessionId = hex("41")
        let turnId = hex("42")
        let mainApprovalId = hex("43")
        let taskId = hex("44")
        let childApprovalId = hex("45")
        let secretCmd = "cat /etc/secret-token"
        let threadRef = TimelineThreadRefFfi(rootMessageIdHex: taskId, parentMessageIdHex: taskId)

        let sessionRecord = timelineRecord(
            messageIdHex: sessionId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 1,
            agentItem: makeAgentItem(itemId: "s1", itemType: "session", state: .running, title: "Session", fieldsJson: #"{"type":"session","body":{}}"#)
        )
        let turnRecord = timelineRecord(
            messageIdHex: turnId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 2,
            agentItem: makeAgentItem(itemId: "t1", itemType: "turn", state: .running, title: "Working", fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#)
        )
        let mainApprovalRecord = timelineRecord(
            messageIdHex: mainApprovalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: secretCmd,
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 3,
            agentItem: makeAgentItem(
                itemId: "a-main",
                itemType: "approval",
                state: .waiting,
                title: "Allow?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow","effect":"allow"}]}}"#
            )
        )
        let taskRecord = timelineRecord(
            messageIdHex: taskId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Investigate",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 4,
            agentItem: makeAgentItem(
                itemId: "task:sub1",
                itemType: "task",
                state: .running,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Investigate"}}"#
            )
        )
        let childApprovalRecord = timelineRecord(
            messageIdHex: childApprovalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: secretCmd,
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["subagent", "task:sub1"])],
            timelineAt: 5,
            thread: threadRef,
            agentItem: makeAgentItem(
                itemId: "a-sub",
                itemType: "approval",
                state: .waiting,
                title: "Allow subagent command?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow","effect":"allow"}]}}"#,
                alerts: true
            )
        )

        viewModel.show(TimelinePageFfi(
            messages: [sessionRecord, turnRecord, mainApprovalRecord, taskRecord, childApprovalRecord],
            hasMoreBefore: false,
            hasMoreAfter: false
        ))
        #expect(viewModel.agents.item(forMessageId: mainApprovalId) != nil)
        #expect(viewModel.agents.item(forMessageId: childApprovalId) != nil)
        #expect(viewModel.agents.participants.compactMap(\.runningTurn).map(\.messageIdHex) == [turnId])
        #expect(viewModel.agents.latestSessions.map(\.messageIdHex) == [sessionId])
        #expect(viewModel.agents.waitingInteractions.compactMap { $0.parentSubagentTask != nil ? $0.item.messageIdHex : nil } == [childApprovalId])

        // Optimistic delete immediately masks the structured card and removes it from waiting summaries.
        viewModel.timelineStore.applyOptimisticDelete(childApprovalId)
        #expect(viewModel.isDeleted(childApprovalId))
        #expect(viewModel.agents.item(forMessageId: childApprovalId) == nil)
        #expect(viewModel.agents.waitingInteractions.filter { $0.parentSubagentTask != nil }.isEmpty)
        #expect(viewModel.agents.subagentThread(forTaskMessageId: taskId)?.waitingInteractions.isEmpty == true)

        // Rolling back optimistic delete restores projection and waiting summary.
        viewModel.timelineStore.rollbackOptimisticDelete(childApprovalId)
        #expect(!viewModel.isDeleted(childApprovalId))
        #expect(viewModel.agents.item(forMessageId: childApprovalId) != nil)
        #expect(viewModel.agents.waitingInteractions.compactMap { $0.parentSubagentTask != nil ? $0.item.messageIdHex : nil } == [childApprovalId])

        // Projected deletion masks main-chat and subagent structured items and drops them from summaries.
        var deletedSession = sessionRecord
        deletedSession.deleted = true
        deletedSession.deletionSource = .admin
        var deletedTurn = turnRecord
        deletedTurn.deleted = true
        deletedTurn.deletionSource = .admin
        var deletedMainApproval = mainApprovalRecord
        deletedMainApproval.deleted = true
        deletedMainApproval.deletionSource = .admin
        var deletedChildApproval = childApprovalRecord
        deletedChildApproval.deleted = true
        deletedChildApproval.deletionSource = .admin

        viewModel.show(TimelinePageFfi(
            messages: [deletedSession, deletedTurn, deletedMainApproval, taskRecord, deletedChildApproval],
            hasMoreBefore: false,
            hasMoreAfter: false
        ))
        #expect(viewModel.isDeleted(mainApprovalId))
        #expect(viewModel.agents.item(forMessageId: mainApprovalId) == nil)
        #expect(viewModel.agents.item(forMessageId: childApprovalId) == nil)
        #expect(viewModel.agents.participants.compactMap(\.runningTurn).isEmpty)
        #expect(viewModel.agents.latestSessions.isEmpty)
        #expect(viewModel.agents.waitingInteractions.isEmpty)

        // Inside the subagent thread, the deleted structured item falls through to deletion presentation.
        let childItem = try #require(viewModel.agents.subagentThreadItems(forTaskMessageId: taskId).first)
        guard case .message(let childRecord, _) = childItem.kind else {
            Issue.record("Expected message item")
            return
        }
        let display = AgentSubagentReplyPresentation.display(
            record: childRecord,
            isDeleted: viewModel.isDeleted(childRecord.messageIdHex),
            deletionSource: viewModel.deletionSource(for: childRecord.messageIdHex),
            myAccountId: viewModel.myAccountId
        )
        #expect(display.isDeleted)
        #expect(!display.text.contains(secretCmd))
    }

    @MainActor
    @Test func ambiguousAgentRequestDoesNotSendDifferentChoiceWhenStatusRecheckIsEmpty() async throws {
        let store = AgentInteractionStore()
        let agent = hex("aa")
        let me = hex("22")
        let approvalId = hex("10")
        let key = AgentInteractionStore.itemKey(targetEventIdHex: approvalId)
        let allowPayload = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: agent,
            targetEventIdHex: approvalId,
            choiceId: "c0",
            choiceLabel: "Allow once"
        )
        let denyPayload = AgentRequestBuilder.approvalChoice(
            agentPubkeyHex: agent,
            targetEventIdHex: approvalId,
            choiceId: "c1",
            choiceLabel: "Deny"
        )

        var sentTokens: [String] = []
        do {
            _ = try await store.submit(
                key: key,
                summary: "Allow once",
                senderAccountIdHex: me,
                payload: allowPayload,
                checkStatus: { _ in nil }
            ) { _, token in
                sentTokens.append(token)
                throw CancellationError()
            }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        #expect(sentTokens.count == 1)
        #expect(store.pendingRequest(forKey: key)?.statusUnknown == true)

        // Switching to a different choice while the prior admission is still `nil`
        // must neither reuse the old token for a different payload nor mint a second send.
        let result = try await store.submit(
            key: key,
            summary: "Deny",
            senderAccountIdHex: me,
            payload: denyPayload,
            checkStatus: { _ in nil }
        ) { _, token in
            sentTokens.append(token)
            return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("77"))
        }
        #expect(result == nil)
        #expect(sentTokens.count == 1)
        #expect(store.pendingRequest(forKey: key)?.statusUnknown == true)
    }

    @MainActor
    @Test(.marmotRuntimeConcurrencyLimit)
    func tailReadMarkAdvancesPastHiddenSubagentKind1111RepliesWithoutJumpingPastUnreadMainRows() async throws {
        try await withTestClient { client in
            let appState = AppState.test(
                client: client,
                notifications: AppNotifications.test(
                    deliveredNotificationDescriptorsProvider: { [] },
                    pendingNotificationRequestsRemover: { _ in },
                    deliveredNotificationIdentifiersRemover: { _ in }
                )
            )
            appState.activeAccountRef = "acct-1"

            let sleeper = ControlledSleeper()
            var markedIds: [String] = []
            let viewModel = ConversationViewModel(
                appState: appState,
                group: group(name: "Codex", id: hex("bb")),
                readMarkerSleep: { try await sleeper.sleep($0) },
                readMarkerMarkRead: { _, _, _, ids in
                    markedIds.append(contentsOf: ids)
                    return ids.map { TimelineReadMarkResult(messageIdHex: $0, row: nil, succeeded: true) }
                }
            )

            let agent = hex("aa")
            let blockedAuthor = hex("cc")
            let earlierMainId = hex("10")
            let taskId = hex("20")
            let unreadMainId = hex("25")
            let childReplyId = hex("30")
            let blockedReplyId = hex("40")
            let threadRef = TimelineThreadRefFfi(rootMessageIdHex: taskId, parentMessageIdHex: taskId)

            let earlierMain = timelineRecord(
                messageIdHex: earlierMainId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Starting work",
                kind: MessageSemantics.kindChat,
                timelineAt: 10
            )
            let taskRecord = timelineRecord(
                messageIdHex: taskId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Explore repo",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 20,
                agentItem: makeAgentItem(
                    itemId: "task:sub1",
                    itemType: "task",
                    state: .running,
                    title: "Subagent",
                    fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Explore repo"}}"#
                )
            )
            let unreadMain = timelineRecord(
                messageIdHex: unreadMainId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Unread main reply below the task card",
                kind: MessageSemantics.kindChat,
                timelineAt: 25
            )
            let childReply = timelineRecord(
                messageIdHex: childReplyId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Found the root cause.",
                kind: MessageSemantics.kindComment,
                tags: [
                    MessageTagFfi(values: ["E", taskId, "", agent]),
                    MessageTagFfi(values: ["K", "1201"]),
                    MessageTagFfi(values: ["P", agent]),
                    MessageTagFfi(values: ["e", taskId, "", agent]),
                    MessageTagFfi(values: ["k", "1201"]),
                ],
                timelineAt: 30,
                thread: threadRef
            )
            let blockedReply = timelineRecord(
                messageIdHex: blockedReplyId,
                groupIdHex: hex("bb"),
                sender: blockedAuthor,
                plaintext: "Blocked reply",
                kind: MessageSemantics.kindComment,
                tags: [
                    MessageTagFfi(values: ["E", taskId, "", agent]),
                    MessageTagFfi(values: ["K", "1201"]),
                    MessageTagFfi(values: ["P", agent]),
                    MessageTagFfi(values: ["e", taskId, "", agent]),
                    MessageTagFfi(values: ["k", "1201"]),
                ],
                timelineAt: 40,
                thread: threadRef
            )

            viewModel.applyBlockedAuthors([blockedAuthor])
            viewModel.show(TimelinePageFfi(
                messages: [earlierMain, taskRecord, unreadMain, childReply, blockedReply],
                hasMoreBefore: false,
                hasMoreAfter: false
            ))

            // Before scrolling past unread main rows, inspecting the subagent thread
            // does not advance the watermark past unseen main-chat messages.
            viewModel.markVisibleMessagesRead([ConversationViewModel.appMessageRecord(from: earlierMain)])
            let threadItems = viewModel.agents.subagentThreadItems(forTaskMessageId: taskId)
            #expect(threadItems.count == 1)
            try await eventually { sleeper.sleepingCount == 1 }
            sleeper.releaseAll()
            try await eventually { markedIds == [earlierMainId] && sleeper.sleepingCount == 0 }

            // Once the reader reaches the tail of the main chat, the watermark advances
            // past the hidden subagent reply (while excluding blocked authors).
            viewModel.markConversationReadThroughTail()
            try await eventually { sleeper.sleepingCount == 1 }
            sleeper.releaseAll()
            try await eventually { markedIds == [earlierMainId, childReplyId] && sleeper.sleepingCount == 0 }
        }
    }

    @MainActor
    @Test func subagentThreadDeletedKind1111ReplyHidesPlaintextInRowPresentation() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Codex", id: hex("bb")))
        let agent = hex("aa")
        let taskId = hex("20")
        let childReplyId = hex("31")
        let secretBody = "sensitive subagent output"
        let threadRef = TimelineThreadRefFfi(rootMessageIdHex: taskId, parentMessageIdHex: taskId)

        let taskRecord = timelineRecord(
            messageIdHex: taskId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Audit logs",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 10,
            agentItem: makeAgentItem(
                itemId: "task:sub1",
                itemType: "task",
                state: .done,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Audit logs"}}"#
            )
        )
        let activeReply = timelineRecord(
            messageIdHex: childReplyId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: secretBody,
            kind: MessageSemantics.kindComment,
            tags: [
                MessageTagFfi(values: ["E", taskId, "", agent]),
                MessageTagFfi(values: ["K", "1201"]),
                MessageTagFfi(values: ["P", agent]),
                MessageTagFfi(values: ["e", taskId, "", agent]),
                MessageTagFfi(values: ["k", "1201"]),
                MessageTagFfi(values: ["phase", "commentary"]),
            ],
            timelineAt: 20,
            thread: threadRef
        )

        func resolvedDisplay() throws -> AgentSubagentReplyPresentation.Display {
            let item = try #require(viewModel.agents.subagentThreadItems(forTaskMessageId: taskId).first)
            guard case .message(let record, _) = item.kind else {
                throw NSError(domain: "AgentItemSupportTests", code: 1)
            }
            return AgentSubagentReplyPresentation.display(
                record: record,
                isDeleted: viewModel.isDeleted(record.messageIdHex),
                deletionSource: viewModel.deletionSource(for: record.messageIdHex),
                myAccountId: viewModel.myAccountId
            )
        }

        viewModel.show(TimelinePageFfi(messages: [taskRecord, activeReply], hasMoreBefore: false, hasMoreAfter: false))
        let activeDisplay = try resolvedDisplay()
        #expect(!activeDisplay.isDeleted)
        #expect(activeDisplay.isCommentary)
        #expect(activeDisplay.text == secretBody)

        var authorDeletedReply = activeReply
        authorDeletedReply.deleted = true
        authorDeletedReply.deletionSource = .author
        viewModel.show(TimelinePageFfi(messages: [taskRecord, authorDeletedReply], hasMoreBefore: false, hasMoreAfter: false))
        let authorDeletedDisplay = try resolvedDisplay()
        #expect(authorDeletedDisplay.isDeleted)
        #expect(!authorDeletedDisplay.isCommentary)
        #expect(!authorDeletedDisplay.text.isEmpty)
        #expect(!authorDeletedDisplay.text.contains(secretBody))

        var adminDeletedReply = activeReply
        adminDeletedReply.deleted = true
        adminDeletedReply.deletionSource = .admin
        viewModel.show(TimelinePageFfi(messages: [taskRecord, adminDeletedReply], hasMoreBefore: false, hasMoreAfter: false))
        let adminDeletedDisplay = try resolvedDisplay()
        #expect(adminDeletedDisplay.isDeleted)
        #expect(!adminDeletedDisplay.text.isEmpty)
        #expect(!adminDeletedDisplay.text.contains(secretBody))
        #expect(adminDeletedDisplay.text != authorDeletedDisplay.text)
    }

    @MainActor
    @Test func kind1202SenderAttributionExpandsPastInitial200BatchForOlderApprovals() async throws {
        let appState = AppState.test()
        let responder = hex("44")
        let agent = hex("aa")
        let olderRequestId = hex("95")
        let approvalId = hex("15")
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "acct-1", accountIdHex: hex("22"), localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "acct-1"

        let newerBatch: [AppMessageRecordFfi] = (0..<200).map { index in
            message(
                id: String(format: "%064x", index + 1),
                kind: MessageSemantics.kindAgentOperation,
                groupIdHex: hex("bb"),
                sender: hex("33"),
                plaintext: "Allow",
                recordedAt: UInt64(300 + index)
            )
        }
        let olderRecord = message(
            id: olderRequestId,
            kind: MessageSemantics.kindAgentOperation,
            groupIdHex: hex("bb"),
            sender: responder,
            plaintext: "Allow once",
            recordedAt: 50
        )
        var requestedLimits: [UInt32?] = []
        let chat = AgentChat(appState: appState, calls: AgentRequestCalls(
            sendCustomEvent: { _, _, _, _, token in
                LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("99"))
            },
            localSendStatus: { _, _, _, _ in nil },
            loadKind1202Messages: { _, _, _, limit in
                requestedLimits.append(limit)
                if let limit, limit <= 200 {
                    return newerBatch
                }
                return newerBatch + [olderRecord]
            }
        ))

        let settledApproval = timelineRecord(
            messageIdHex: approvalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Answered: Allow once",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 60,
            agentItem: makeAgentItem(
                version: 2,
                itemId: "approval:old",
                itemType: "approval",
                state: .done,
                title: "Allow this command?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow once","effect":"allow"}],"answer":{"choice":"c0"}}}"#,
                settles: [olderRequestId]
            )
        )
        chat.store.show([settledApproval])

        let projection = try #require(chat.agents.item(forMessageId: approvalId))
        try await eventually {
            chat.agents.interactions.settledByAccountId(for: projection) == responder
        }
        #expect(requestedLimits == [200, 2_000])
    }

    @MainActor
    @Test func kind9SettlesTagSettlesPendingAgentRequestWithoutKind1201InWindow() async throws {
        let appState = AppState.test()
        let me = hex("22")
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "acct-1", accountIdHex: me, localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "acct-1"

        let agent = hex("aa")
        let reqId = hex("91")
        let key = AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)
        let chat = AgentChat(appState: appState, calls: AgentRequestCalls(
            sendCustomEvent: { _, _, _, _, token in
                LocalSendAcceptanceFfi(clientToken: token, messageIdHex: reqId)
            },
            localSendStatus: { _, _, _, _ in nil }
        ))

        await chat.agents.sendNewSession(agentPubkeyHex: agent)
        #expect(chat.agents.interactions.isPending(key: key))

        // A timeline window containing zero kind-1201 items still settles via kind-9 `settles` tag.
        let reply = timelineRecord(
            messageIdHex: hex("92"),
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Started a fresh session.",
            kind: MessageSemantics.kindChat,
            tags: [MessageTagFfi(values: ["settles", reqId])],
            timelineAt: 50
        )
        chat.store.show([reply])
        #expect(!chat.agents.interactions.isPending(key: key))
    }

    @MainActor
    @Test func blockingAnAgentRemovesItsTurnsSessionsAndWaitingSubagentControls() {
        let chat = AgentChat()
        let agent = hex("aa")
        let sessionId = hex("31")
        let turnId = hex("32")
        let taskId = hex("33")
        let approvalId = hex("34")

        let sessionRecord = timelineRecord(
            messageIdHex: sessionId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 1,
            agentItem: makeAgentItem(itemId: "s1", itemType: "session", state: .running, title: "Session", fieldsJson: #"{"type":"session","body":{}}"#)
        )
        let turnRecord = timelineRecord(
            messageIdHex: turnId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 2,
            agentItem: makeAgentItem(itemId: "t1", itemType: "turn", state: .running, title: "Working", fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#)
        )
        let taskRecord = timelineRecord(
            messageIdHex: taskId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 3,
            agentItem: makeAgentItem(itemId: "sub1", itemType: "task", state: .running, title: "Explore", fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Explore"}}"#)
        )
        let approvalRecord = timelineRecord(
            messageIdHex: approvalId,
            sender: agent,
            plaintext: "git status",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["subagent", "sub1"])],
            timelineAt: 4,
            agentItem: makeAgentItem(itemId: "a1", itemType: "approval", state: .waiting, title: "Allow?", fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"c0","label":"Allow","effect":"allow"}]}}"#)
        )

        chat.store.show([sessionRecord, turnRecord, taskRecord, approvalRecord])
        #expect(chat.agents.participants.compactMap(\.runningTurn).map(\.messageIdHex) == [turnId])
        #expect(chat.agents.latestSessions.map(\.messageIdHex) == [sessionId])
        #expect(chat.agents.waitingInteractions.compactMap(\.parentSubagentTask?.messageIdHex) == [taskId])

        chat.store.setBlockedAuthorIds([agent])
        #expect(chat.agents.participants.compactMap(\.runningTurn).isEmpty)
        #expect(chat.agents.latestSessions.isEmpty)
        #expect(chat.agents.waitingInteractions.isEmpty)
    }

    @MainActor
    @Test func latestAgentSessionsOrdersByRetainedSessionNotFirstAppearance() {
        let chat = AgentChat()
        let agentA = hex("aa")
        let agentB = hex("bb")
        let sA1 = timelineRecord(
            messageIdHex: hex("51"),
            groupIdHex: hex("bb"),
            sender: agentA,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 1,
            agentItem: makeAgentItem(itemId: "sa1", itemType: "session", state: .running, title: "A1", fieldsJson: #"{"type":"session","body":{}}"#)
        )
        let sB2 = timelineRecord(
            messageIdHex: hex("52"),
            groupIdHex: hex("bb"),
            sender: agentB,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 2,
            agentItem: makeAgentItem(itemId: "sb2", itemType: "session", state: .running, title: "B2", fieldsJson: #"{"type":"session","body":{}}"#)
        )
        let sA3 = timelineRecord(
            messageIdHex: hex("53"),
            groupIdHex: hex("bb"),
            sender: agentA,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 3,
            agentItem: makeAgentItem(itemId: "sa3", itemType: "session", state: .running, title: "A3", fieldsJson: #"{"type":"session","body":{}}"#)
        )
        chat.store.show([sA1, sB2, sA3])
        #expect(chat.agents.latestSessions.map(\.messageIdHex) == [hex("52"), hex("53")])
    }

    // MARK: - v0.1.0-rc.1 Schema, Off-Window Hydration, Turn Grouping & Settled Notification Cleanup

    @Test func parsesV010Rc1SessionAndLivenessNoticeFields() throws {
        let owner = hex("11")
        let sessionJson = """
        {
          "type": "session",
          "body": {
            "harness_version": "0.171.0",
            "title": "Refactor parser",
            "label": "mac-studio",
            "owner": "\(owner)",
            "rights": {
              "prompt": "everyone",
              "approve": ["\(owner)"]
            },
            "capabilities": {
              "interrupt": false,
              "mid_turn": "fold",
              "files_in": "images"
            },
            "context": {
              "used": 45000,
              "size": 200000
            },
            "settings": [
              {"id": "model", "label": "Model", "value": "gpt-5", "options": ["gpt-5"]},
              {"id": "prompt", "label": "Who may prompt", "value": "everyone", "options": ["default", "owner", "everyone"], "approve": true},
              {"id": "approve", "label": "Who may approve", "value": "owner", "options": ["default", "owner", "everyone"], "approve": true}
            ]
          }
        }
        """
        guard case .session(let session) = AgentItemBody.parse(fieldsJson: sessionJson, expectedType: "session") else {
            Issue.record("Expected session body")
            return
        }
        #expect(session.title == "Refactor parser")
        #expect(session.label == "mac-studio")
        #expect(session.owner == owner)
        #expect(session.rights?.prompt == .everyone)
        #expect(session.rights?.approve == .members([owner]))
        #expect(session.rights?.prompt?.includes(accountIdHex: hex("99")) == true)
        #expect(session.rights?.approve?.includes(accountIdHex: owner) == true)
        #expect(session.rights?.approve?.includes(accountIdHex: hex("99")) == false)
        #expect(session.capabilities?.interrupt == false)
        #expect(session.capabilities?.midTurn == .fold)
        #expect(session.capabilities?.filesIn == .images)
        #expect(!session.canInterrupt)
        #expect(session.context?.used == 45_000)
        #expect(session.context?.size == 200_000)
        #expect(session.context?.percentage == 23)
        #expect(session.modelSummary == "gpt-5")
        #expect(session.permissionSettings.map(\.id) == ["prompt", "approve"])
        #expect(session.harnessSettings.map(\.id) == ["model"])

        // Zero-sized context must decode as absent (D-198 requires strictly positive size).
        let zeroContextJson = #"{"type":"session","body":{"harness_version":"1","context":{"used":0,"size":0}}}"#
        if case .session(let zeroSession) = AgentItemBody.parse(fieldsJson: zeroContextJson, expectedType: "session") {
            #expect(zeroSession.context == nil)
            #expect(zeroSession.canInterrupt)
        } else {
            Issue.record("Expected session with zero context")
        }

        // Liveness notice (D-199).
        let livenessJson = #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":1000,"heartbeat_secs":900}}}"#
        guard case .notice(let notice) = AgentItemBody.parse(fieldsJson: livenessJson, expectedType: "notice"),
              let liveness = notice.liveness else {
            Issue.record("Expected notice with liveness")
            return
        }
        #expect(notice.kind == "status")
        #expect(liveness.evaluatedState(nowUnixSeconds: 1_500) == .running(updatedAt: 1_000))
        #expect(liveness.evaluatedState(nowUnixSeconds: 2_020) == .running(updatedAt: 1_000))
        #expect(liveness.evaluatedState(nowUnixSeconds: 2_021) == .stale(updatedAt: 1_000))
        let stopped = AgentItemBody.NoticeLiveness(status: .stopped, updatedAt: 1_000, heartbeatSecs: 900)
        #expect(stopped.evaluatedState(nowUnixSeconds: 1_001) == .stopped(updatedAt: 1_000))
    }

    @Test func sessionSettingDecodesOwnerOnlyTrueFalseAndMissing() throws {
        let sessionJson = """
        {
          "type": "session",
          "body": {
            "harness_version": "0.2.0",
            "settings": [
              {"id": "answers", "label": "Answers in this group", "value": "mentions", "options": ["mentions", "all"], "owner_only": true},
              {"id": "model", "label": "Model", "value": "gpt-5", "options": ["gpt-5"], "owner_only": false},
              {"id": "mode", "label": "Mode", "value": "plan", "options": ["plan", "build"]},
              {"id": "prompt", "label": "Who may prompt", "value": "everyone", "options": ["default", "owner", "everyone"], "owner_only": true},
              {"id": "approve", "label": "Who may approve", "value": "owner", "options": ["default", "owner", "everyone"], "owner_only": "invalid"}
            ]
          }
        }
        """
        guard case .session(let session) = AgentItemBody.parse(fieldsJson: sessionJson, expectedType: "session") else {
            Issue.record("Expected session body")
            return
        }
        let byId = Dictionary(uniqueKeysWithValues: session.settings.map { ($0.id, $0) })
        #expect(byId["answers"]?.ownerOnly == true)
        #expect(byId["model"]?.ownerOnly == false)
        #expect(byId["mode"]?.ownerOnly == false)
        #expect(byId["prompt"]?.ownerOnly == true)
        #expect(byId["approve"]?.ownerOnly == false)
    }

    @Test func sessionSettingEditabilityRespectsOwnerOnlyAndStatedOwner() {
        let owner = hex("11")
        let otherMember = hex("22")

        let ownerOnlyHarness = AgentItemBody.SessionSetting(
            id: "answers",
            label: "Answers in this group",
            value: "mentions",
            options: ["mentions", "all"],
            ownerOnly: true
        )
        let ownerOnlyPermission = AgentItemBody.SessionSetting(
            id: "prompt",
            label: "Who may prompt",
            value: "owner",
            options: ["default", "owner", "everyone"],
            ownerOnly: true
        )
        let editableSetting = AgentItemBody.SessionSetting(
            id: "model",
            label: "Model",
            value: "gpt-5",
            options: ["gpt-5"],
            ownerOnly: false
        )

        // Owner can edit owner-only settings (case-insensitive pubkey comparison).
        #expect(ownerOnlyHarness.isEditable(ownerHex: owner, myAccountId: owner))
        #expect(ownerOnlyHarness.isEditable(ownerHex: owner.uppercased(), myAccountId: owner.lowercased()))
        #expect(ownerOnlyPermission.isEditable(ownerHex: owner, myAccountId: owner))

        // Another group member (or unknown active identity) cannot edit owner-only settings.
        #expect(!ownerOnlyHarness.isEditable(ownerHex: owner, myAccountId: otherMember))
        #expect(!ownerOnlyPermission.isEditable(ownerHex: owner, myAccountId: otherMember))
        #expect(!ownerOnlyHarness.isEditable(ownerHex: owner, myAccountId: nil))
        #expect(!ownerOnlyHarness.isEditable(ownerHex: owner, myAccountId: ""))

        // If the agent does not state an owner, keep current editable behaviour.
        #expect(ownerOnlyHarness.isEditable(ownerHex: nil, myAccountId: otherMember))
        #expect(ownerOnlyHarness.isEditable(ownerHex: "", myAccountId: otherMember))
        #expect(ownerOnlyHarness.isEditable(ownerHex: "   ", myAccountId: otherMember))
        #expect(ownerOnlyPermission.isEditable(ownerHex: nil, myAccountId: otherMember))

        // Settings without owner_only remain editable for everyone.
        #expect(editableSetting.isEditable(ownerHex: owner, myAccountId: owner))
        #expect(editableSetting.isEditable(ownerHex: owner, myAccountId: otherMember))
        #expect(editableSetting.isEditable(ownerHex: nil, myAccountId: otherMember))
    }

    @Test func repeatedSingleCardinalityTagsAreIgnoredOnKind9() {
        let singleCommentary = [MessageTagFfi(values: ["phase", "commentary"]), MessageTagFfi(values: ["turn", "t1"])]
        #expect(MessageSemantics.isAgentCommentary(tags: singleCommentary))
        #expect(MessageSemantics.agentTurnId(in: singleCommentary) == "t1")

        let repeated = [
            MessageTagFfi(values: ["phase", "commentary"]),
            MessageTagFfi(values: ["phase", "commentary"]),
            MessageTagFfi(values: ["turn", "t1"]),
            MessageTagFfi(values: ["turn", "t2"]),
            MessageTagFfi(values: ["subagent", "sub1"]),
            MessageTagFfi(values: ["subagent", "sub2"]),
        ]
        #expect(!MessageSemantics.isAgentCommentary(tags: repeated))
        #expect(MessageSemantics.agentTurnId(in: repeated) == nil)
        #expect(MessageSemantics.agentSubagentTaskId(in: repeated) == nil)
    }

    @Test func offWindowHydrationResolvesLongLivedSessionsPastHistoryCutoffAndSkipsDeleted() async throws {
        let agent = hex("aa")
        let groupId = hex("bb")
        let oldSessionId = hex("10")
        let deletedNewerSessionId = hex("11")
        let livenessEventId = hex("20")

        // Simulate a busy chat where the surviving session & liveness first events sit
        // well behind 2,500 intervening tool/turn first events (beyond any 2,000-row cap).
        var firstEvents: [AppMessageRecordFfi] = [
            appRecord(
                messageIdHex: oldSessionId,
                groupIdHex: groupId,
                sender: agent,
                plaintext: "Session started",
                kind: MessageSemantics.kindAgentActivity,
                tags: [
                    MessageTagFfi(values: ["seq", "1"]),
                    MessageTagFfi(values: ["fields", #"{"type":"session","body":{"harness_version":"1.0"}}"#]),
                ],
                recordedAt: 100,
                receivedAt: 100
            ),
            appRecord(
                messageIdHex: livenessEventId,
                groupIdHex: groupId,
                sender: agent,
                plaintext: "Running",
                kind: MessageSemantics.kindAgentActivity,
                tags: [
                    MessageTagFfi(values: ["seq", "2"]),
                    MessageTagFfi(values: ["fields", #"{"type":"notice","body":{"kind":"status"}}"#]),
                ],
                recordedAt: 105,
                receivedAt: 105
            ),
        ]
        for index in 0..<2_500 {
            let suffix = String(format: "%04x", index + 1)
            let id = String(repeating: "0", count: 60) + suffix
            firstEvents.append(appRecord(
                messageIdHex: id,
                groupIdHex: groupId,
                sender: agent,
                plaintext: "tool \(index)",
                kind: MessageSemantics.kindAgentActivity,
                tags: [
                    MessageTagFfi(values: ["seq", "1"]),
                    MessageTagFfi(values: ["fields", #"{"type":"tool","body":{"kind":"command"}}"#]),
                ],
                recordedAt: UInt64(200 + index),
                receivedAt: UInt64(200 + index)
            ))
        }
        // A newer session first event exists, but MDK has marked it deleted.
        firstEvents.append(appRecord(
            messageIdHex: deletedNewerSessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "Deleted session",
            kind: MessageSemantics.kindAgentActivity,
            tags: [
                MessageTagFfi(values: ["seq", "1"]),
                MessageTagFfi(values: ["fields", #"{"type":"session","body":{"harness_version":"1.0"}}"#]),
            ],
            recordedAt: 5_000,
            receivedAt: 5_000
        ))

        let foldedOldSession = timelineRecord(
            messageIdHex: oldSessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "Session updated",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 42,
                itemId: "sess-1",
                itemType: "session",
                state: .running,
                title: "Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","context":{"used":12000,"size":100000},"settings":[{"id":"model","label":"Model","value":"new"}]}}"#
            )
        )
        let sameSecondDecoy = timelineRecord(
            messageIdHex: hex("19"),
            groupIdHex: groupId,
            sender: agent,
            plaintext: "other",
            kind: MessageSemantics.kindChat,
            timelineAt: 100
        )
        var deletedNewerSession = timelineRecord(
            messageIdHex: deletedNewerSessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 5_000,
            agentItem: nil
        )
        deletedNewerSession.deleted = true
        let foldedLiveness = timelineRecord(
            messageIdHex: livenessEventId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "Running",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 105,
            agentItem: makeAgentItem(
                version: 99,
                itemId: "status-1",
                itemType: "notice",
                state: .done,
                title: "Agent status",
                fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":9999,"heartbeat_secs":900}}}"#
            )
        )

        var seenQueries: [TimelineMessageQueryFfi] = []
        let hydrated = try await AgentOffWindowHydration.hydrate(
            groupIdHex: groupId,
            fetchFirstEvents: { firstEvents },
            fetchTimelinePage: { query in
                seenQueries.append(query)
                if query.since == 5_000 {
                    return TimelinePageFfi(messages: [deletedNewerSession], hasMoreBefore: false, hasMoreAfter: false)
                }
                if query.since == 100 {
                    // Exercise same-second pagination: first page returns a decoy with `hasMoreBefore: true`.
                    if query.beforeMessageId == nil {
                        return TimelinePageFfi(messages: [sameSecondDecoy], hasMoreBefore: true, hasMoreAfter: false)
                    }
                    return TimelinePageFfi(messages: [foldedOldSession], hasMoreBefore: false, hasMoreAfter: false)
                }
                if query.since == 105 {
                    return TimelinePageFfi(messages: [foldedLiveness], hasMoreBefore: false, hasMoreAfter: false)
                }
                return TimelinePageFfi(messages: [], hasMoreBefore: false, hasMoreAfter: false)
            }
        )

        // All point-range queries use exclusive `until = since + 1` matching MDK's SQL contract.
        #expect(seenQueries.allSatisfy { query in
            guard let since = query.since, let until = query.until else { return false }
            return until == since + 1 && query.sender == agent
        })
        let hydratedSession = try #require(hydrated.first(where: { $0.messageIdHex == oldSessionId }))
        #expect(hydratedSession.agentItem?.version == 42)
        let hydratedLiveness = try #require(hydrated.first(where: { $0.messageIdHex == livenessEventId }))
        #expect(hydratedLiveness.agentItem?.version == 99)
        #expect(hydrated.contains(where: { $0.messageIdHex == deletedNewerSessionId }) == false)
    }

    @MainActor
    @Test func transcriptFilterHidesSessionsNonFailedTurnsAndLivenessWhileCarryingDayDividersForward() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Codex", id: hex("bb")))
        let agent = hex("aa")
        let joinSessionId = hex("09")
        let activeSessionId = hex("0a")
        let runningTurnId = hex("10")
        let doneTurnId = hex("11")
        let failedTurnId = hex("12")
        let reasoningId = hex("13")
        let toolId = hex("14")
        let commentaryId = hex("15")
        let approvalId = hex("16")
        let replyId = hex("17")
        let statusNoticeId = hex("18")

        // Day 1: hidden join session + active session + liveness notice + done turn; visible reasoning + tool + reply
        // Day 2: hidden running turn starts the new day, followed by visible approval + failed turn -> day 2 divider must carry forward to approval!
        let day1: UInt64 = 1_700_000_000
        let day2: UInt64 = day1 + 86_400

        let records: [TimelineMessageRecordFfi] = [
            timelineRecord(
                messageIdHex: joinSessionId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Joined",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1,
                agentItem: makeAgentItem(
                    itemId: "sess-join",
                    itemType: "session",
                    state: .done,
                    title: "Session",
                    fieldsJson: #"{"type":"session","body":{"harness_version":"1.0"}}"#
                )
            ),
            timelineRecord(
                messageIdHex: activeSessionId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Running",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1 + 1,
                agentItem: makeAgentItem(
                    itemId: "sess-active",
                    itemType: "session",
                    state: .running,
                    title: "Session",
                    fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"claude-sonnet-5-5"}]}}"#
                )
            ),
            timelineRecord(
                messageIdHex: statusNoticeId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Running",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1 + 2,
                agentItem: makeAgentItem(
                    itemId: "status",
                    itemType: "notice",
                    state: .done,
                    title: "Agent status",
                    fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":1,"heartbeat_secs":900}}}"#
                )
            ),
            timelineRecord(
                messageIdHex: doneTurnId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1 + 3,
                agentItem: makeAgentItem(
                    itemId: "turn-1",
                    itemType: "turn",
                    state: .done,
                    title: "Finished",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user","duration_ms":4200}}"#
                )
            ),
            timelineRecord(
                messageIdHex: reasoningId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Let me inspect the parser...",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1 + 4,
                agentItem: makeAgentItem(
                    itemId: "reason-1",
                    itemType: "reasoning",
                    state: .done,
                    title: "Thinking",
                    fieldsJson: #"{"type":"reasoning","body":{}}"#
                )
            ),
            timelineRecord(
                messageIdHex: toolId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "swift test",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day1 + 5,
                agentItem: makeAgentItem(
                    itemId: "tool-1",
                    itemType: "tool",
                    state: .done,
                    title: "Ran a command",
                    fieldsJson: #"{"type":"tool","body":{"kind":"command","name":"shell","command":"swift test","exit_code":0}}"#
                )
            ),
            timelineRecord(
                messageIdHex: commentaryId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Checking test results...",
                kind: MessageSemantics.kindChat,
                tags: [MessageTagFfi(values: ["turn", "t1"]), MessageTagFfi(values: ["phase", "commentary"])],
                timelineAt: day1 + 6
            ),
            timelineRecord(
                messageIdHex: replyId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "All tests pass.",
                kind: MessageSemantics.kindChat,
                tags: [MessageTagFfi(values: ["turn", "t1"])],
                timelineAt: day1 + 7
            ),
            // Day 2 starts with a hidden running turn, followed by a visible approval and a visible failed turn.
            timelineRecord(
                messageIdHex: runningTurnId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day2,
                agentItem: makeAgentItem(
                    itemId: "turn-2",
                    itemType: "turn",
                    state: .running,
                    title: "Working",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
                )
            ),
            timelineRecord(
                messageIdHex: approvalId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "git push",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day2 + 1,
                agentItem: makeAgentItem(
                    itemId: "appr-1",
                    itemType: "approval",
                    state: .waiting,
                    title: "Allow this command?",
                    fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"allow","label":"Allow","effect":"allow"}]}}"#
                )
            ),
            timelineRecord(
                messageIdHex: failedTurnId,
                groupIdHex: hex("bb"),
                sender: agent,
                plaintext: "Provider rate limited",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: day2 + 2,
                agentItem: makeAgentItem(
                    itemId: "turn-3",
                    itemType: "turn",
                    state: .failed,
                    title: "Turn failed",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
                )
            ),
        ]

        viewModel.show(TimelinePageFfi(messages: records, hasMoreBefore: false, hasMoreAfter: false))

        // Sessions (both done + running), liveness status, and non-failed turns are hidden;
        // reasoning, tool, commentary, reply, approval, and FAILED turn remain visible!
        let visibleMessageIds = viewModel.timeline.compactMap { item -> String? in
            if case .message(let record, _) = item.kind { return record.messageIdHex }
            return nil
        }
        #expect(visibleMessageIds == [reasoningId, toolId, commentaryId, replyId, approvalId, failedTurnId])

        // Day dividers must carry forward cleanly to the first visible item on Day 1 (reasoningId)
        // and the first visible item on Day 2 (approvalId) even though Day 1 and Day 2 both began
        // with hidden rows!
        let calendar = Calendar(identifier: .gregorian)
        let headings = viewModel.timelineDayHeadings(calendar: calendar)
        #expect(headings.orderedHeaderIDs == ["msg:\(reasoningId)", "msg:\(approvalId)"])
    }

    @MainActor
    @Test func settledWaitingAgentItemEmitsNotificationCleanupId() {
        let store = TimelineStore(appState: AppState.test(), groupIdHex: hex("bb"))
        let agent = hex("aa")
        let approvalId = hex("61")

        let waiting = timelineRecord(
            messageIdHex: approvalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "rm -rf /tmp/test",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 10,
            agentItem: makeAgentItem(
                version: 1,
                itemId: "a1",
                itemType: "approval",
                state: .waiting,
                title: "Allow?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"allow","label":"Allow","effect":"allow"}]}}"#,
                alerts: true
            )
        )
        store.applyConversationWindowPage(TimelinePageFfi(messages: [waiting], hasMoreBefore: false, hasMoreAfter: false))
        #expect(store.consumeSettledWaitingNotificationIds().isEmpty)

        let done = timelineRecord(
            messageIdHex: approvalId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Answered: Allow",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 10,
            agentItem: makeAgentItem(
                version: 2,
                itemId: "a1",
                itemType: "approval",
                state: .done,
                title: "Allow?",
                fieldsJson: #"{"type":"approval","body":{"choices":[{"id":"allow","label":"Allow","effect":"allow"}],"answer":{"choice":"allow"}}}"#
            )
        )
        store.applyConversationWindowPage(TimelinePageFfi(messages: [done], hasMoreBefore: false, hasMoreAfter: false))
        #expect(store.consumeSettledWaitingNotificationIds() == [approvalId])
        #expect(store.consumeSettledWaitingNotificationIds().isEmpty)
    }

    @Test func sessionTargetedControlsCarrySessionEventIdTag() {
        let agent = hex("aa")
        let sessionEventId = hex("42")
        let newSession = AgentRequestBuilder.newSession(agentPubkeyHex: agent, targetEventIdHex: sessionEventId)
        #expect(newSession.tags.contains(["e", sessionEventId]))
        #expect(newSession.targetAgentPubkeyHex == agent)

        let setPerm = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agent,
            settingId: "prompt",
            value: "everyone",
            label: "Who may prompt",
            targetEventIdHex: sessionEventId
        )
        #expect(setPerm.tags.contains(["e", sessionEventId]))

        let own = AgentRequestBuilder.ownAction(
            agentPubkeyHex: agent,
            actionId: "compact",
            label: "Compact",
            targetEventIdHex: sessionEventId
        )
        #expect(own.tags.contains(["e", sessionEventId]))
    }

    @MainActor
    @Test func capabilitiesGateInterruptAndComposerHints() {
        let chat = AgentChat()
        let agent = hex("aa")
        let sessionRecord = timelineRecord(
            messageIdHex: hex("71"),
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 10,
            agentItem: makeAgentItem(
                itemId: "sess-cap",
                itemType: "session",
                state: .running,
                title: "Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","capabilities":{"interrupt":false,"mid_turn":"restart","files_in":"images"}}}"#
            )
        )
        chat.store.show([sessionRecord])
        #expect(!chat.agents.canInterrupt(agent))
        #expect(chat.agents.canInterrupt(hex("dd"))) // unknown agent defaults true

        let caps = chat.agents.primaryParticipant?.session?.sessionBody?.capabilities
        #expect(AgentActivityBarPresentation.midTurnInlineHint(caps?.midTurn) == L10n.string("Sending a message restarts this turn"))
        #expect(AgentActivityBarPresentation.midTurnInlineHint(.queue) == L10n.string("Messages wait until this turn finishes"))
        #expect(AgentActivityBarPresentation.midTurnInlineHint(.fold) == L10n.string("Messages fold into this turn"))
        #expect(AgentActivityBarPresentation.midTurnInlineHint(.unknown) == nil)

        // Non-image attachment warning triggers when files_in == "images".
        let fileWarning = AgentActivityBarPresentation.attachmentWarning(
            filesIn: caps?.filesIn,
            hasAnyAttachment: true,
            hasNonImageAttachment: true
        )
        #expect(fileWarning != nil)

        // Image attachment is accepted when files_in == "images".
        let imageAllowed = AgentActivityBarPresentation.attachmentWarning(
            filesIn: caps?.filesIn,
            hasAnyAttachment: true,
            hasNonImageAttachment: false
        )
        #expect(imageAllowed == nil)
    }

    @Test func resilientRC1DecodingSurvivesUnknownAndMalformedSubfields() throws {
        // Unknown rights shape, malformed setting/command element, unknown mid_turn/files_in,
        // and unknown future keys must never degrade the entire session body to `.unknown`.
        let sessionJson = """
        {
          "type": "session",
          "body": {
            "harness_version": "0.1.0-rc.1",
            "title": "Workspace",
            "rights": {
              "prompt": {"future_rule": true},
              "approve": "everyone"
            },
            "capabilities": {
              "interrupt": true,
              "mid_turn": "teleport",
              "files_in": "holograms"
            },
            "settings": [
              {"id": "model", "label": "Model", "value": "gpt-5.4"},
              {"broken": 123}
            ],
            "commands": [
              {"name": "compact", "hint": "", "description": "Compact context"},
              42
            ]
          }
        }
        """
        guard case .session(let session) = AgentItemBody.parse(fieldsJson: sessionJson, expectedType: "session") else {
            Issue.record("Expected resilient session decode")
            return
        }
        #expect(session.title == "Workspace")
        #expect(session.rights?.prompt == .unknown)
        #expect(session.rights?.prompt?.includes(accountIdHex: hex("11")) == nil)
        #expect(session.rights?.approve == .everyone)
        #expect(session.capabilities?.midTurn == .unknown)
        #expect(session.capabilities?.filesIn == .unknown)
        #expect(session.settings.map(\.id) == ["model"])
        #expect(session.commands.map(\.name) == ["compact"])

        // Message body optional `parent`.
        let messageJson = #"{"type":"message","body":{"phase":"commentary","parent":"abc123"}}"#
        guard case .message(let msg) = AgentItemBody.parse(fieldsJson: messageJson, expectedType: "message") else {
            Issue.record("Expected message body")
            return
        }
        #expect(msg.phase == "commentary")
        #expect(msg.parent == "abc123")

        // Task body with optional duration & usage.
        let taskJson = #"{"type":"task","body":{"kind":"subagent","description":"Audit","duration_ms":3200,"usage":{"input_tokens":1200,"output_tokens":400}}}"#
        guard case .task(let task) = AgentItemBody.parse(fieldsJson: taskJson, expectedType: "task") else {
            Issue.record("Expected task body")
            return
        }
        #expect(task.durationMs == 3_200)
        #expect(task.usage?.inputTokens == 1_200)
        #expect(task.usage?.outputTokens == 400)
    }

    @MainActor
    @Test func settlesIsSenderScopedAndSupportsKind9WordsSettles() async throws {
        let store = AgentInteractionStore()
        let agent = hex("aa")
        let imposter = hex("ee")
        let me = hex("11")
        let reqEventId = hex("99")

        let payload = AgentRequestBuilder.newSession(agentPubkeyHex: agent, targetEventIdHex: hex("50"))
        _ = try await store.submit(
            key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agent),
            summary: "New session",
            senderAccountIdHex: me,
            payload: payload
        ) { _, token in
            LocalSendAcceptanceFfi(clientToken: token, messageIdHex: reqEventId)
        }
        #expect(store.isPending(key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)))

        // Forged settles from another member MUST NOT clear the pending request.
        store.reconcile(settledEvents: [
            AgentSettledEventKey(agentPubkeyHex: imposter, requestEventIdHex: reqEventId)
        ])
        #expect(store.isPending(key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)))

        // Kind-9 word carrying a valid `settles` tag from the target agent settles it.
        let timelineStore = TimelineStore(appState: AppState.test(), groupIdHex: hex("bb"))
        let wordsRecord = timelineRecord(
            messageIdHex: hex("9a"),
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Started a new session.",
            kind: MessageSemantics.kindChat,
            tags: [MessageTagFfi(values: ["settles", reqEventId])],
            timelineAt: 50
        )
        timelineStore.applyConversationWindowPage(TimelinePageFfi(messages: [wordsRecord], hasMoreBefore: false, hasMoreAfter: false))
        store.reconcile(settledEvents: timelineStore.settledAgentEvents)
        #expect(!store.isPending(key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)))
    }

    @MainActor
    @Test func multiAgentParticipantProjectionClearsStaleRunningTurnAndRetainsEarlierSessionControls() throws {
        let agentA = hex("aa")
        let agentB = hex("bb")
        let groupId = hex("cc")
        let oldSessionA = hex("01")
        let newSessionA = hex("02")
        let unclosedTurnA = hex("03")
        let finishedTurnA = hex("04")
        let runningTurnB = hex("05")

        let records: [TimelineMessageRecordFfi] = [
            timelineRecord(
                messageIdHex: oldSessionA,
                groupIdHex: groupId,
                sender: agentA,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 10,
                agentItem: makeAgentItem(
                    itemId: "sess-a1",
                    itemType: "session",
                    state: .done,
                    title: "Old Session A",
                    fieldsJson: #"{"type":"session","body":{"harness_version":"1.0"}}"#
                )
            ),
            timelineRecord(
                messageIdHex: newSessionA,
                groupIdHex: groupId,
                sender: agentA,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 20,
                agentItem: makeAgentItem(
                    itemId: "sess-a2",
                    itemType: "session",
                    state: .running,
                    title: "Session A",
                    fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"codex-5"}]}}"#
                )
            ),
            // Earlier running turn never got a `.done` edit, then a newer finished turn arrived.
            timelineRecord(
                messageIdHex: unclosedTurnA,
                groupIdHex: groupId,
                sender: agentA,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 30,
                agentItem: makeAgentItem(
                    itemId: "turn-a1",
                    itemType: "turn",
                    state: .running,
                    title: "Old Turn",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
                )
            ),
            timelineRecord(
                messageIdHex: finishedTurnA,
                groupIdHex: groupId,
                sender: agentA,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 40,
                agentItem: makeAgentItem(
                    itemId: "turn-a2",
                    itemType: "turn",
                    state: .done,
                    title: "Newer Turn",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
                )
            ),
            // Agent B has no session capabilities yet (`canInterrupt` must default true) and an active running turn.
            timelineRecord(
                messageIdHex: runningTurnB,
                groupIdHex: groupId,
                sender: agentB,
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                timelineAt: 50,
                agentItem: makeAgentItem(
                    itemId: "turn-b1",
                    itemType: "turn",
                    state: .running,
                    title: "Thinking",
                    fieldsJson: #"{"type":"turn","body":{"started_by":"user"}}"#
                )
            ),
        ]

        let store = TimelineStore(appState: AppState.test(), groupIdHex: groupId)
        store.applyConversationWindowPage(TimelinePageFfi(messages: records, hasMoreBefore: false, hasMoreAfter: false))

        let pendingEarlierSessionControl = AgentInteractionStore.PendingRequest(
            key: AgentInteractionStore.setSettingKey(agentPubkeyHex: agentA, settingId: "model"),
            clientToken: "tok-1",
            payload: AgentRequestBuilder.setSetting(
                agentPubkeyHex: agentA,
                settingId: "model",
                value: "gpt-5.4",
                targetEventIdHex: oldSessionA
            ),
            summary: "Model: gpt-5.4",
            senderAccountIdHex: hex("11"),
            requestEventIdHex: hex("f1")
        )
        let pendingUntargetedControl = AgentInteractionStore.PendingRequest(
            key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agentA),
            clientToken: "tok-2",
            payload: AgentRequestBuilder.newSession(agentPubkeyHex: agentA, targetEventIdHex: nil),
            summary: "New session",
            senderAccountIdHex: hex("11"),
            requestEventIdHex: hex("f2")
        )
        let pendingInterruptB = AgentInteractionStore.PendingRequest(
            key: AgentInteractionStore.stopKey(agentPubkeyHex: agentB, targetEventIdHex: runningTurnB),
            clientToken: "tok-3",
            payload: AgentRequestBuilder.interrupt(agentPubkeyHex: agentB, targetEventIdHex: runningTurnB),
            summary: "Stop",
            senderAccountIdHex: hex("11"),
            requestEventIdHex: hex("f3")
        )

        let participants = store.agentChatParticipants(
            pendingRequests: [pendingEarlierSessionControl, pendingUntargetedControl, pendingInterruptB],
            isTwoPersonChat: false
        )
        #expect(participants.count == 2)

        let partA = try #require(participants.first(where: { $0.agentAccountIdHex == agentA }))
        #expect(partA.session?.messageIdHex == newSessionA)
        #expect(partA.runningTurn == nil) // cleared by newer finished turn!
        #expect(partA.sessionRequests.count == 2) // earlier-session + untargeted both preserved
        #expect(partA.canInterrupt)

        let partB = try #require(participants.first(where: { $0.agentAccountIdHex == agentB }))
        #expect(partB.runningTurn?.messageIdHex == runningTurnB)
        #expect(partB.canInterrupt) // defaults true when capabilities absent
        #expect(partB.isStopPending)
    }

    @Test func autoExpandTrackerHandlesUnreadLiveTiesClockSkewPendingPromptsAndRevisitFolding() {
        let me = hex("11")
        let agent = hex("aa")
        let human = hex("22")

        func row(
            _ id: String,
            sender: String,
            direction: String = "received",
            kind: UInt64 = MessageSemantics.kindChat,
            at: UInt64,
            hasAgentItem: Bool = false,
            tags: [MessageTagFfi] = []
        ) -> AgentAutoExpandTracker.WindowRow {
            AgentAutoExpandTracker.WindowRow(
                messageIdHex: id,
                sender: sender,
                direction: direction,
                kind: kind,
                timelineAt: at,
                hasAgentItem: hasAgentItem,
                tags: tags
            )
        }

        // 1. Opening a chat with unread messages auto-expands unread agent responses only
        //    (not older viewed agent responses, not non-agent human messages).
        var tracker = AgentAutoExpandTracker()
        let oldAgentMsg = hex("01")
        let humanUnreadMsg = hex("02")
        let agentTurn = hex("03")
        let agentUnreadMsg = hex("04")
        let initialRows = [
            row(oldAgentMsg, sender: agent, at: 100, tags: [MessageTagFfi(values: ["turn", "t0"])]),
            row(humanUnreadMsg, sender: human, at: 110),
            row(agentTurn, sender: agent, kind: MessageSemantics.kindAgentActivity, at: 111, hasAgentItem: true),
            row(agentUnreadMsg, sender: agent, at: 112),
        ]
        let initialExpanded = tracker.observe(
            rows: initialRows,
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 2,
                firstUnreadMessageIdHex: humanUnreadMsg,
                lastReadMessageIdHex: oldAgentMsg,
                lastReadTimelineAt: 100
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(initialExpanded == [agentUnreadMsg])

        // 2. Live arrival with same-second `timelineAt` tie and clock skew BEFORE reasoning/turn,
        //    plus local pending prompt replaced by durable prompt ID -> still auto-expands!
        let myDurablePrompt = hex("05")
        let liveReplySkewed = hex("06")
        let liveReasoningSameSec = hex("07")
        let liveRows = initialRows + [
            row(myDurablePrompt, sender: me, direction: "sent", at: 120),
            row(liveReplySkewed, sender: agent, at: 119), // clock skew earlier than prompt/reasoning!
            row(liveReasoningSameSec, sender: agent, kind: MessageSemantics.kindAgentActivity, at: 119, hasAgentItem: true),
        ]
        let liveExpanded = tracker.observe(
            rows: liveRows,
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 0,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: agentUnreadMsg,
                lastReadTimelineAt: 112
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(liveExpanded == [liveReplySkewed])

        // 3. `page(.older)` prepending older agent responses NEVER auto-expands.
        let olderAgentMsg = hex("00")
        let olderRows = [row(olderAgentMsg, sender: agent, at: 50)] + liveRows
        let olderExpanded = tracker.observe(
            rows: olderRows,
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 0,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: liveReplySkewed,
                lastReadTimelineAt: 119
            ),
            origin: .olderOrJump,
            myAccountId: me
        )
        #expect(olderExpanded.isEmpty)

        // Even if an older row were prepended in a non-flagged update, `index < firstSeenIndex` blocks it!
        let olderUnflaggedMsg = hex("0f")
        let unflaggedPrepended = tracker.observe(
            rows: [row(olderUnflaggedMsg, sender: agent, at: 40)] + olderRows,
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 0,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: liveReplySkewed,
                lastReadTimelineAt: 119
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(unflaggedPrepended.isEmpty)

        // 4. Reopening the chat after reading (`unreadCount == 0`) starts a fresh tracker
        //    so previously viewed long agent responses fold behind "Read more" again.
        var revisitTracker = AgentAutoExpandTracker()
        let revisitExpanded = revisitTracker.observe(
            rows: liveRows,
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 0,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: liveReplySkewed,
                lastReadTimelineAt: 119
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(revisitExpanded.isEmpty)

        // 5. Fallback unread resolution via `lastReadTimelineAt` (excluding `lastReadMessageIdHex`)
        //    and uninitialized non-manual-unread chats.
        var fallbackTimeTracker = AgentAutoExpandTracker()
        let fallbackTimeExpanded = fallbackTimeTracker.observe(
            rows: [
                row(oldAgentMsg, sender: agent, at: 100, tags: [MessageTagFfi(values: ["turn", "t0"])]),
                row(agentUnreadMsg, sender: agent, at: 100, tags: [MessageTagFfi(values: ["turn", "t1"])]),
            ],
            readState: .init(
                initialized: true,
                manuallyMarkedUnread: false,
                unreadCount: 1,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: oldAgentMsg,
                lastReadTimelineAt: 100
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(fallbackTimeExpanded == [agentUnreadMsg])

        var uninitTracker = AgentAutoExpandTracker()
        let uninitExpanded = uninitTracker.observe(
            rows: [row(agentUnreadMsg, sender: agent, at: 100, tags: [MessageTagFfi(values: ["turn", "t1"])])],
            readState: .init(
                initialized: false,
                manuallyMarkedUnread: false,
                unreadCount: 1,
                firstUnreadMessageIdHex: nil,
                lastReadMessageIdHex: nil,
                lastReadTimelineAt: nil
            ),
            origin: .liveOrNewer,
            myAccountId: me
        )
        #expect(uninitExpanded == [agentUnreadMsg])
    }

    @Test func slashCommandQueryActivationDeduplicationRankingAndReplacement() throws {
        // Activation rules: starts with `/`, caret inside leading token, closes once space typed.
        #expect(AgentSlashCommandQuery.active(in: "hello") == nil)
        #expect(AgentSlashCommandQuery.active(in: " /review") == nil)
        #expect(AgentSlashCommandQuery.active(in: "/review ", selectionUTF16: NSRange(location: 8, length: 0)) == nil)
        #expect(AgentSlashCommandQuery.active(in: "/review fix bug", selectionUTF16: NSRange(location: 15, length: 0)) == nil)

        let emptySession = try #require(AgentSlashCommandQuery.active(in: "/", selectionUTF16: NSRange(location: 1, length: 0)))
        #expect(emptySession.query == "")
        #expect(emptySession.tokenUTF16Length == 1)

        let editingLeadingToken = try #require(
            AgentSlashCommandQuery.active(in: "/rev fix bug", selectionUTF16: NSRange(location: 3, length: 0))
        )
        #expect(editingLeadingToken.query == "rev")
        #expect(editingLeadingToken.tokenUTF16Length == 4)

        // Single-agent: hides agent display name.
        let singleSource = [
            AgentSlashCommandQuery.SourceSession(
                agentAccountIdHex: hex("aa"),
                agentDisplayName: "Claude",
                commands: [
                    .init(name: "clear", description: "Reset conversation", hint: ""),
                    .init(name: "compact", description: "Compact context window", hint: "[focus]"),
                    .init(name: "review", description: "Review diff", hint: ""),
                    .init(name: "code-review", description: "Deep code review", hint: ""),
                    .init(name: "audit", description: "Runs a full review pass", hint: ""),
                ]
            )
        ]
        let ranked = AgentSlashCommandQuery.candidates(from: singleSource, matching: "review")
        // Ranking: exact ("review") -> substring ("code-review") -> description ("audit")
        #expect(ranked.map(\.name) == ["review", "code-review", "audit"])
        #expect(ranked.allSatisfy { $0.agentDisplayName == nil })

        let prefixRanked = AgentSlashCommandQuery.candidates(from: singleSource, matching: "co")
        // "compact" (prefix) & "code-review" (prefix) before "clear" (description contains "conversation")
        #expect(prefixRanked.map(\.name) == ["code-review", "compact", "clear"])

        // Multi-agent: shows agent name when 2+ agents advertise commands, keeps distinct
        // (agent, command) pairs instead of collapsing duplicate command names.
        let multiSource = singleSource + [
            AgentSlashCommandQuery.SourceSession(
                agentAccountIdHex: hex("bb"),
                agentDisplayName: "Codex",
                commands: [
                    .init(name: "compact", description: "Codex compact", hint: ""),
                    .init(name: "status", description: "Show status", hint: ""),
                ]
            )
        ]
        let multiAll = AgentSlashCommandQuery.candidates(from: multiSource, matching: "")
        let compactMatches = multiAll.filter { $0.name == "compact" }
        #expect(compactMatches.count == 2)
        #expect(Set(compactMatches.map(\.agentAccountIdHex)) == Set([hex("aa"), hex("bb")]))
        #expect(Set(compactMatches.compactMap(\.agentDisplayName)) == Set(["Claude", "Codex"]))
        #expect(multiAll.first(where: { $0.name == "status" })?.agentDisplayName == "Codex")
        #expect(multiAll.first(where: { $0.name == "review" })?.agentDisplayName == "Claude")

        // Leading agent mention activates slash query and filters strictly to that agent.
        let codexNpub = try #require(NostrProfileReference.npub(fromAccountIdHex: hex("bb")))
        let codexMention = ComposerMentionSelection(
            utf16Location: 0,
            utf16Length: "@Codex".utf16.count,
            displayName: "Codex",
            npub: codexNpub
        )
        let leadingMentionSession = try #require(AgentSlashCommandQuery.active(
            in: "@Codex /com",
            selectionUTF16: NSRange(location: 11, length: 0),
            selectedMentions: [codexMention]
        ))
        #expect(leadingMentionSession.query == "com")
        #expect(leadingMentionSession.tokenStartUTF16 == 7)
        #expect(leadingMentionSession.tokenUTF16Length == 4)
        #expect(leadingMentionSession.addressedAgentAccountIdHex == hex("bb"))
        let filteredForCodex = AgentSlashCommandQuery.candidates(
            from: multiSource,
            matching: leadingMentionSession.query,
            addressedAgentAccountIdHex: leadingMentionSession.addressedAgentAccountIdHex
        )
        #expect(filteredForCodex.count == 1)
        #expect(filteredForCodex.first?.agentAccountIdHex == hex("bb"))
        #expect(filteredForCodex.first?.name == "compact")

        // Replacing a command after an existing leading mention preserves the mention.
        let replacedAfterMention = AgentSlashCommandQuery.replacing(
            session: leadingMentionSession,
            in: "@Codex /com",
            with: "compact",
            explicitAgentDisplayName: "Codex"
        )
        #expect(replacedAfterMention.text == "@Codex /compact ")
        #expect(replacedAfterMention.caretUTF16Location == 16)
        #expect(replacedAfterMention.insertedLeadingMentionDisplayName == nil)

        // Replacement inserts `/<name> ` directly when no explicit mention is required.
        let replacedEmpty = AgentSlashCommandQuery.replacing(session: emptySession, in: "/", with: "compact")
        #expect(replacedEmpty.text == "/compact ")
        #expect(replacedEmpty.caretUTF16Location == 9)
        #expect(replacedEmpty.insertedLeadingMentionDisplayName == nil)

        // Replacement prepends `@<agent> ` when explicit addressing is requested.
        let replacedExplicit = AgentSlashCommandQuery.replacing(
            session: editingLeadingToken,
            in: "/rev fix bug",
            with: "review",
            explicitAgentDisplayName: "Claude"
        )
        #expect(replacedExplicit.text == "@Claude /review fix bug")
        #expect(replacedExplicit.caretUTF16Location == 16)
        #expect(replacedExplicit.insertedLeadingMentionDisplayName == "Claude")

        let replacedWithArgs = AgentSlashCommandQuery.replacing(session: editingLeadingToken, in: "/rev fix bug", with: "review")
        #expect(replacedWithArgs.text == "/review fix bug")
        #expect(replacedWithArgs.caretUTF16Location == 8)
    }

    @MainActor
    @Test func multiAgentSlashCommandsAddressSelectedAgentAndStayScopedAcrossChats() throws {
        let appState = AppState.test()
        appState.activeAccountRef = "me"
        let claudeHex = hex("aa")
        let codexHex = hex("bb")
        let claudeNpub = try #require(NostrProfileReference.npub(fromAccountIdHex: claudeHex))
        let codexNpub = try #require(NostrProfileReference.npub(fromAccountIdHex: codexHex))

        let sharedGroup = group(name: "Shared Agents", id: hex("cc"))
        let viewModel = ConversationViewModel(appState: appState, group: sharedGroup)
        let claudeSession = timelineRecord(
            messageIdHex: hex("11"),
            groupIdHex: sharedGroup.groupIdHex,
            sender: claudeHex,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "session",
                state: .running,
                title: "Claude",
                fieldsJson: #"{"type":"session","body":{"agent":"Claude","commands":[{"name":"review","description":"Claude review","hint":""}]}}"#
            )
        )
        let codexSession = timelineRecord(
            messageIdHex: hex("22"),
            groupIdHex: sharedGroup.groupIdHex,
            sender: codexHex,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 101,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "session",
                state: .running,
                title: "Codex",
                fieldsJson: #"{"type":"session","body":{"agent":"Codex","commands":[{"name":"review","description":"Codex review","hint":""}]}}"#
            )
        )
        viewModel.show(
            TimelinePageFfi(messages: [claudeSession, codexSession], hasMoreBefore: false, hasMoreAfter: false),
            names: [claudeHex: "Claude", codexHex: "Codex"]
        )

        // Typing `/rev` offers both agents' `/review` commands with distinct IDs and badges.
        let candidates = viewModel.agentCommands.candidates(
            for: "/rev",
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        #expect(candidates.count == 2)
        let claudeCandidate = try #require(candidates.first { $0.agentAccountIdHex.lowercased() == claudeHex })
        let codexCandidate = try #require(candidates.first { $0.agentAccountIdHex.lowercased() == codexHex })
        #expect(claudeCandidate.id != codexCandidate.id)
        #expect(claudeCandidate.agentDisplayName == "Claude")
        #expect(codexCandidate.agentDisplayName == "Codex")

        // Selecting Codex inserts `@Codex /review ` and canonicalizes to Codex's npub.
        var codexDraft = "/rev"
        let codexCaret = viewModel.agentCommands.apply(
            codexCandidate,
            to: &codexDraft,
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        #expect(codexDraft == "@Codex /review ")
        #expect(codexCaret == codexDraft.utf16.count)
        let codexFinal = codexDraft + "PR #1537"
        #expect(viewModel.composerMentionDraftState(for: codexFinal).canonicalText == "@\(codexNpub) /review PR #1537")

        // Selecting Claude from a fresh `/rev` draft addresses Claude's npub.
        var claudeDraft = "/rev"
        _ = viewModel.agentCommands.apply(
            claudeCandidate,
            to: &claudeDraft,
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        #expect(claudeDraft == "@Claude /review ")
        #expect(viewModel.composerMentionDraftState(for: claudeDraft + "diff").canonicalText == "@\(claudeNpub) /review diff")

        // Leading mention (`@Claude /rev` or case-insensitive `@claude /rev`) filters strictly to Claude and rejects Codex candidate.
        var leadingDraft = "@claude /rev"
        let leadingCandidates = viewModel.agentCommands.candidates(
            for: leadingDraft,
            selectionUTF16: NSRange(location: leadingDraft.utf16.count, length: 0)
        )
        #expect(leadingCandidates.map(\.agentAccountIdHex) == [claudeHex])
        #expect(viewModel.agentCommands.apply(
            codexCandidate,
            to: &leadingDraft,
            selectionUTF16: NSRange(location: leadingDraft.utf16.count, length: 0)
        ) == nil)
        #expect(leadingDraft == "@claude /rev")
        _ = viewModel.agentCommands.apply(
            claudeCandidate,
            to: &leadingDraft,
            selectionUTF16: NSRange(location: leadingDraft.utf16.count, length: 0)
        )
        #expect(leadingDraft == "@claude /review ")
        #expect(viewModel.composerMentionDraftState(for: leadingDraft).canonicalText == "@\(claudeNpub) /review ")

        // Switching to a single-agent chat keeps insertion direct and rejects stale candidates from other chats.
        let singleGroup = group(name: "Solo Claude", id: hex("dd"))
        let singleVM = ConversationViewModel(appState: appState, group: singleGroup)
        let soloSession = timelineRecord(
            messageIdHex: hex("33"),
            groupIdHex: singleGroup.groupIdHex,
            sender: claudeHex,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 102,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "session",
                state: .running,
                title: "Claude",
                fieldsJson: #"{"type":"session","body":{"agent":"Claude","commands":[{"name":"review","description":"Solo review","hint":""}]}}"#
            )
        )
        singleVM.show(
            TimelinePageFfi(messages: [soloSession], hasMoreBefore: false, hasMoreAfter: false),
            names: [claudeHex: "Claude"]
        )

        #expect(viewModel.agentCommands.sessionToken(for: "/rev", selectionUTF16: nil)
            != singleVM.agentCommands.sessionToken(for: "/rev", selectionUTF16: nil))
        var soloDraft = "/rev"
        // Codex is not in singleVM: stale selection must be ignored.
        #expect(singleVM.agentCommands.apply(codexCandidate, to: &soloDraft, selectionUTF16: nil) == nil)
        #expect(soloDraft == "/rev")

        let soloCandidates = singleVM.agentCommands.candidates(for: "/rev", selectionUTF16: nil)
        #expect(soloCandidates.count == 1)
        #expect(soloCandidates.first?.agentDisplayName == nil)
        _ = singleVM.agentCommands.apply(try #require(soloCandidates.first), to: &soloDraft, selectionUTF16: nil)
        #expect(soloDraft == "/review ")
    }

    @MainActor
    @Test func multiAgentSlashCommandsGuardCanonicalSpoofingDuplicateMentionsAndEmptyResolvedRoster() throws {
        let appState = AppState.test()
        appState.activeAccountRef = "me"
        let agentAHex = hex("a1")
        let agentBHex = hex("b2")
        let agentANpub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: agentAHex))
        let agentBNpub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: agentBHex))

        // 1. Two agents sharing display name "Alex" disambiguate via IdentityPresentation npub, never raw hex.
        let sharedGroup = group(name: "Duplicate Names", id: hex("ee"))
        let viewModel = ConversationViewModel(appState: appState, group: sharedGroup)
        let sessionA = timelineRecord(
            messageIdHex: hex("41"),
            groupIdHex: sharedGroup.groupIdHex,
            sender: agentAHex,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 200,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "session",
                state: .running,
                title: "Alex",
                fieldsJson: #"{"type":"session","body":{"agent":"Alex","commands":[{"name":"review","description":"A review","hint":""}]}}"#
            )
        )
        let sessionB = timelineRecord(
            messageIdHex: hex("42"),
            groupIdHex: sharedGroup.groupIdHex,
            sender: agentBHex,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            tags: [],
            timelineAt: 201,
            agentItem: makeAgentItem(
                version: 1,
                itemType: "session",
                state: .running,
                title: "Alex",
                fieldsJson: #"{"type":"session","body":{"agent":"Alex","commands":[{"name":"review","description":"B review","hint":""}]}}"#
            )
        )
        let sessions = TimelinePageFfi(messages: [sessionA, sessionB], hasMoreBefore: false, hasMoreAfter: false)
        viewModel.show(sessions, names: [agentAHex: "Alex", agentBHex: "Alex"])

        let duplicateCandidates = viewModel.agentCommands.candidates(
            for: "/rev",
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        let candidateA = try #require(duplicateCandidates.first { $0.agentAccountIdHex.lowercased() == agentAHex })
        let candidateB = try #require(duplicateCandidates.first { $0.agentAccountIdHex.lowercased() == agentBHex })
        let expectedShortA = try #require(IdentityPresentation.subtitleNpub(accountIdHex: agentAHex, knownName: "Alex"))
        let expectedShortB = try #require(IdentityPresentation.subtitleNpub(accountIdHex: agentBHex, knownName: "Alex"))
        #expect(candidateA.agentDisplayName == "Alex · \(expectedShortA)")
        #expect(candidateB.agentDisplayName == "Alex · \(expectedShortB)")
        #expect(candidateA.agentDisplayName?.contains("a1a1") == false)
        #expect(candidateB.agentDisplayName?.contains("b2b2") == false)

        // 2. Prepending `@Alex` for agent A preserves an existing trailing `@Alex` binding to agent B.
        var duplicateDraft = "/rev ask @Alex about this"
        let trailingAlexOffset = (duplicateDraft as NSString).range(of: "@Alex").location
        viewModel.restoreComposerMentionDraftState(ComposerMentionDraftState(
            draft: duplicateDraft,
            selectedMentions: [
                ComposerMentionSelection(
                    utf16Location: trailingAlexOffset,
                    utf16Length: "@Alex".utf16.count,
                    displayName: "Alex",
                    npub: agentBNpub
                ),
            ]
        ))
        let caret = viewModel.agentCommands.apply(
            candidateA,
            to: &duplicateDraft,
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        #expect(duplicateDraft == "@Alex /review ask @Alex about this")
        #expect(caret == "@Alex /review ".utf16.count)
        #expect(
            viewModel.composerMentionDraftState(for: duplicateDraft).canonicalText
                == "@\(agentANpub) /review ask @\(agentBNpub) about this"
        )

        // 3. Display name spoofing another account's canonical npub inserts the selected agent's canonical npub.
        viewModel.show(sessions, names: [agentAHex: agentBNpub, agentBHex: "Alex"])
        var spoofDraft = "/rev"
        _ = viewModel.agentCommands.apply(
            candidateA,
            to: &spoofDraft,
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        #expect(spoofDraft == "@\(agentANpub) /review ")
        #expect(viewModel.composerMentionDraftState(for: spoofDraft).canonicalText == "@\(agentANpub) /review ")

        // 4. Resolved self-only roster excludes departed agents' retained sessions even when addressed by npub.
        viewModel.applyGroupRoster(GroupRosterFfi(
            groupIdHex: sharedGroup.groupIdHex,
            members: [groupMember(memberIdHex: hex("11"), isAdmin: true, isSelf: true)],
            epoch: 3,
            rosterRevision: 3,
            selfMembership: .member,
            memberCount: 1,
            lifecycleState: .stable
        ))
        #expect(viewModel.agentCommands.candidates(for: "/rev", selectionUTF16: nil).isEmpty)
        let addressedDeparted = "@\(agentANpub) /rev"
        #expect(viewModel.agentCommands.candidates(
            for: addressedDeparted,
            selectionUTF16: NSRange(location: addressedDeparted.utf16.count, length: 0)
        ).isEmpty)
    }

    @MainActor
    @Test func activeRunningSubagentsReportsNestedPathAfterParentTurnEnds() {
        let chat = AgentChat()
        let agent = hex("aa")
        let parentTaskId = hex("81")
        let childTaskId = hex("82")

        let parentTask = timelineRecord(
            messageIdHex: parentTaskId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Update tests",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                itemId: "task-parent",
                itemType: "task",
                state: .running,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Update tests"}}"#
            )
        )
        let childTask = timelineRecord(
            messageIdHex: childTaskId,
            groupIdHex: hex("bb"),
            sender: agent,
            plaintext: "Find fixtures",
            kind: MessageSemantics.kindAgentActivity,
            tags: [MessageTagFfi(values: ["subagent", "task-parent"])],
            timelineAt: 105,
            thread: TimelineThreadRefFfi(rootMessageIdHex: parentTaskId, parentMessageIdHex: parentTaskId),
            agentItem: makeAgentItem(
                itemId: "task-child",
                itemType: "task",
                state: .running,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Find fixtures"}}"#
            )
        )
        chat.store.show([parentTask, childTask])

        let running = chat.agents.runningSubagents
        #expect(running.count == 2)
        #expect(running[0].pathLabels == ["Update tests"])
        #expect(running[1].pathLabels == ["Update tests", "Find fixtures"])
    }

    @Test func settingOptionLabelsDecodePresentAbsentAndMalformedAndFormatCursorParameters() throws {
        let rawAuto = "default[]"
        let rawGrokHigh = "grok-4.7[context=256k,reasoning_effort=high,fast=true]"
        let rawGrokLow = "grok-4.7[context=256k,reasoning_effort=low,fast=false]"
        let rawUnlabeled = "claude-sonnet-5-5"

        let json = """
        {
          "type": "session",
          "body": {
            "harness_version": "0.1.0-rc.2",
            "settings": [
              {
                "id": "model",
                "label": "Model",
                "value": "\(rawGrokHigh)",
                "options": ["\(rawAuto)", "\(rawGrokHigh)", "\(rawGrokLow)", "\(rawUnlabeled)"],
                "option_labels": {
                  "\(rawAuto)": "Auto",
                  "\(rawGrokHigh)": "grok-4.7",
                  "\(rawGrokLow)": "grok-4.7",
                  "ignored_non_string": 123
                },
                "approve": false
              },
              {
                "id": "mode",
                "label": "Mode",
                "value": "plan",
                "options": ["plan", "build"]
              }
            ]
          }
        }
        """

        guard case .session(let session) = AgentItemBody.parse(fieldsJson: json, expectedType: "session") else {
            Issue.record("Expected session with option_labels")
            return
        }

        // Session header summary uses primary display label, with Cursor params separated cleanly.
        #expect(session.modelSummary == "grok-4.7")
        #expect(session.modelParametersSubtitle == "context: 256k · reasoning effort: high · fast")

        let modelSetting = try #require(session.settings.first(where: { $0.id == "model" }))
        #expect(modelSetting.optionLabels.count == 3) // non-string entry dropped resiliently
        #expect(modelSetting.displayLabel(for: rawAuto) == "Auto")
        #expect(modelSetting.displayLabel(for: rawGrokHigh) == "grok-4.7")
        #expect(modelSetting.displayLabel(for: rawUnlabeled) == rawUnlabeled)
        #expect(modelSetting.prefersDetailedOptionPicker)

        let autoPres = modelSetting.optionPresentation(for: rawAuto)
        #expect(autoPres.rawValue == rawAuto)
        #expect(autoPres.primaryLabel == "Auto")
        #expect(autoPres.parametersSubtitle == nil)

        let highPres = modelSetting.optionPresentation(for: rawGrokHigh)
        #expect(highPres.rawValue == rawGrokHigh)
        #expect(highPres.primaryLabel == "grok-4.7")
        #expect(highPres.parametersSubtitle == "context: 256k · reasoning effort: high · fast")

        let lowPres = modelSetting.optionPresentation(for: rawGrokLow)
        #expect(lowPres.rawValue == rawGrokLow)
        #expect(lowPres.primaryLabel == "grok-4.7")
        #expect(lowPres.parametersSubtitle == "context: 256k · reasoning effort: low · fast: false")
        #expect(highPres.parametersSubtitle != lowPres.parametersSubtitle)

        // Setting without `option_labels` defaults to `[:]` and still splits bracketed suffixes if trimmed.
        let modeSetting = try #require(session.settings.first(where: { $0.id == "mode" }))
        #expect(modeSetting.optionLabels.isEmpty)
        #expect(modeSetting.displayLabel(for: "plan") == "plan")
        #expect(!modeSetting.prefersDetailedOptionPicker)
        let trimmedFallback = modeSetting.optionPresentation(for: rawGrokHigh)
        #expect(trimmedFallback.primaryLabel == "grok-4.7")
        #expect(trimmedFallback.parametersSubtitle == "context: 256k · reasoning effort: high · fast")

        // When active model is `default[]`, session header displays "Auto" with no bracketed subtitle.
        let autoSession = AgentItemBody.Session(
            harnessVersion: "0.1.0-rc.2",
            settings: [
                AgentItemBody.SessionSetting(
                    id: "model",
                    label: "Model",
                    value: rawAuto,
                    options: [rawAuto, rawGrokHigh],
                    optionLabels: [rawAuto: "Auto", rawGrokHigh: "grok-4.7"]
                ),
            ]
        )
        #expect(autoSession.modelSummary == "Auto")
        #expect(autoSession.modelParametersSubtitle == nil)
    }

    @Test func setSettingAlwaysSendsRawWireValueNeverDisplayLabel() throws {
        let agent = hex("aa")
        let sessionEventId = hex("42")
        let rawOption = "grok-4.7[context=256k,reasoning_effort=high,fast=true]"
        let payload = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agent,
            settingId: "model",
            value: rawOption,
            label: "Model",
            valueDisplayLabel: "grok-4.7",
            targetEventIdHex: sessionEventId
        )

        #expect(payload.content == "Model: grok-4.7")
        let detailsTag = try #require(payload.tags.first(where: { $0.first == "details" }))
        let detailsJson = try #require(detailsTag.dropFirst().first)
        struct Details: Decodable {
            let action: String
            let setting: String
            let value: String
        }
        let decoded = try JSONDecoder().decode(Details.self, from: Data(detailsJson.utf8))
        #expect(decoded.action == "set")
        #expect(decoded.setting == "model")
        #expect(decoded.value == rawOption)
    }

    @MainActor
    @Test func historicalSessionAndLivenessNeverOverrideCurrentRetainedState() throws {
        let groupId = hex("bb")
        let agent = hex("aa")
        let oldSessionId = hex("10")
        let currentSessionId = hex("20")
        let oldLivenessId = hex("11")
        let currentLivenessId = hex("21")

        let chat = AgentChat(groupIdHex: groupId)
        let hydratedCurrentSession = timelineRecord(
            messageIdHex: currentSessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 200,
            agentItem: makeAgentItem(
                itemId: "sess-current",
                itemType: "session",
                state: .running,
                title: "Current",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"gpt-5.4"}]}}"#
            )
        )
        let hydratedCurrentLiveness = timelineRecord(
            messageIdHex: currentLivenessId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 200,
            agentItem: makeAgentItem(
                itemId: "status-current",
                itemType: "notice",
                state: .done,
                title: "Status",
                fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":250,"heartbeat_secs":900}}}"#
            )
        )
        #expect(chat.store.applyHydratedAgentRecords([hydratedCurrentSession, hydratedCurrentLiveness]))

        // Navigate back to a historical window containing an older session & older liveness notice.
        let historicalSession = timelineRecord(
            messageIdHex: oldSessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                itemId: "sess-old",
                itemType: "session",
                state: .done,
                title: "Old",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"old-model"}]}}"#
            )
        )
        let historicalLiveness = timelineRecord(
            messageIdHex: oldLivenessId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                itemId: "status-old",
                itemType: "notice",
                state: .done,
                title: "Status",
                fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"stopped","updated_at":100,"heartbeat_secs":900}}}"#
            )
        )
        chat.store.show([historicalSession, historicalLiveness])

        #expect(chat.agents.latestSessions.map(\.messageIdHex) == [currentSessionId])
        #expect(chat.agents.primaryParticipant?.session?.messageIdHex == currentSessionId)
        #expect(chat.agents.primaryParticipant?.modelName == "gpt-5.4")
        let participants = chat.store.agentChatParticipants(pendingRequests: [], isTwoPersonChat: true)
        #expect(participants.first?.livenessNotice?.messageIdHex == currentLivenessId)
    }

    @MainActor
    @Test func liveSessionUpdateSurvivesWindowEvictionAndBurstProjectionSubjectDeliversAllUpdates() async throws {
        let accountId = hex("11")
        let groupId = hex("bb")
        let agent = hex("aa")
        let sessionId = hex("30")
        let livenessId = hex("31")
        let otherMessageId = hex("32")
        let reqEventId = hex("99")

        let appState = AppState.test()
        let chat = AgentChat(groupIdHex: groupId, appState: appState)
        chat.agents.start(accountRef: accountId)

        let sessionV1 = timelineRecord(
            messageIdHex: sessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 1,
                itemId: "sess-live",
                itemType: "session",
                state: .running,
                title: "Live Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"model-v1"}]}}"#
            )
        )
        let sessionV2 = timelineRecord(
            messageIdHex: sessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 2,
                itemId: "sess-live",
                itemType: "session",
                state: .running,
                title: "Live Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"model-v2"}]}}"#
            )
        )

        // 1. Live session appears and updates in-window, then gets evicted from the bounded window.
        chat.store.applyConversationWindowPage(
            TimelinePageFfi(messages: [sessionV1], hasMoreBefore: false, hasMoreAfter: false)
        )
        chat.store.applyConversationWindowPage(
            TimelinePageFfi(messages: [sessionV2], hasMoreBefore: false, hasMoreAfter: false)
        )
        let newerChatRow = timelineRecord(
            messageIdHex: otherMessageId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "Hello!",
            kind: MessageSemantics.kindChat,
            timelineAt: 200
        )
        chat.store.applyConversationWindowPage(
            TimelinePageFfi(messages: [newerChatRow], hasMoreBefore: true, hasMoreAfter: false)
        )

        // Even after `sessionId` leaves the window, retained state keeps `model-v2`.
        #expect(chat.agents.primaryParticipant?.modelName == "model-v2")

        // 2. Submit a pending control targeting the now off-window session, then send a synchronous
        //    burst of 3 consecutive updates through `appState.attachmentProjectionUpdates` without
        //    yielding in between: v3 (intermediate), v4 (with `settles`), and a liveness heartbeat.
        let payload = AgentRequestBuilder.setSetting(
            agentPubkeyHex: agent,
            settingId: "model",
            value: "model-v4",
            targetEventIdHex: sessionId
        )
        _ = try await chat.agents.interactions.submit(
            key: AgentInteractionStore.setSettingKey(agentPubkeyHex: agent, settingId: "model"),
            summary: "Model: model-v4",
            senderAccountIdHex: accountId,
            payload: payload
        ) { _, token in
            LocalSendAcceptanceFfi(clientToken: token, messageIdHex: reqEventId)
        }
        #expect(chat.agents.primaryParticipant?.hasPendingSessionControl == true)

        let sessionV3OffWindow = timelineRecord(
            messageIdHex: sessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 3,
                itemId: "sess-live",
                itemType: "session",
                state: .running,
                title: "Live Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"model-v3"}]}}"#
            )
        )
        let sessionV4OffWindow = timelineRecord(
            messageIdHex: sessionId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 100,
            agentItem: makeAgentItem(
                version: 4,
                itemId: "sess-live",
                itemType: "session",
                state: .running,
                title: "Live Session",
                fieldsJson: #"{"type":"session","body":{"harness_version":"1.0","settings":[{"id":"model","label":"Model","value":"model-v4"}]}}"#,
                settles: [reqEventId]
            )
        )
        let heartbeatOffWindow = timelineRecord(
            messageIdHex: livenessId,
            groupIdHex: groupId,
            sender: agent,
            plaintext: "",
            kind: MessageSemantics.kindAgentActivity,
            timelineAt: 90,
            agentItem: makeAgentItem(
                version: 5,
                itemId: "status-live",
                itemType: "notice",
                state: .done,
                title: "Status",
                fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":500,"heartbeat_secs":900}}}"#
            )
        )

        appState.attachmentProjectionUpdates.send(RuntimeProjectionUpdateFfi(
            accountIdHex: accountId,
            accountLabel: "Test",
            update: TimelineProjectionUpdateFfi(
                groupIdHex: groupId,
                messages: [],
                changes: [.upsert(trigger: .messageEditedOrReprojected, message: sessionV3OffWindow)],
                chatListRow: nil,
                chatListTrigger: .lastMessageContentChanged
            )
        ))
        appState.attachmentProjectionUpdates.send(RuntimeProjectionUpdateFfi(
            accountIdHex: accountId,
            accountLabel: "Test",
            update: TimelineProjectionUpdateFfi(
                groupIdHex: groupId,
                messages: [],
                changes: [.upsert(trigger: .messageEditedOrReprojected, message: sessionV4OffWindow)],
                chatListRow: nil,
                chatListTrigger: .lastMessageContentChanged
            )
        ))
        appState.attachmentProjectionUpdates.send(RuntimeProjectionUpdateFfi(
            accountIdHex: accountId,
            accountLabel: "Test",
            update: TimelineProjectionUpdateFfi(
                groupIdHex: groupId,
                messages: [],
                changes: [.upsert(trigger: .messageEditedOrReprojected, message: heartbeatOffWindow)],
                chatListRow: nil,
                chatListTrigger: .lastMessageContentChanged
            )
        ))

        // Every update in the synchronous burst must be received without dropping.
        #expect(chat.agents.primaryParticipant?.modelName == "model-v4")
        #expect(chat.agents.primaryParticipant?.hasPendingSessionControl == false)
        let participants = chat.store.agentChatParticipants(pendingRequests: [], isTwoPersonChat: true)
        #expect(participants.first?.livenessNotice?.livenessBody?.updatedAt == 500)

        // 3. Author deletion of the off-window session through the live subject evicts it.
        var deletedSessionOffWindow = sessionV4OffWindow
        deletedSessionOffWindow.deleted = true
        let deletion = RuntimeProjectionUpdateFfi(
            accountIdHex: accountId,
            accountLabel: "Test",
            update: TimelineProjectionUpdateFfi(
                groupIdHex: groupId,
                messages: [],
                changes: [.upsert(trigger: .messageDeleted, message: deletedSessionOffWindow)],
                chatListRow: nil,
                chatListTrigger: .lastMessageDeleted
            )
        )
        // A closed chat doesn't follow its agents; a reopened one does.
        chat.agents.stop()
        appState.attachmentProjectionUpdates.send(deletion)
        #expect(!chat.agents.latestSessions.isEmpty)
        chat.agents.start(accountRef: accountId)
        appState.attachmentProjectionUpdates.send(deletion)
        #expect(chat.agents.latestSessions.isEmpty)
    }

    @Test func activityBarLeadingStatusPrecedenceAndEmptyState() throws {
        let agent = hex("ab")
        func projection(
            id: String,
            type: String,
            title: String,
            harness: String = "codex",
            fieldsJson: String
        ) -> AgentItemProjection {
            let item = makeAgentItem(
                itemId: id,
                itemType: type,
                state: .running,
                title: title,
                harness: harness,
                fieldsJson: fieldsJson
            )
            return AgentItemProjection(
                messageIdHex: hex(id),
                sender: agent,
                item: item,
                firstEventMissing: false,
                thread: nil,
                plaintext: "",
                body: AgentItemBody.parse(fieldsJson: fieldsJson, expectedType: type),
                cuts: [],
                subagentTag: nil
            )
        }

        let runningTurn = projection(
            id: "11",
            type: "turn",
            title: "Running tests",
            fieldsJson: #"{"type":"turn","body":{}}"#
        )
        let liveness = projection(
            id: "12",
            type: "notice",
            title: "Online",
            fieldsJson: #"{"type":"notice","body":{"kind":"status","liveness":{"status":"running","updated_at":1000,"heartbeat_secs":900}}}"#
        )
        let livenessBody = try #require(liveness.livenessBody)
        let titledSession = projection(
            id: "13",
            type: "session",
            title: "Session",
            fieldsJson: #"{"type":"session","body":{"title":"Workspace"}}"#
        )
        let untitledSession = projection(
            id: "14",
            type: "session",
            title: "Session",
            harness: "claude-code",
            fieldsJson: #"{"type":"session","body":{}}"#
        )
        let emptyHarnessSession = projection(
            id: "15",
            type: "session",
            title: "Session",
            harness: "",
            fieldsJson: #"{"type":"session","body":{}}"#
        )

        func participant(
            session: AgentItemProjection? = nil,
            runningTurn: AgentItemProjection? = nil,
            liveness: AgentItemProjection? = nil
        ) -> AgentChatParticipant {
            AgentChatParticipant(
                agentAccountIdHex: agent,
                session: session,
                sessionRequests: [],
                runningTurn: runningTurn,
                runningTurnRequests: [],
                livenessNotice: liveness,
                activeSubagents: [],
                waitingInteractions: []
            )
        }

        #expect(
            AgentActivityBarPresentation.leadingStatus(
                for: participant(session: titledSession, runningTurn: runningTurn, liveness: liveness)
            ) == .runningTurn(runningTurn)
        )
        #expect(
            AgentActivityBarPresentation.leadingStatus(
                for: participant(session: titledSession, liveness: liveness)
            ) == .liveness(livenessBody)
        )
        #expect(
            AgentActivityBarPresentation.leadingStatus(
                for: participant(session: titledSession)
            ) == .sessionTitle("Workspace")
        )
        #expect(
            AgentActivityBarPresentation.leadingStatus(
                for: participant(session: untitledSession)
            ) == .harness("claude-code")
        )
        #expect(
            AgentActivityBarPresentation.leadingStatus(
                for: participant(session: emptyHarnessSession)
            ) == nil
        )
        #expect(AgentActivityBarPresentation.leadingStatus(for: participant()) == nil)
    }

    // MARK: - Helpers

    private func appRecord(
        messageIdHex: String,
        groupIdHex: String,
        sender: String,
        plaintext: String,
        kind: UInt64,
        tags: [MessageTagFfi],
        recordedAt: UInt64,
        receivedAt: UInt64
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: messageIdHex,
            direction: "received",
            groupIdHex: groupIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
            kind: kind,
            tags: tags,
            sticker: nil,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: recordedAt,
            receivedAt: receivedAt,
            invalidated: false
        )
    }

    private func makeAgentItem(
        version: UInt64 = 1,
        itemId: String = "i1",
        itemType: String,
        state: AgentItemStateFfi,
        title: String,
        harness: String = "codex",
        fieldsJson: String,
        settles: [String] = [],
        alerts: Bool = false
    ) -> AgentItemFfi {
        AgentItemFfi(
            version: version,
            state: state,
            title: title,
            harness: harness,
            itemId: itemId,
            seq: 1,
            itemType: itemType,
            fieldsJson: fieldsJson,
            session: "s1",
            turn: "t1",
            startedByMessageIdHex: nil,
            settles: settles,
            alerts: alerts
        )
    }

    private func decodeJSONObject(_ raw: String?) throws -> [String: Any] {
        let string = try #require(raw)
        let data = try #require(string.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor
    @Test func agentItemRowEqualitySkipsFreshClosuresAndDetectsSubagentPendingChanges() {
        let taskId = hex("20")
        let childApprovalId = hex("22")
        let agent = hex("aa")
        let projection = AgentItemProjection.parse(
            messageIdHex: taskId,
            sender: agent,
            item: makeAgentItem(
                itemId: "task:sub1",
                itemType: "task",
                state: .running,
                title: "Subagent",
                fieldsJson: #"{"type":"task","body":{"kind":"subagent","description":"Run checks"}}"#
            ),
            firstEventMissing: false,
            thread: nil,
            plaintext: "Run checks",
            tags: []
        )

        func makeRow(
            formatGeneration: Int = 0,
            pendingSubagentRequests: [String: AgentInteractionStore.PendingRequest] = [:]
        ) -> AgentItemRow {
            AgentItemRow(
                projection: projection,
                timestamp: 1_700_000_000,
                formatGeneration: formatGeneration,
                senderName: "Codex",
                showsSenderName: true,
                isTwoPersonChat: true,
                canInteract: true,
                pendingRequest: nil,
                stopPending: false,
                answeredByName: nil,
                subagentSummary: nil,
                pendingSubagentRequests: pendingSubagentRequests,
                onApproveChoice: { _, _ in },
                onAnswerQuestion: { _, _, _, _ in },
                onStop: { _ in },
                onOpenSessionControls: { _ in },
                onOpenSubagentThread: { _ in },
                onInsertDraftText: { _ in }
            )
        }

        #expect(makeRow() == makeRow())
        #expect(makeRow() != makeRow(formatGeneration: 1))

        let pending = AgentInteractionStore.PendingRequest(
            key: AgentInteractionStore.itemKey(targetEventIdHex: childApprovalId),
            clientToken: "token-1",
            payload: AgentRequestBuilder.approvalChoice(
                agentPubkeyHex: agent,
                targetEventIdHex: childApprovalId,
                choiceId: "c0",
                choiceLabel: "Allow once"
            ),
            summary: "Allow once",
            senderAccountIdHex: hex("11"),
            requestEventIdHex: hex("99")
        )
        #expect(makeRow() != makeRow(pendingSubagentRequests: [childApprovalId: pending]))
    }
}

/// A chat with just the user and an agent, and a stand-in for MDK's sends.
@MainActor
private final class AgentAnswerChat {
    let me = hex("22")
    let agent = hex("aa")
    let appState = AppState.test()
    /// What MDK says about the send, one read after another. Unknown after that.
    var statusReads: [Result<LocalSendStatusFfi, any Error>]
    var beforeNextRead: () async -> Void = {}
    var sendError: Error?
    private(set) var sent: [AgentRequestPayload] = []
    var agents: ConversationAgents?

    init(statusReads: [Result<LocalSendStatusFfi, any Error>] = []) {
        self.statusReads = statusReads
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "acct-1", accountIdHex: me, localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "acct-1"
        agents = AgentChat(
            memberCount: 2,
            appState: appState,
            calls: AgentRequestCalls(
                sendCustomEvent: { [weak self] _, _, _, payload, token in
                    self?.sent.append(payload)
                    if let error = self?.sendError { throw error }
                    return LocalSendAcceptanceFfi(clientToken: token, messageIdHex: hex("99"))
                },
                localSendStatus: { [weak self] _, _, _, _ in
                    await self?.beforeNextRead()
                    guard let self, !self.statusReads.isEmpty else { return nil }
                    return try self.statusReads.removeFirst().get()
                },
                sleep: { _ in }
            )
        ).agents
    }

    func answer(_ question: AgentItemProjection, containsSecret: Bool) async {
        let reply = AgentQuestionReplyPayload(question: "q1", options: [], text: "typed answer")
        await agents?.sendQuestionAnswers([reply], for: question, containsSecret: containsSecret, summary: "")
    }

    func pending(question id: String) -> AgentInteractionStore.PendingRequest? {
        agents?.interactions.pendingRequest(forItemEventId: id)
    }
}
