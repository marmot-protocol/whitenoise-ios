import Foundation
import MarmotKit

/// Parsed view of a structured agent item (kind 1201, `TimelineMessageRecordFfi.agentItem`).
///
/// Mirrors `marmot-agent-events/src/body.rs` and `marmot-agent/src/carrier.rs`.
/// Privacy invariant (D-071): `CustomDebugStringConvertible` implementations print
/// only structural metadata, never user text, commands, diffs, keys, or group ids.
nonisolated struct AgentItemProjection: Equatable, Sendable, CustomDebugStringConvertible {
    let messageIdHex: String
    let sender: String
    let item: AgentItemFfi
    let firstEventMissing: Bool
    let thread: TimelineThreadRefFfi?
    let plaintext: String
    let body: AgentItemBody
    let cuts: [AgentItemCutNotice]
    let subagentTag: String?

    var debugDescription: String {
        "AgentItemProjection(type: \(item.itemType), state: \(item.state), v: \(item.version), missingFirst: \(firstEventMissing))"
    }

    var isSubagentTask: Bool {
        if case .task(let task) = body {
            return task.kind == "subagent"
        }
        return false
    }

    var isLivenessStatusNotice: Bool {
        if case .notice(let notice) = body {
            return notice.kind == "status"
        }
        return false
    }

    var sessionBody: AgentItemBody.Session? {
        if case .session(let session) = body { return session }
        return nil
    }

    var livenessBody: AgentItemBody.NoticeLiveness? {
        if case .notice(let notice) = body, notice.kind == "status" {
            return notice.liveness
        }
        return nil
    }

    var isWaitingInteraction: Bool {
        guard item.state == .waiting else { return false }
        switch body {
        case .approval, .question:
            return true
        default:
            return false
        }
    }

    var sanitizedTitle: String {
        ContentSanitizer.compactSingleLine(item.title, maxLength: 140)
            ?? item.itemType.capitalized
    }

    /// Label for a subagent task row (matching `marmot-agent-chat`'s `task_label`).
    var subagentTaskLabel: String {
        if case .task(let task) = body,
           let desc = ContentSanitizer.compactSingleLine(task.description, maxLength: 140),
           !desc.isEmpty {
            return desc
        }
        for line in plaintext.split(whereSeparator: \.isNewline) {
            if let cleaned = ContentSanitizer.compactSingleLine(String(line), maxLength: 140), !cleaned.isEmpty {
                return cleaned
            }
        }
        return sanitizedTitle
    }

    static func parse(
        messageIdHex: String,
        sender: String,
        item: AgentItemFfi,
        firstEventMissing: Bool,
        thread: TimelineThreadRefFfi?,
        plaintext: String,
        tags: [MessageTagFfi]
    ) -> AgentItemProjection {
        let body = AgentItemBody.parse(fieldsJson: item.fieldsJson, expectedType: item.itemType)
        let cuts = AgentItemCutNotice.parse(from: tags)
        let subagentTag = MessageSemantics.agentSubagentTaskId(in: tags)
        return AgentItemProjection(
            messageIdHex: messageIdHex,
            sender: sender,
            item: item,
            firstEventMissing: firstEventMissing,
            thread: thread,
            plaintext: plaintext,
            body: body,
            cuts: cuts,
            subagentTag: subagentTag
        )
    }
}

/// Truncation / left-out markers carried on `cut` and `left_out` tags of kind 1201.
nonisolated struct AgentItemCutNotice: Equatable, Hashable, Sendable {
    let field: String
    let value: Int

    var displayLabel: String {
        switch field {
        case "output":
            return L10n.formatted("Output truncated (%@ total)", ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file))
        case "diffs":
            return L10n.plural("%lld diffs truncated", Int64(value))
        case "changes":
            return L10n.plural("Changes trimmed (%lld total)", Int64(value))
        case "entries":
            return L10n.plural("Plan steps trimmed (%lld total)", Int64(value))
        case "descriptions":
            return L10n.plural("%lld command descriptions omitted", Int64(value))
        case "item":
            return L10n.formatted("Item too large to show (%@)", ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file))
        default:
            return L10n.formatted("%@ truncated", field.replacingOccurrences(of: "_", with: " ").capitalized)
        }
    }

    static func parse(from tags: [MessageTagFfi]) -> [AgentItemCutNotice] {
        tags.compactMap { tag in
            guard tag.values.count >= 3,
                  tag.values[0] == "cut",
                  let amount = Int(tag.values[2])
            else { return nil }
            return AgentItemCutNotice(field: tag.values[1], value: amount)
        }
    }
}

/// Resiliently decodes JSON arrays element-by-element so a single malformed
/// element never causes the parent array or item body to fail decoding.
private nonisolated struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct IgnoredElement: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                decoded.append(element)
            } else {
                _ = try? container.decode(IgnoredElement.self)
            }
        }
        elements = decoded
    }
}

/// Resiliently decodes `[String: String]` dictionaries entry-by-entry so a single
/// non-string value never fails the parent setting or session decode.
private nonisolated struct LossyStringDictionary: Decodable {
    let values: [String: String]

    private struct DynamicKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        var decoded: [String: String] = [:]
        decoded.reserveCapacity(container.allKeys.count)
        for key in container.allKeys {
            if let value = try? container.decode(String.self, forKey: key) {
                decoded[key.stringValue] = value
            }
        }
        values = decoded
    }
}

nonisolated enum AgentItemBody: Equatable, Sendable, CustomDebugStringConvertible {
    case turn(Turn)
    case message(Message)
    case reasoning
    case tool(Tool)
    case approval(Approval)
    case question(Question)
    case plan(Plan)
    case task(TaskBody)
    case notice(Notice)
    case error(ErrorBody)
    case session(Session)
    case unknown

    var debugDescription: String {
        switch self {
        case .turn: "AgentItemBody.turn"
        case .message: "AgentItemBody.message"
        case .reasoning: "AgentItemBody.reasoning"
        case .tool(let t): "AgentItemBody.tool(\(t.kind.rawValue))"
        case .approval: "AgentItemBody.approval"
        case .question: "AgentItemBody.question"
        case .plan: "AgentItemBody.plan"
        case .task: "AgentItemBody.task"
        case .notice(let n): "AgentItemBody.notice(\(n.kind))"
        case .error: "AgentItemBody.error"
        case .session: "AgentItemBody.session"
        case .unknown: "AgentItemBody.unknown"
        }
    }

    struct Turn: Equatable, Sendable, Decodable {
        let startedBy: String?
        let durationMs: UInt64?
        let usage: Usage?

        enum CodingKeys: String, CodingKey {
            case startedBy = "started_by"
            case durationMs = "duration_ms"
            case usage
        }

        init(startedBy: String? = nil, durationMs: UInt64? = nil, usage: Usage? = nil) {
            self.startedBy = startedBy
            self.durationMs = durationMs
            self.usage = usage
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            startedBy = try? container.decodeIfPresent(String.self, forKey: .startedBy)
            durationMs = try? container.decodeIfPresent(UInt64.self, forKey: .durationMs)
            usage = try? container.decodeIfPresent(Usage.self, forKey: .usage)
        }
    }

    struct Usage: Equatable, Sendable, Decodable {
        let inputTokens: UInt64?
        let outputTokens: UInt64?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
        }

        init(inputTokens: UInt64? = nil, outputTokens: UInt64? = nil) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            inputTokens = try? container.decodeIfPresent(UInt64.self, forKey: .inputTokens)
            outputTokens = try? container.decodeIfPresent(UInt64.self, forKey: .outputTokens)
        }
    }

    struct Message: Equatable, Sendable, Decodable {
        let phase: String?
        let parent: String?

        enum CodingKeys: String, CodingKey {
            case phase, parent
        }

        init(phase: String? = nil, parent: String? = nil) {
            self.phase = phase
            self.parent = parent
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            phase = try? container.decodeIfPresent(String.self, forKey: .phase)
            parent = try? container.decodeIfPresent(String.self, forKey: .parent)
        }
    }

    enum ToolKind: String, Equatable, Sendable, Decodable {
        case command
        case edit
        case read
        case search
        case fetch
        case mcp
        case subagent
        case other

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = ToolKind(rawValue: raw) ?? .other
        }
    }

    struct ToolChange: Equatable, Sendable, Decodable, Identifiable {
        let path: String
        let diff: String
        let change: String?

        var id: String { "\(path):\(change ?? ""):\(diff.count)" }
    }

    struct Tool: Equatable, Sendable, Decodable {
        let kind: ToolKind
        let name: String
        let command: String?
        let cwd: String?
        let exitCode: Int64?
        let durationMs: UInt64?
        let output: String?
        let changes: [ToolChange]
        let query: String?
        let path: String?
        let inputPrettyJson: String?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case kind, name, command, cwd
            case exitCode = "exit_code"
            case durationMs = "duration_ms"
            case output, changes, query, path, input, error
        }

        init(
            kind: ToolKind,
            name: String,
            command: String? = nil,
            cwd: String? = nil,
            exitCode: Int64? = nil,
            durationMs: UInt64? = nil,
            output: String? = nil,
            changes: [ToolChange] = [],
            query: String? = nil,
            path: String? = nil,
            inputPrettyJson: String? = nil,
            error: String? = nil
        ) {
            self.kind = kind
            self.name = name
            self.command = command
            self.cwd = cwd
            self.exitCode = exitCode
            self.durationMs = durationMs
            self.output = output
            self.changes = changes
            self.query = query
            self.path = path
            self.inputPrettyJson = inputPrettyJson
            self.error = error
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? container.decode(ToolKind.self, forKey: .kind)) ?? .other
            name = (try? container.decode(String.self, forKey: .name)) ?? ""
            command = try? container.decodeIfPresent(String.self, forKey: .command)
            cwd = try? container.decodeIfPresent(String.self, forKey: .cwd)
            exitCode = try? container.decodeIfPresent(Int64.self, forKey: .exitCode)
            durationMs = try? container.decodeIfPresent(UInt64.self, forKey: .durationMs)
            output = try? container.decodeIfPresent(String.self, forKey: .output)
            changes = (try? container.decodeIfPresent(LossyDecodableArray<ToolChange>.self, forKey: .changes))?.elements ?? []
            query = try? container.decodeIfPresent(String.self, forKey: .query)
            path = try? container.decodeIfPresent(String.self, forKey: .path)
            error = try? container.decodeIfPresent(String.self, forKey: .error)
            if let anyValue = try? container.decodeIfPresent(JSONAnyValue.self, forKey: .input) {
                inputPrettyJson = anyValue.prettyPrinted
            } else {
                inputPrettyJson = nil
            }
        }
    }

    struct ApprovalChoice: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let label: String
        let effect: String // "allow" or "deny"

        var isAllow: Bool { effect == "allow" }
        var isDeny: Bool { effect == "deny" }
    }

    struct ApprovalAnswer: Equatable, Sendable, Decodable {
        let choice: String?
    }

    struct Approval: Equatable, Sendable, Decodable {
        let subject: String?
        let choices: [ApprovalChoice]
        let answer: ApprovalAnswer?

        enum CodingKeys: String, CodingKey {
            case subject, choices, answer
        }

        init(subject: String? = nil, choices: [ApprovalChoice] = [], answer: ApprovalAnswer? = nil) {
            self.subject = subject
            self.choices = choices
            self.answer = answer
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            subject = try? container.decodeIfPresent(String.self, forKey: .subject)
            choices = (try? container.decodeIfPresent(LossyDecodableArray<ApprovalChoice>.self, forKey: .choices))?.elements ?? []
            answer = try? container.decodeIfPresent(ApprovalAnswer.self, forKey: .answer)
        }
    }

    struct OfferedOption: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let label: String
        let description: String?
    }

    struct AskedQuestion: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let header: String?
        let text: String
        let options: [OfferedOption]
        let multiple: Bool
        let allowText: Bool
        let secret: Bool

        enum CodingKeys: String, CodingKey {
            case id, header, text, options, multiple
            case allowText = "allow_text"
            case secret
        }

        init(
            id: String,
            header: String? = nil,
            text: String,
            options: [OfferedOption] = [],
            multiple: Bool = false,
            allowText: Bool = false,
            secret: Bool = false
        ) {
            self.id = id
            self.header = header
            self.text = text
            self.options = options
            self.multiple = multiple
            self.allowText = allowText
            self.secret = secret
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            header = try? container.decodeIfPresent(String.self, forKey: .header)
            text = try container.decode(String.self, forKey: .text)
            options = (try? container.decodeIfPresent(LossyDecodableArray<OfferedOption>.self, forKey: .options))?.elements ?? []
            multiple = (try? container.decodeIfPresent(Bool.self, forKey: .multiple)) ?? false
            allowText = (try? container.decodeIfPresent(Bool.self, forKey: .allowText)) ?? false
            secret = (try? container.decodeIfPresent(Bool.self, forKey: .secret)) ?? false
        }
    }

    struct AnsweredQuestion: Equatable, Sendable, Decodable {
        let question: String
        let options: [String]
        let text: String?

        enum CodingKeys: String, CodingKey {
            case question, options, text
        }

        init(question: String, options: [String] = [], text: String? = nil) {
            self.question = question
            self.options = options
            self.text = text
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            question = try container.decode(String.self, forKey: .question)
            options = (try? container.decodeIfPresent([String].self, forKey: .options)) ?? []
            text = try? container.decodeIfPresent(String.self, forKey: .text)
        }
    }

    struct Question: Equatable, Sendable, Decodable {
        let answerVia: String // "request" or "message"
        let subject: String?
        let questions: [AskedQuestion]
        let answer: [AnsweredQuestion]?

        var isAnsweredByMessage: Bool { answerVia == "message" }
        var hasSecretQuestion: Bool { questions.contains(where: \.secret) }

        /// Secret answers must never be sent into a multi-person chat or into
        /// ordinary chat messages (`answer_via == "message"`).
        func requiresTerminalForSecrets(isTwoPersonChat: Bool) -> Bool {
            hasSecretQuestion && (!isTwoPersonChat || isAnsweredByMessage)
        }

        /// Fail closed: if the asked-question metadata is missing, treat the
        /// settled answer as secret so its text is never displayed.
        func isAnswerSecret(_ answer: AnsweredQuestion) -> Bool {
            questions.first(where: { $0.id == answer.question })?.secret != false
        }

        enum CodingKeys: String, CodingKey {
            case answerVia = "answer_via"
            case subject, questions, answer
        }

        init(
            answerVia: String = "request",
            subject: String? = nil,
            questions: [AskedQuestion] = [],
            answer: [AnsweredQuestion]? = nil
        ) {
            self.answerVia = answerVia
            self.subject = subject
            self.questions = questions
            self.answer = answer
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            answerVia = (try? container.decodeIfPresent(String.self, forKey: .answerVia)) ?? "request"
            subject = try? container.decodeIfPresent(String.self, forKey: .subject)
            questions = (try? container.decodeIfPresent(LossyDecodableArray<AskedQuestion>.self, forKey: .questions))?.elements ?? []
            answer = (try? container.decodeIfPresent(LossyDecodableArray<AnsweredQuestion>.self, forKey: .answer))?.elements
        }
    }

    struct PlanEntry: Equatable, Sendable, Decodable, Identifiable {
        let text: String
        let state: String // "pending", "running", "done"

        var id: String { "\(state):\(text)" }
    }

    struct Plan: Equatable, Sendable, Decodable {
        let text: String?
        let entries: [PlanEntry]

        enum CodingKeys: String, CodingKey {
            case text, entries
        }

        init(text: String? = nil, entries: [PlanEntry] = []) {
            self.text = text
            self.entries = entries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            text = try? container.decodeIfPresent(String.self, forKey: .text)
            entries = (try? container.decodeIfPresent(LossyDecodableArray<PlanEntry>.self, forKey: .entries))?.elements ?? []
        }
    }

    struct TaskBody: Equatable, Sendable, Decodable {
        let kind: String
        let description: String?
        let subject: String?
        let durationMs: UInt64?
        let usage: Usage?

        enum CodingKeys: String, CodingKey {
            case kind, description, subject
            case durationMs = "duration_ms"
            case usage
        }

        init(
            kind: String,
            description: String? = nil,
            subject: String? = nil,
            durationMs: UInt64? = nil,
            usage: Usage? = nil
        ) {
            self.kind = kind
            self.description = description
            self.subject = subject
            self.durationMs = durationMs
            self.usage = usage
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? ""
            description = try? container.decodeIfPresent(String.self, forKey: .description)
            subject = try? container.decodeIfPresent(String.self, forKey: .subject)
            durationMs = try? container.decodeIfPresent(UInt64.self, forKey: .durationMs)
            usage = try? container.decodeIfPresent(Usage.self, forKey: .usage)
        }
    }

    enum AgentLivenessRawStatus: String, Equatable, Sendable, Decodable {
        case running
        case stopped
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = AgentLivenessRawStatus(rawValue: raw) ?? .unknown
        }
    }

    /// Evaluated liveness state for D-199 `notice(kind: "status")` items.
    enum AgentLivenessState: Equatable, Sendable {
        case running(updatedAt: UInt64)
        case stale(updatedAt: UInt64)
        case stopped(updatedAt: UInt64)

        var updatedAt: UInt64 {
            switch self {
            case .running(let ts), .stale(let ts), .stopped(let ts): ts
            }
        }
    }

    struct NoticeLiveness: Equatable, Sendable, Decodable {
        /// Clock-skew + relay delivery grace added to `heartbeatSecs` before
        /// treating a `"running"` heartbeat as stale (D-199).
        static let defaultStaleGraceSeconds: UInt64 = 120

        let status: AgentLivenessRawStatus
        let updatedAt: UInt64
        let heartbeatSecs: UInt64

        enum CodingKeys: String, CodingKey {
            case status
            case updatedAt = "updated_at"
            case heartbeatSecs = "heartbeat_secs"
        }

        init(status: AgentLivenessRawStatus, updatedAt: UInt64, heartbeatSecs: UInt64) {
            self.status = status
            self.updatedAt = updatedAt
            self.heartbeatSecs = heartbeatSecs
        }

        func evaluatedState(
            nowUnixSeconds: UInt64,
            graceSeconds: UInt64 = Self.defaultStaleGraceSeconds
        ) -> AgentLivenessState {
            switch status {
            case .stopped:
                return .stopped(updatedAt: updatedAt)
            case .running:
                let (threshold, overflow) = heartbeatSecs.addingReportingOverflow(graceSeconds)
                let limit = overflow ? UInt64.max : threshold
                if nowUnixSeconds > updatedAt, (nowUnixSeconds - updatedAt) > limit {
                    return .stale(updatedAt: updatedAt)
                }
                return .running(updatedAt: updatedAt)
            case .unknown:
                return .stale(updatedAt: updatedAt)
            }
        }
    }

    struct Notice: Equatable, Sendable, Decodable {
        let kind: String
        let durationMs: UInt64?
        let reason: String?
        let liveness: NoticeLiveness?

        enum CodingKeys: String, CodingKey {
            case kind
            case durationMs = "duration_ms"
            case reason
            case liveness
        }

        init(kind: String, durationMs: UInt64? = nil, reason: String? = nil, liveness: NoticeLiveness? = nil) {
            self.kind = kind
            self.durationMs = durationMs
            self.reason = reason
            self.liveness = liveness
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? ""
            durationMs = try? container.decodeIfPresent(UInt64.self, forKey: .durationMs)
            reason = try? container.decodeIfPresent(String.self, forKey: .reason)
            liveness = try? container.decodeIfPresent(NoticeLiveness.self, forKey: .liveness)
        }
    }

    struct ErrorBody: Equatable, Sendable, Decodable {
        let request: String?
        let code: Int64?
        let willRetry: Bool?

        enum CodingKeys: String, CodingKey {
            case request, code
            case willRetry = "will_retry"
        }

        init(request: String? = nil, code: Int64? = nil, willRetry: Bool? = nil) {
            self.request = request
            self.code = code
            self.willRetry = willRetry
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            request = try? container.decodeIfPresent(String.self, forKey: .request)
            code = try? container.decodeIfPresent(Int64.self, forKey: .code)
            willRetry = try? container.decodeIfPresent(Bool.self, forKey: .willRetry)
        }
    }

    struct SessionSetting: Equatable, Sendable, Decodable, Identifiable {
        struct OptionPresentation: Equatable, Sendable {
            let rawValue: String
            let primaryLabel: String
            let parametersSubtitle: String?
        }

        let id: String
        let label: String
        let value: String?
        let options: [String]?
        let optionLabels: [String: String]
        let approve: Bool

        enum CodingKeys: String, CodingKey {
            case id, label, value, options
            case optionLabels = "option_labels"
            case approve
        }

        init(
            id: String,
            label: String,
            value: String? = nil,
            options: [String]? = nil,
            optionLabels: [String: String] = [:],
            approve: Bool = false
        ) {
            self.id = id
            self.label = label
            self.value = value
            self.options = options
            self.optionLabels = optionLabels
            self.approve = approve
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            label = try container.decode(String.self, forKey: .label)
            value = try? container.decodeIfPresent(String.self, forKey: .value)
            options = try? container.decodeIfPresent([String].self, forKey: .options)
            optionLabels = (try? container.decodeIfPresent(LossyStringDictionary.self, forKey: .optionLabels))?.values ?? [:]
            approve = (try? container.decodeIfPresent(Bool.self, forKey: .approve)) ?? false
        }

        /// Display label for a raw wire value (`option_labels[rawValue] ?? rawValue`, D-201).
        func displayLabel(for rawValue: String) -> String {
            if let mapped = optionLabels[rawValue],
               let cleaned = ContentSanitizer.compactSingleLine(mapped, maxLength: 80),
               !cleaned.isEmpty {
                return cleaned
            }
            return rawValue
        }

        /// Splits an option value into a primary display label and optional formatted
        /// secondary parameter subtitle for Cursor-style `name[k=v,k2=v2]` suffixes.
        func optionPresentation(for rawValue: String) -> OptionPresentation {
            let bracketed = Self.parseBracketedParameters(from: rawValue)
            if let mapped = optionLabels[rawValue],
               let cleaned = ContentSanitizer.compactSingleLine(mapped, maxLength: 80),
               !cleaned.isEmpty {
                return OptionPresentation(
                    rawValue: rawValue,
                    primaryLabel: cleaned,
                    parametersSubtitle: bracketed?.parametersSubtitle
                )
            }
            if let bracketed {
                return OptionPresentation(
                    rawValue: rawValue,
                    primaryLabel: bracketed.baseName,
                    parametersSubtitle: bracketed.parametersSubtitle
                )
            }
            return OptionPresentation(
                rawValue: rawValue,
                primaryLabel: rawValue,
                parametersSubtitle: nil
            )
        }

        /// True when the option picker benefits from a dedicated list view (many options
        /// or bracketed parameter variants sharing display labels).
        var prefersDetailedOptionPicker: Bool {
            guard let options, !options.isEmpty else { return false }
            if options.count > 6 { return true }
            return options.contains { optionPresentation(for: $0).parametersSubtitle != nil }
        }

        private static func parseBracketedParameters(
            from rawValue: String
        ) -> (baseName: String, parametersSubtitle: String?)? {
            guard rawValue.hasSuffix("]"),
                  let openIndex = rawValue.lastIndex(of: "["),
                  openIndex > rawValue.startIndex
            else { return nil }
            let base = String(rawValue[..<openIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return nil }
            let innerStart = rawValue.index(after: openIndex)
            let innerEnd = rawValue.index(before: rawValue.endIndex)
            let inner = String(rawValue[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else {
                // Empty brackets like `default[]` have no parameter subtitle.
                return (base, nil)
            }
            let formattedTokens: [String] = inner
                .split(separator: ",")
                .compactMap { part -> String? in
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    guard let eq = trimmed.firstIndex(of: "=") else { return trimmed }
                    let rawKey = trimmed[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawVal = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawKey.isEmpty, !rawVal.isEmpty else { return trimmed }
                    let prettyKey = rawKey.replacingOccurrences(of: "_", with: " ")
                    if rawVal.lowercased() == "true" {
                        return prettyKey
                    }
                    return "\(prettyKey): \(rawVal)"
                }
            let subtitle = formattedTokens.isEmpty ? nil : formattedTokens.joined(separator: " · ")
            return (base, subtitle)
        }
    }

    struct SessionAction: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let label: String
        let description: String?
    }

    struct SessionCommand: Equatable, Sendable, Decodable, Identifiable {
        let name: String
        let description: String?
        let hint: String

        var id: String { name }

        enum CodingKeys: String, CodingKey {
            case name, description, hint
        }

        init(name: String, description: String? = nil, hint: String = "") {
            self.name = name
            self.description = description
            self.hint = hint
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            description = try? container.decodeIfPresent(String.self, forKey: .description)
            hint = (try? container.decodeIfPresent(String.self, forKey: .hint)) ?? ""
        }
    }

    /// Who holds a right (`prompt` or `approve`) in a chat's `session` item (D-176).
    /// Informational only — the agent always enforces rights itself (D-182).
    enum SessionRightHolders: Equatable, Sendable, Decodable {
        case everyone
        case members([String])
        case unknown

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let str = try? single.decode(String.self) {
                self = str == "everyone" ? .everyone : .unknown
                return
            }
            if let list = try? single.decode([String].self) {
                self = .members(list.map { $0.lowercased() })
                return
            }
            self = .unknown
        }

        func includes(accountIdHex: String?) -> Bool? {
            switch self {
            case .everyone:
                return true
            case .members(let keys):
                guard let accountIdHex, !accountIdHex.isEmpty else { return false }
                let needle = accountIdHex.lowercased()
                return keys.contains { $0.lowercased() == needle }
            case .unknown:
                return nil
            }
        }
    }

    struct SessionRights: Equatable, Sendable, Decodable {
        let prompt: SessionRightHolders?
        let approve: SessionRightHolders?

        init(prompt: SessionRightHolders? = nil, approve: SessionRightHolders? = nil) {
            self.prompt = prompt
            self.approve = approve
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            prompt = try? container.decodeIfPresent(SessionRightHolders.self, forKey: .prompt)
            approve = try? container.decodeIfPresent(SessionRightHolders.self, forKey: .approve)
        }

        enum CodingKeys: String, CodingKey {
            case prompt, approve
        }
    }

    enum MidTurnBehavior: String, Equatable, Sendable, Decodable {
        case fold
        case restart
        case queue
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = MidTurnBehavior(rawValue: raw) ?? .unknown
        }
    }

    enum FilesInCapability: String, Equatable, Sendable, Decodable {
        case none
        case images
        case any
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = FilesInCapability(rawValue: raw) ?? .unknown
        }
    }

    /// Driver capabilities published on every `session` item (D-196).
    struct SessionCapabilities: Equatable, Sendable, Decodable {
        let interrupt: Bool?
        let midTurn: MidTurnBehavior?
        let filesIn: FilesInCapability?

        enum CodingKeys: String, CodingKey {
            case interrupt
            case midTurn = "mid_turn"
            case filesIn = "files_in"
        }

        init(interrupt: Bool? = nil, midTurn: MidTurnBehavior? = nil, filesIn: FilesInCapability? = nil) {
            self.interrupt = interrupt
            self.midTurn = midTurn
            self.filesIn = filesIn
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            interrupt = try? container.decodeIfPresent(Bool.self, forKey: .interrupt)
            midTurn = try? container.decodeIfPresent(MidTurnBehavior.self, forKey: .midTurn)
            filesIn = try? container.decodeIfPresent(FilesInCapability.self, forKey: .filesIn)
        }
    }

    /// Context window fill reported on `session` items (D-198).
    struct SessionContext: Equatable, Sendable, Decodable {
        let used: UInt64
        let size: UInt64

        var fraction: Double {
            guard size > 0 else { return 0 }
            return min(1.0, max(0.0, Double(used) / Double(size)))
        }

        var percentage: Int {
            guard size > 0 else { return 0 }
            return Int((fraction * 100.0).rounded())
        }
    }

    struct Session: Equatable, Sendable, Decodable {
        static let permissionSettingIds: Set<String> = ["prompt", "approve"]

        let harnessVersion: String
        let settings: [SessionSetting]
        let actions: [SessionAction]
        let commands: [SessionCommand]
        let title: String?
        let rights: SessionRights?
        let label: String?
        let owner: String?
        let capabilities: SessionCapabilities?
        let context: SessionContext?

        enum CodingKeys: String, CodingKey {
            case harnessVersion = "harness_version"
            case settings, actions, commands, title, rights, label, owner, capabilities, context
        }

        init(
            harnessVersion: String = "",
            settings: [SessionSetting] = [],
            actions: [SessionAction] = [],
            commands: [SessionCommand] = [],
            title: String? = nil,
            rights: SessionRights? = nil,
            label: String? = nil,
            owner: String? = nil,
            capabilities: SessionCapabilities? = nil,
            context: SessionContext? = nil
        ) {
            self.harnessVersion = harnessVersion
            self.settings = settings
            self.actions = actions
            self.commands = commands
            self.title = title
            self.rights = rights
            self.label = label
            self.owner = owner
            self.capabilities = capabilities
            self.context = context
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            harnessVersion = (try? container.decodeIfPresent(String.self, forKey: .harnessVersion)) ?? ""
            settings = (try? container.decodeIfPresent(LossyDecodableArray<SessionSetting>.self, forKey: .settings))?.elements ?? []
            actions = (try? container.decodeIfPresent(LossyDecodableArray<SessionAction>.self, forKey: .actions))?.elements ?? []
            commands = (try? container.decodeIfPresent(LossyDecodableArray<SessionCommand>.self, forKey: .commands))?.elements ?? []
            title = try? container.decodeIfPresent(String.self, forKey: .title)
            rights = try? container.decodeIfPresent(SessionRights.self, forKey: .rights)
            label = try? container.decodeIfPresent(String.self, forKey: .label)
            owner = try? container.decodeIfPresent(String.self, forKey: .owner)
            capabilities = try? container.decodeIfPresent(SessionCapabilities.self, forKey: .capabilities)
            if let decodedContext = try? container.decodeIfPresent(SessionContext.self, forKey: .context),
               decodedContext.size > 0 {
                context = decodedContext
            } else {
                context = nil
            }
        }

        /// Core-owned per-chat rights override settings (`prompt` / `approve`, D-200).
        var permissionSettings: [SessionSetting] {
            settings.filter { Self.permissionSettingIds.contains($0.id) }
        }

        /// Harness/workspace settings (model, mode, folder, sandbox, etc.).
        var harnessSettings: [SessionSetting] {
            settings.filter { !Self.permissionSettingIds.contains($0.id) }
        }

        /// Current model label if the session advertises a `model` setting with a value,
        /// resolving `option_labels` (D-201) and omitting bracketed parameter suffixes.
        var modelSummary: String? {
            guard let setting = settings.first(where: { $0.id == "model" }),
                  let raw = setting.value,
                  !raw.isEmpty
            else { return nil }
            let primary = setting.optionPresentation(for: raw).primaryLabel
            let cleaned = ContentSanitizer.compactSingleLine(primary, maxLength: 60)
            return cleaned?.isEmpty == false ? cleaned : nil
        }

        /// Secondary formatted parameter summary for Cursor-style model values (e.g. `context: 256k · fast`).
        var modelParametersSubtitle: String? {
            guard let setting = settings.first(where: { $0.id == "model" }),
                  let raw = setting.value,
                  !raw.isEmpty
            else { return nil }
            return setting.optionPresentation(for: raw).parametersSubtitle
        }

        /// Whether Stop should be offered for this agent (defaults true when `capabilities` is absent).
        var canInterrupt: Bool {
            capabilities?.interrupt != false
        }
    }

    private struct Envelope: Decodable {
        let type: String
    }

    private struct TypedEnvelope<T: Decodable>: Decodable {
        let type: String
        let body: T
    }

    /// Cap raw JSON decode to MDK's 64 KB agent-event ceiling so hostile inputs
    /// never stall the MainActor.
    static let maxFieldsJsonBytes = 64 * 1024

    static func parse(fieldsJson: String, expectedType: String) -> AgentItemBody {
        guard fieldsJson.utf8.count <= maxFieldsJsonBytes,
              let data = fieldsJson.data(using: .utf8)
        else { return .unknown }
        let decoder = JSONDecoder()
        let wireType = (try? decoder.decode(Envelope.self, from: data))?.type ?? expectedType
        switch wireType {
        case "turn":
            guard let env = try? decoder.decode(TypedEnvelope<Turn>.self, from: data) else { return .unknown }
            return .turn(env.body)
        case "message":
            guard let env = try? decoder.decode(TypedEnvelope<Message>.self, from: data) else { return .unknown }
            return .message(env.body)
        case "reasoning":
            return .reasoning
        case "tool":
            guard let env = try? decoder.decode(TypedEnvelope<Tool>.self, from: data) else { return .unknown }
            return .tool(env.body)
        case "approval":
            guard let env = try? decoder.decode(TypedEnvelope<Approval>.self, from: data) else { return .unknown }
            return .approval(env.body)
        case "question":
            guard let env = try? decoder.decode(TypedEnvelope<Question>.self, from: data) else { return .unknown }
            return .question(env.body)
        case "plan":
            guard let env = try? decoder.decode(TypedEnvelope<Plan>.self, from: data) else { return .unknown }
            return .plan(env.body)
        case "task":
            guard let env = try? decoder.decode(TypedEnvelope<TaskBody>.self, from: data) else { return .unknown }
            return .task(env.body)
        case "notice":
            guard let env = try? decoder.decode(TypedEnvelope<Notice>.self, from: data) else { return .unknown }
            return .notice(env.body)
        case "error":
            guard let env = try? decoder.decode(TypedEnvelope<ErrorBody>.self, from: data) else { return .unknown }
            return .error(env.body)
        case "session":
            guard let env = try? decoder.decode(TypedEnvelope<Session>.self, from: data) else { return .unknown }
            return .session(env.body)
        default:
            return .unknown
        }
    }
}

/// Arbitrary JSON value decoder for `tool.input` pretty-printing.
private nonisolated enum JSONAnyValue: Equatable, Sendable, Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONAnyValue])
    case array([JSONAnyValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONAnyValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: JSONAnyValue].self) {
            self = .object(dict)
        } else {
            self = .null
        }
    }

    var foundationObject: Any {
        switch self {
        case .string(let s): s
        case .number(let n): n
        case .bool(let b): b
        case .null: NSNull()
        case .array(let a): a.map(\.foundationObject)
        case .object(let d): d.mapValues(\.foundationObject)
        }
    }

    var prettyPrinted: String? {
        if case .string(let s) = self { return s }
        let obj = foundationObject
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return nil }
        return str
    }
}

// MARK: - Kind 1202 Request Builder

nonisolated struct AgentQuestionReplyPayload: Equatable, Sendable, Encodable {
    let question: String
    let options: [String]
    let text: String?

    enum CodingKeys: String, CodingKey {
        case question, options, text
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(question, forKey: .question)
        try container.encode(options, forKey: .options)
        if let text {
            try container.encode(text, forKey: .text)
        }
    }
}

nonisolated struct AgentRequestPayload: Equatable, Sendable {
    let kind: UInt64
    let tags: [[String]]
    let content: String

    /// The target agent account key named by this kind-1202 request's single `p` tag.
    var targetAgentPubkeyHex: String? {
        var found: String?
        for tag in tags where tag.first == "p" {
            if found != nil { return nil }
            guard tag.count > 1, !tag[1].isEmpty else { return nil }
            found = tag[1].lowercased()
        }
        return found
    }

    /// The optional target item event id named by this kind-1202 request's single `e` tag.
    var targetEventIdHex: String? {
        var found: String?
        for tag in tags where tag.first == "e" {
            if found != nil { return nil }
            guard tag.count > 1, !tag[1].isEmpty else { return nil }
            found = tag[1].lowercased()
        }
        return found
    }

    /// The `"action"` field inside this kind-1202 request's `"details"` tag JSON.
    var actionName: String? {
        struct ActionOnly: Decodable { let action: String }
        for tag in tags where tag.first == "details" {
            guard tag.count > 1, let data = tag[1].data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(ActionOnly.self, from: data)
            else { continue }
            return parsed.action
        }
        return nil
    }
}

/// Sender-scoped settlement key: per `features/agents-in-chats.md`, a request is
/// settled only by an accepted event from the agent the request was for.
nonisolated struct AgentSettledEventKey: Hashable, Sendable {
    let agentPubkeyHex: String
    let requestEventIdHex: String

    init(agentPubkeyHex: String, requestEventIdHex: String) {
        self.agentPubkeyHex = agentPubkeyHex.lowercased()
        self.requestEventIdHex = requestEventIdHex.lowercased()
    }
}

/// Builds kind 1202 answer & control events per `docs/design/agent-kinds.md` and `carrier.rs`.
nonisolated enum AgentRequestBuilder {
    static let requestKind: UInt64 = MessageSemantics.kindAgentOperation // 1202

    static func approvalChoice(
        agentPubkeyHex: String,
        targetEventIdHex: String,
        choiceId: String,
        choiceLabel: String
    ) -> AgentRequestPayload {
        let details = encodeJSON(ChoiceDetails(action: "choice", choice: choiceId))
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: choiceLabel
        )
    }

    static func questionAnswers(
        agentPubkeyHex: String,
        targetEventIdHex: String,
        answers: [AgentQuestionReplyPayload],
        containsSecret: Bool,
        nonSecretSummary: String? = nil
    ) -> AgentRequestPayload {
        let details = encodeJSON(QuestionsDetails(action: "questions", questions: answers))
        // D-041: never place a secret answer in the plain content field.
        let content: String
        if containsSecret {
            content = "Answered"
        } else if let summary = nonSecretSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            content = summary
        } else {
            content = "Answered"
        }
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: content
        )
    }

    static func interrupt(
        agentPubkeyHex: String,
        targetEventIdHex: String?
    ) -> AgentRequestPayload {
        let details = encodeJSON(ActionOnlyDetails(action: "interrupt"))
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: "Stop"
        )
    }

    static func newSession(
        agentPubkeyHex: String,
        targetEventIdHex: String? = nil
    ) -> AgentRequestPayload {
        let details = encodeJSON(ActionOnlyDetails(action: "new_session"))
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: "New session"
        )
    }

    static func setSetting(
        agentPubkeyHex: String,
        settingId: String,
        value: String,
        label: String? = nil,
        valueDisplayLabel: String? = nil,
        targetEventIdHex: String? = nil
    ) -> AgentRequestPayload {
        // D-201: `details.value` always carries the raw wire string from `options`,
        // never the display label.
        let details = encodeJSON(SetDetails(action: "set", setting: settingId, value: value))
        let displayName = label ?? settingId
        let displayVal = (valueDisplayLabel?.isEmpty == false ? valueDisplayLabel : nil) ?? value
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: "\(displayName): \(displayVal)"
        )
    }

    static func ownAction(
        agentPubkeyHex: String,
        actionId: String,
        label: String,
        targetEventIdHex: String? = nil
    ) -> AgentRequestPayload {
        let details = encodeJSON(OwnDetails(action: "own", id: actionId))
        return build(
            agentPubkeyHex: agentPubkeyHex,
            targetEventIdHex: targetEventIdHex,
            detailsJson: details,
            content: label
        )
    }

    private static func build(
        agentPubkeyHex: String,
        targetEventIdHex: String?,
        detailsJson: String,
        content: String
    ) -> AgentRequestPayload {
        var tags: [[String]] = [
            ["p", agentPubkeyHex],
            ["details", detailsJson],
        ]
        if let targetEventIdHex, !targetEventIdHex.isEmpty {
            tags.append(["e", targetEventIdHex])
        }
        return AgentRequestPayload(kind: requestKind, tags: tags, content: content)
    }

    private struct ChoiceDetails: Encodable {
        let action: String
        let choice: String
    }

    private struct QuestionsDetails: Encodable {
        let action: String
        let questions: [AgentQuestionReplyPayload]
    }

    private struct ActionOnlyDetails: Encodable {
        let action: String
    }

    private struct SetDetails: Encodable {
        let action: String
        let setting: String
        let value: String
    }

    private struct OwnDetails: Encodable {
        let action: String
        let id: String
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}

// MARK: - Secret Question Privacy Policy (D-041)

nonisolated enum AgentQuestionPrivacyPolicy {
    /// A secret question can only be answered from the chat when the chat has
    /// exactly two members (the person and the agent). When member count is
    /// unknown (<= 0) or > 2, fail safe and direct the user to the terminal.
    static func canAnswerSecretQuestionInChat(memberCount: Int) -> Bool {
        memberCount == 2
    }
}

// MARK: - Formatting helpers

nonisolated enum AgentItemFormatting {
    static func durationString(milliseconds: UInt64) -> String {
        if milliseconds < 1_000 {
            return "\(milliseconds)ms"
        }
        let totalSeconds = Double(milliseconds) / 1_000.0
        if totalSeconds < 60 {
            return String(format: "%.1fs", totalSeconds)
        }
        let minutes = Int(totalSeconds) / 60
        let seconds = Int(totalSeconds) % 60
        return "\(minutes)m \(seconds)s"
    }

    static func elapsedString(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped)s"
        }
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let rem = clamped % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m \(rem)s"
    }

    static func tokenCountString(_ count: UInt64) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    static func stateLabel(_ state: AgentItemStateFfi) -> String {
        switch state {
        case .running: L10n.string("Running")
        case .waiting: L10n.string("Waiting")
        case .done: L10n.string("Done")
        case .failed: L10n.string("Failed")
        case .declined: L10n.string("Declined")
        case .cancelled: L10n.string("Cancelled")
        }
    }
}

// MARK: - Subagent Thread Partitioning

/// Summary of one subagent `task` row's thread contents.
nonisolated struct AgentSubagentThreadSummary: Equatable, Sendable {
    let taskMessageIdHex: String
    /// Total rows (items + words) belonging to this subagent's thread tree.
    let totalEntryCount: Int
    /// Direct child message ids belonging to this task's thread view (including nested tasks).
    let directChildMessageIds: [String]
    /// Any waiting approval or question anywhere inside this subagent's subtree.
    let waitingInteractions: [AgentItemProjection]
}

/// Pure projection that partitions loaded timeline records into subagent threads
/// rooted at `task` items (`body.kind == "subagent"`), supporting arbitrary nesting
/// per `docs/design/subagents.md`.
nonisolated struct AgentSubagentThreadIndex: Equatable, Sendable {
    /// Message IDs that belong inside a loaded subagent `task` thread and should
    /// therefore be hidden from the main chat timeline (they appear inside the thread).
    let hiddenFromMainTimeline: Set<String>
    /// Thread summary keyed by each subagent `task` item's `messageIdHex`.
    let summariesByTaskMessageId: [String: AgentSubagentThreadSummary]
    /// Immediate parent subagent `task` message ID for nested subagent tasks.
    let parentTaskByTaskMessageId: [String: String]

    static let empty = AgentSubagentThreadIndex(
        hiddenFromMainTimeline: [],
        summariesByTaskMessageId: [:],
        parentTaskByTaskMessageId: [:]
    )

    /// Ordered display path from the top-level subagent down to `taskMessageIdHex`
    /// (e.g. `["Update tests", "Find fixtures"]`), per `docs/design/subagents.md`.
    func pathLabels(
        forTaskMessageId taskMessageIdHex: String,
        projectionsByMessageId: [String: AgentItemProjection]
    ) -> [String] {
        var reversed: [String] = []
        var current: String? = taskMessageIdHex
        var visited: Set<String> = []
        var depth = 0
        while let id = current, depth < 16 {
            depth += 1
            guard !visited.contains(id) else { break }
            visited.insert(id)
            if let proj = projectionsByMessageId[id] {
                reversed.append(proj.subagentTaskLabel)
            }
            current = parentTaskByTaskMessageId[id]
        }
        return reversed.reversed()
    }

    static func build(
        orderedMessageIds: [String],
        agentItemsByMessageId: [String: AgentItemProjection],
        threadRefByMessageId: [String: TimelineThreadRefFfi],
        senderByMessageId: [String: String],
        blockedSenders: Set<String> = [],
        deletedMessageIds: Set<String> = []
    ) -> AgentSubagentThreadIndex {
        func isBlocked(_ sender: String) -> Bool {
            !blockedSenders.isEmpty && blockedSenders.contains(sender.lowercased())
        }
        // 1. Identify all loaded subagent `task` items.
        var subagentTaskIds: Set<String> = []
        var taskMessageIdBySenderAndItemId: [String: String] = [:]
        for messageId in orderedMessageIds {
            guard let projection = agentItemsByMessageId[messageId],
                  projection.isSubagentTask,
                  !isBlocked(projection.sender)
            else { continue }
            subagentTaskIds.insert(messageId)
            taskMessageIdBySenderAndItemId["\(projection.sender)|\(projection.item.itemId)"] = messageId
        }
        guard !subagentTaskIds.isEmpty else { return .empty }

        // 2. For every message, determine which immediate subagent `task` owns it (if any).
        //    Follows `docs/design/subagents.md`:
        //    - If the row has a `subagent` tag naming a loaded task of the same sender, use it.
        //    - Else walk `thread.parentMessageIdHex` up to the nearest loaded subagent task,
        //      falling back to `thread.rootMessageIdHex` if it is a loaded subagent task.
        var directParentTaskByMessageId: [String: String] = [:]
        var rootTaskByMessageId: [String: String] = [:]

        func resolveParentTask(for messageId: String) -> String? {
            if let cached = directParentTaskByMessageId[messageId] { return cached }
            // Check `subagent` tag on agent items first (handles edits whose `e` is target, not parent).
            if let projection = agentItemsByMessageId[messageId],
               let subTag = projection.subagentTag,
               let ownerTask = taskMessageIdBySenderAndItemId["\(projection.sender)|\(subTag)"],
               ownerTask != messageId {
                return ownerTask
            }
            guard let thread = threadRefByMessageId[messageId] else { return nil }
            // Walk parent chain (bounded to avoid cycles from malformed data).
            var current: String? = thread.parentMessageIdHex
            var visited: Set<String> = [messageId]
            var steps = 0
            while let candidate = current, steps < 32 {
                steps += 1
                if subagentTaskIds.contains(candidate) {
                    return candidate
                }
                if visited.contains(candidate) { break }
                visited.insert(candidate)
                current = threadRefByMessageId[candidate]?.parentMessageIdHex
            }
            if subagentTaskIds.contains(thread.rootMessageIdHex), thread.rootMessageIdHex != messageId {
                return thread.rootMessageIdHex
            }
            return nil
        }

        for messageId in orderedMessageIds {
            if let ownerTask = resolveParentTask(for: messageId) {
                directParentTaskByMessageId[messageId] = ownerTask
                if let root = threadRefByMessageId[messageId]?.rootMessageIdHex, subagentTaskIds.contains(root) {
                    rootTaskByMessageId[messageId] = root
                } else {
                    rootTaskByMessageId[messageId] = ownerTask
                }
            }
        }

        // 3. Collect direct children, total subtree counts, and waiting interactions
        //    propagated up every ancestor task (so a waiting approval in a nested
        //    subagent also surfaces on the top-level subagent row in the main chat).
        var directChildren: [String: [String]] = [:]
        var subtreeCounts: [String: Int] = [:]
        var waitingByTask: [String: [AgentItemProjection]] = [:]
        var hiddenFromMain: Set<String> = []

        for messageId in orderedMessageIds {
            guard let ownerTask = directParentTaskByMessageId[messageId] else { continue }
            hiddenFromMain.insert(messageId)
            if let sender = senderByMessageId[messageId], isBlocked(sender) {
                continue
            }
            directChildren[ownerTask, default: []].append(messageId)

            let waitingProjection: AgentItemProjection? = {
                guard !deletedMessageIds.contains(messageId),
                      let proj = agentItemsByMessageId[messageId],
                      proj.isWaitingInteraction
                else { return nil }
                return proj
            }()

            // Walk ancestor task chain so counts & waiting approvals bubble up.
            var ancestor: String? = ownerTask
            var visited: Set<String> = []
            var depth = 0
            while let taskId = ancestor, depth < 16 {
                depth += 1
                if visited.contains(taskId) { break }
                visited.insert(taskId)
                subtreeCounts[taskId, default: 0] += 1
                if let waitingProjection {
                    waitingByTask[taskId, default: []].append(waitingProjection)
                }
                ancestor = directParentTaskByMessageId[taskId]
            }
        }

        var summaries: [String: AgentSubagentThreadSummary] = [:]
        for taskId in subagentTaskIds {
            summaries[taskId] = AgentSubagentThreadSummary(
                taskMessageIdHex: taskId,
                totalEntryCount: subtreeCounts[taskId] ?? 0,
                directChildMessageIds: directChildren[taskId] ?? [],
                waitingInteractions: waitingByTask[taskId] ?? []
            )
        }

        var parentTaskByTask: [String: String] = [:]
        for taskId in subagentTaskIds {
            if let parent = directParentTaskByMessageId[taskId] {
                parentTaskByTask[taskId] = parent
            }
        }

        return AgentSubagentThreadIndex(
            hiddenFromMainTimeline: hiddenFromMain,
            summariesByTaskMessageId: summaries,
            parentTaskByTaskMessageId: parentTaskByTask
        )
    }
}

// MARK: - Main Transcript Filtering & Turn Grouping

/// Identifies a turn scoped to one agent sender.
nonisolated struct AgentTurnKey: Hashable, Sendable {
    let sender: String
    let turnId: String

    init(sender: String, turnId: String) {
        self.sender = sender.lowercased()
        self.turnId = turnId
    }
}

/// Pure main-transcript filter & turn-grouping index matching Mac parity:
/// - Hides `notice(kind: "status")` liveness heartbeats (surfaced in bottom activity bar).
/// - Hides top-level non-failed `turn` items (`running`/`done`/`cancelled`/`declined`),
///   keeping `failed` turns visible because they need attention.
/// - Hides all top-level `session` items (both join-time `done` and active `running`),
///   since session controls live in the bottom activity bar's session sheet.
/// - Groups kind-9 agent words and kind-1201 items by their single-valued `turn` tag.
nonisolated struct AgentTranscriptFilter: Equatable, Sendable {
    /// Message IDs suppressed from the main chat timeline (not including subagent
    /// thread children, which live in `AgentSubagentThreadIndex.hiddenFromMainTimeline`).
    let hiddenFromMainTimeline: Set<String>
    /// Liveness `notice(kind: "status")` message IDs.
    let livenessStatusMessageIds: Set<String>
    /// Non-failed top-level `turn` message IDs.
    let hiddenTurnMessageIds: Set<String>
    /// Top-level `session` message IDs.
    let hiddenSessionMessageIds: Set<String>
    /// All observed `session` first-event IDs grouped by lowercased agent pubkey.
    let sessionMessageIdsByAgent: [String: Set<String>]
    /// Maps any kind-1201 item or kind-9 word to its validated single `turn` tag.
    let turnIdByMessageId: [String: String]
    /// Ordered message IDs belonging to each `(sender, turnId)`.
    let messageIdsByTurnKey: [AgentTurnKey: [String]]

    static let empty = AgentTranscriptFilter(
        hiddenFromMainTimeline: [],
        livenessStatusMessageIds: [],
        hiddenTurnMessageIds: [],
        hiddenSessionMessageIds: [],
        sessionMessageIdsByAgent: [:],
        turnIdByMessageId: [:],
        messageIdsByTurnKey: [:]
    )

    static func build(
        orderedMessageIds: [String],
        agentItemsByMessageId: [String: AgentItemProjection],
        messageById: [String: AppMessageRecordFfi],
        hiddenBySubagentThreads: Set<String>,
        deletedMessageIds: Set<String> = [],
        blockedSenders: Set<String> = []
    ) -> AgentTranscriptFilter {
        func isBlocked(_ sender: String) -> Bool {
            !blockedSenders.isEmpty && blockedSenders.contains(sender.lowercased())
        }

        var livenessIds: Set<String> = []
        var hiddenTurns: Set<String> = []
        var hiddenSessions: Set<String> = []
        var sessionsByAgent: [String: Set<String>] = [:]
        var turnIdByMessage: [String: String] = [:]
        var messageIdsByTurn: [AgentTurnKey: [String]] = [:]

        for messageId in orderedMessageIds {
            guard !hiddenBySubagentThreads.contains(messageId),
                  !deletedMessageIds.contains(messageId)
            else { continue }

            if let projection = agentItemsByMessageId[messageId] {
                guard !isBlocked(projection.sender) else { continue }

                if let turnId = projection.item.turn, !turnId.isEmpty {
                    turnIdByMessage[messageId] = turnId
                    let key = AgentTurnKey(sender: projection.sender, turnId: turnId)
                    messageIdsByTurn[key, default: []].append(messageId)
                }

                if projection.isLivenessStatusNotice {
                    livenessIds.insert(messageId)
                } else if case .session = projection.body {
                    hiddenSessions.insert(messageId)
                    sessionsByAgent[projection.sender.lowercased(), default: []].insert(messageId.lowercased())
                } else if case .turn = projection.body, projection.item.state != .failed {
                    hiddenTurns.insert(messageId)
                }
            } else if let record = messageById[messageId],
                      record.kind == MessageSemantics.kindChat,
                      !isBlocked(record.sender),
                      let turnId = MessageSemantics.agentTurnId(in: record.tags) {
                turnIdByMessage[messageId] = turnId
                let key = AgentTurnKey(sender: record.sender, turnId: turnId)
                messageIdsByTurn[key, default: []].append(messageId)
            }
        }

        let hidden = livenessIds.union(hiddenTurns).union(hiddenSessions)
        return AgentTranscriptFilter(
            hiddenFromMainTimeline: hidden,
            livenessStatusMessageIds: livenessIds,
            hiddenTurnMessageIds: hiddenTurns,
            hiddenSessionMessageIds: hiddenSessions,
            sessionMessageIdsByAgent: sessionsByAgent,
            turnIdByMessageId: turnIdByMessage,
            messageIdsByTurnKey: messageIdsByTurn
        )
    }
}

// MARK: - Per-Agent Chat Participant Projection

/// One running subagent task entry (at any nesting depth).
nonisolated struct AgentActiveSubagent: Equatable, Sendable, Identifiable {
    let task: AgentItemProjection
    let pathLabels: [String]
    let startedAt: UInt64
    let lastUpdatedAt: UInt64
    let entryCount: Int
    let waitingInteractions: [AgentItemProjection]

    var id: String { task.messageIdHex }
}

/// One waiting approval or question requiring attention, either in the main chat
/// or lifted from inside a subagent thread.
nonisolated struct AgentWaitingInteraction: Equatable, Sendable, Identifiable {
    let item: AgentItemProjection
    let parentSubagentTask: AgentItemProjection?

    var id: String { item.messageIdHex }
}

/// Aggregated state for one agent participant in a conversation, supporting
/// multi-agent group chats cleanly.
nonisolated struct AgentChatParticipant: Equatable, Sendable, Identifiable {
    let agentAccountIdHex: String
    let session: AgentItemProjection?
    let sessionRequests: [AgentInteractionStore.PendingRequest]
    let runningTurn: AgentItemProjection?
    let runningTurnRequests: [AgentInteractionStore.PendingRequest]
    let livenessNotice: AgentItemProjection?
    let activeSubagents: [AgentActiveSubagent]
    let waitingInteractions: [AgentWaitingInteraction]

    var id: String { agentAccountIdHex.lowercased() }

    /// Defaults to `true` when `session.capabilities` is absent (D-196).
    var canInterrupt: Bool {
        session?.sessionBody?.canInterrupt ?? true
    }

    var midTurnBehavior: AgentItemBody.MidTurnBehavior? {
        session?.sessionBody?.capabilities?.midTurn
    }

    var filesInCapability: AgentItemBody.FilesInCapability? {
        session?.sessionBody?.capabilities?.filesIn
    }

    var context: AgentItemBody.SessionContext? {
        session?.sessionBody?.context
    }

    var modelName: String? {
        session?.sessionBody?.modelSummary
    }

    var modelParametersSubtitle: String? {
        session?.sessionBody?.modelParametersSubtitle
    }

    var sessionTitle: String? {
        if let title = session?.sessionBody?.title.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 120) }),
           !title.isEmpty {
            return title
        }
        return nil
    }

    var hasPendingSessionControl: Bool {
        !sessionRequests.isEmpty
    }

    var isStopPending: Bool {
        runningTurnRequests.contains { !$0.sendFailed && !$0.statusUnknown }
    }
}

/// Builds per-agent `AgentChatParticipant` state from the loaded timeline,
/// off-window hydrated sessions/liveness, subagent index, and pending kind-1202 requests.
nonisolated enum AgentChatStateProjection {
    static func build(
        orderedMessageIds: [String],
        agentItemsByMessageId: [String: AgentItemProjection],
        messageById: [String: AppMessageRecordFfi],
        lastUpdatedAtByMessageId: [String: UInt64],
        subagentThreadIndex: AgentSubagentThreadIndex,
        offWindowState: AgentOffWindowStateFolder.Snapshot,
        pendingRequests: [AgentInteractionStore.PendingRequest],
        isTwoPersonChat: Bool,
        deletedMessageIds: Set<String> = [],
        blockedSenders: Set<String> = []
    ) -> [AgentChatParticipant] {
        func isBlocked(_ sender: String) -> Bool {
            !blockedSenders.isEmpty && blockedSenders.contains(sender.lowercased())
        }

        struct MutableParticipant {
            var canonicalAccountId: String
            var latestSession: AgentItemProjection?
            var knownSessionIds: Set<String> = []
            var latestTurn: AgentItemProjection?
            var latestLiveness: AgentItemProjection?
            var activeSubagents: [AgentActiveSubagent] = []
            var waitingInteractions: [AgentWaitingInteraction] = []
        }

        var byAgentKey: [String: MutableParticipant] = [:]
        var agentOrder: [String] = []

        func ensureAgent(_ sender: String) -> String {
            let key = sender.lowercased()
            if byAgentKey[key] == nil {
                byAgentKey[key] = MutableParticipant(canonicalAccountId: sender)
                agentOrder.append(key)
            }
            return key
        }

        // 1. Seed off-window hydrated sessions & liveness first (sorted deterministically).
        for (agent, offSession) in offWindowState.latestSessionsByAgent.sorted(by: { $0.key < $1.key }) {
            guard !isBlocked(agent), !deletedMessageIds.contains(offSession.messageIdHex) else { continue }
            let key = ensureAgent(offSession.sender)
            byAgentKey[key]?.latestSession = offSession
            byAgentKey[key]?.knownSessionIds.insert(offSession.messageIdHex.lowercased())
        }
        if isTwoPersonChat {
            for (agent, offLiveness) in offWindowState.latestLivenessByAgent.sorted(by: { $0.key < $1.key }) {
                guard !isBlocked(agent), !deletedMessageIds.contains(offLiveness.messageIdHex) else { continue }
                let key = ensureAgent(offLiveness.sender)
                byAgentKey[key]?.latestLiveness = offLiveness
            }
        }

        // 2. Fold in-window items in canonical timeline order.
        var seenWaitingIds: Set<String> = []

        for messageId in orderedMessageIds {
            guard !deletedMessageIds.contains(messageId),
                  let projection = agentItemsByMessageId[messageId],
                  !isBlocked(projection.sender)
            else { continue }

            let key = ensureAgent(projection.sender)
            let isInSubagentThread = subagentThreadIndex.hiddenFromMainTimeline.contains(messageId)

            switch projection.body {
            case .session:
                byAgentKey[key]?.knownSessionIds.insert(messageId.lowercased())
                if let existing = byAgentKey[key]?.latestSession,
                   existing.messageIdHex == projection.messageIdHex,
                   existing.item.version > projection.item.version {
                    // Keep higher-version off-window folded edit of the same session item.
                } else {
                    byAgentKey[key]?.latestSession = projection
                }

            case .turn:
                if !isInSubagentThread {
                    // Latest turn wins: a newer finished turn clears any earlier unclosed running turn.
                    byAgentKey[key]?.latestTurn = projection
                }

            case .notice where projection.isLivenessStatusNotice:
                if isTwoPersonChat {
                    if let existing = byAgentKey[key]?.latestLiveness,
                       existing.messageIdHex == projection.messageIdHex,
                       existing.item.version > projection.item.version {
                        // Keep higher-version off-window edit.
                    } else {
                        byAgentKey[key]?.latestLiveness = projection
                    }
                }

            case .task where projection.isSubagentTask:
                let summary = subagentThreadIndex.summariesByTaskMessageId[messageId]
                let waiting = (summary?.waitingInteractions ?? []).filter { !isBlocked($0.sender) }
                if projection.item.state == .running {
                    let path = subagentThreadIndex.pathLabels(
                        forTaskMessageId: messageId,
                        projectionsByMessageId: agentItemsByMessageId
                    )
                    let startedAt = messageById[messageId].map(TimelineItem.sortTimestamp(for:)) ?? 0
                    let updatedAt = lastUpdatedAtByMessageId[messageId] ?? startedAt
                    byAgentKey[key]?.activeSubagents.append(AgentActiveSubagent(
                        task: projection,
                        pathLabels: path.isEmpty ? [projection.subagentTaskLabel] : path,
                        startedAt: startedAt,
                        lastUpdatedAt: updatedAt,
                        entryCount: summary?.totalEntryCount ?? 0,
                        waitingInteractions: waiting
                    ))
                }
                if !isInSubagentThread {
                    for w in waiting where seenWaitingIds.insert(w.messageIdHex).inserted {
                        byAgentKey[key]?.waitingInteractions.append(
                            AgentWaitingInteraction(item: w, parentSubagentTask: projection)
                        )
                    }
                }

            case .approval, .question:
                if !isInSubagentThread,
                   projection.isWaitingInteraction,
                   seenWaitingIds.insert(projection.messageIdHex).inserted {
                    byAgentKey[key]?.waitingInteractions.append(
                        AgentWaitingInteraction(item: projection, parentSubagentTask: nil)
                    )
                }

            default:
                break
            }
        }

        // 3. Attach unsettled pending requests per agent.
        let activePending = pendingRequests.filter { !$0.sendFailed }
        return agentOrder.compactMap { key -> AgentChatParticipant? in
            guard let state = byAgentKey[key] else { return nil }
            let runningTurn = state.latestTurn?.item.state == .running ? state.latestTurn : nil
            let runningTurnId = runningTurn?.messageIdHex.lowercased()

            var sessionReqs: [AgentInteractionStore.PendingRequest] = []
            var turnReqs: [AgentInteractionStore.PendingRequest] = []

            for request in activePending where request.payload.targetAgentPubkeyHex == key {
                let action = request.payload.actionName
                let targetId = request.payload.targetEventIdHex

                if action == "interrupt" {
                    if let runningTurnId, targetId == nil || targetId == runningTurnId {
                        turnReqs.append(request)
                    } else if targetId == nil {
                        sessionReqs.append(request)
                    }
                    continue
                }

                if action == "new_session" || action == "set" || action == "own" {
                    // Includes untargeted controls, controls targeting the current session,
                    // and still-unsettled controls targeting an earlier session of this agent.
                    if targetId == nil
                        || targetId == state.latestSession?.messageIdHex.lowercased()
                        || (targetId.map { state.knownSessionIds.contains($0) } == true) {
                        sessionReqs.append(request)
                    } else {
                        // Even if the older session scrolled completely out of view, a pending
                        // session control for this agent stays visible until settled.
                        sessionReqs.append(request)
                    }
                    continue
                }

                // Any other untargeted control for this agent surfaces on its session.
                if targetId == nil {
                    sessionReqs.append(request)
                }
            }

            return AgentChatParticipant(
                agentAccountIdHex: state.canonicalAccountId,
                session: state.latestSession,
                sessionRequests: sessionReqs,
                runningTurn: runningTurn,
                runningTurnRequests: turnReqs,
                livenessNotice: state.latestLiveness,
                activeSubagents: state.activeSubagents,
                waitingInteractions: state.waitingInteractions
            )
        }
    }
}

// MARK: - Display-only Rights Hints (D-176 / D-182)

nonisolated enum AgentRightsPresentation {
    /// Computes an informational "Waiting for …" caption from `session.rights`.
    /// Never gates or blocks sending — the agent enforces rights itself.
    static func waitingForText(
        holders: AgentItemBody.SessionRightHolders?,
        myAccountId: String?,
        displayName: (String) -> String,
        isApproval: Bool
    ) -> String? {
        guard let holders else { return nil }
        switch holders {
        case .everyone:
            return nil
        case .unknown:
            return nil
        case .members(let keys):
            if keys.isEmpty {
                return isApproval
                    ? L10n.string("Waiting for someone with approval rights.")
                    : L10n.string("Waiting for someone with prompt rights.")
            }
            let viewerIncluded = holders.includes(accountIdHex: myAccountId) == true
            if keys.count == 1, let only = keys.first {
                if viewerIncluded {
                    return L10n.string("Waiting for you")
                }
                return L10n.formatted("Waiting for %@", displayName(only))
            }
            if viewerIncluded {
                return L10n.string("Waiting for you or another member")
            }
            return L10n.formatted("Waiting for %@ or others", displayName(keys[0]))
        }
    }

    static func isViewerOwner(ownerHex: String?, myAccountId: String?) -> Bool? {
        guard let ownerHex, !ownerHex.isEmpty, let myAccountId, !myAccountId.isEmpty else { return nil }
        return ownerHex.caseInsensitiveCompare(myAccountId) == .orderedSame
    }
}

// MARK: - Smart Unread & Live Agent Response Auto-Expand

/// Tracks which long agent chat responses should automatically expand without
/// requiring a "Read more" tap:
/// - On opening a chat with unread messages (`unreadCount > 0`), expands unread
///   agent responses only; already-viewed older responses and non-agent human
///   messages stay folded.
/// - While the chat remains open, expands newly arriving live agent responses
///   (and `page(.newer)`), detecting live arrivals by checking that an unseen
///   response is not prepended above the oldest already-seen row in the window.
/// - Never expands older rows loaded via `page(.older)` or `jump(to:)`.
/// - When reopening a read chat (`unreadCount == 0`), starts fresh so previously
///   viewed long agent responses fold behind "Read more" automatically.
nonisolated struct AgentAutoExpandTracker: Equatable, Sendable {
    struct WindowRow: Equatable, Sendable {
        let messageIdHex: String
        let sender: String
        let direction: String
        let kind: UInt64
        let timelineAt: UInt64
        let hasAgentItem: Bool
        let tags: [MessageTagFfi]
    }

    struct ReadState: Equatable, Sendable {
        let initialized: Bool
        let manuallyMarkedUnread: Bool
        let unreadCount: UInt64
        let firstUnreadMessageIdHex: String?
        let lastReadMessageIdHex: String?
        let lastReadTimelineAt: UInt64?

        init(
            initialized: Bool,
            manuallyMarkedUnread: Bool,
            unreadCount: UInt64,
            firstUnreadMessageIdHex: String?,
            lastReadMessageIdHex: String?,
            lastReadTimelineAt: UInt64?
        ) {
            self.initialized = initialized
            self.manuallyMarkedUnread = manuallyMarkedUnread
            self.unreadCount = unreadCount
            self.firstUnreadMessageIdHex = firstUnreadMessageIdHex
            self.lastReadMessageIdHex = lastReadMessageIdHex
            self.lastReadTimelineAt = lastReadTimelineAt
        }

        init(_ ffi: ConversationOpenReadStateFfi) {
            self.init(
                initialized: ffi.initialized,
                manuallyMarkedUnread: ffi.manuallyMarkedUnread,
                unreadCount: ffi.unreadCount,
                firstUnreadMessageIdHex: ffi.firstUnreadMessageIdHex,
                lastReadMessageIdHex: ffi.lastReadMessageIdHex,
                lastReadTimelineAt: ffi.lastReadTimelineAt
            )
        }
    }

    enum UpdateOrigin: Equatable, Sendable {
        /// Initial snapshot, live subscription push, or `page(.newer)` / `latest`.
        case liveOrNewer
        /// Explicit `page(.older)` or `jump(to:)` history navigation — never auto-expands.
        case olderOrJump
    }

    private(set) var hasProcessedInitialWindow = false
    private(set) var seenMessageIds: Set<String> = []
    private(set) var knownAgentSenders: Set<String> = []

    /// D-175: an agent is any non-local sender of a kind-1201 item or tagged
    /// agent word (`turn`, `phase`, `settles`, `subagent`) in the window.
    static func identifiedAgentSenders(
        in rows: [WindowRow],
        myAccountId: String?,
        knownOffWindowAgentIds: Set<String> = []
    ) -> Set<String> {
        var agents = Set(knownOffWindowAgentIds.map { $0.lowercased() })
        for row in rows {
            guard !isLocalRow(row, myAccountId: myAccountId), !row.sender.isEmpty else { continue }
            if row.hasAgentItem || row.kind == MessageSemantics.kindAgentActivity {
                agents.insert(row.sender.lowercased())
                continue
            }
            if row.kind == MessageSemantics.kindChat || row.kind == MessageSemantics.kindComment {
                let hasAgentTag = MessageSemantics.agentTurnId(in: row.tags) != nil
                    || MessageSemantics.isAgentCommentary(tags: row.tags)
                    || !MessageSemantics.agentSettlesEventIds(in: row.tags).isEmpty
                    || MessageSemantics.agentSubagentTaskId(in: row.tags) != nil
                if hasAgentTag {
                    agents.insert(row.sender.lowercased())
                }
            }
        }
        return agents
    }

    private static func isLocalRow(_ row: WindowRow, myAccountId: String?) -> Bool {
        MessageOwnership.isMine(direction: row.direction, sender: row.sender, myAccountId: myAccountId)
    }

    private static func isExpandableAgentResponse(
        _ row: WindowRow,
        agentSenders: Set<String>,
        myAccountId: String?
    ) -> Bool {
        guard !row.messageIdHex.isEmpty,
              row.kind == MessageSemantics.kindChat,
              !row.hasAgentItem,
              !isLocalRow(row, myAccountId: myAccountId)
        else { return false }
        return agentSenders.contains(row.sender.lowercased())
    }

    /// Processes a window snapshot and returns the durable `messageIdHex` values
    /// of agent responses that should be auto-expanded now.
    mutating func observe(
        rows: [WindowRow],
        readState: ReadState,
        origin: UpdateOrigin,
        myAccountId: String?,
        knownOffWindowAgentIds: Set<String> = []
    ) -> [String] {
        let detected = Self.identifiedAgentSenders(
            in: rows,
            myAccountId: myAccountId,
            knownOffWindowAgentIds: knownOffWindowAgentIds
        )
        knownAgentSenders.formUnion(detected)
        let allAgents = knownAgentSenders

        let currentIds = rows.compactMap { $0.messageIdHex.isEmpty ? nil : $0.messageIdHex }

        if !hasProcessedInitialWindow {
            hasProcessedInitialWindow = true
            defer { seenMessageIds.formUnion(currentIds) }

            guard origin == .liveOrNewer, readState.unreadCount > 0 else {
                return []
            }
            return initialUnreadAgentMessageIds(
                in: rows,
                readState: readState,
                agentSenders: allAgents,
                myAccountId: myAccountId
            )
        }

        defer { seenMessageIds.formUnion(currentIds) }

        guard origin == .liveOrNewer else {
            return []
        }

        // Index of the oldest already-seen durable message in the updated window.
        // Any unseen agent response at index < firstSeenIndex was prepended above
        // the oldest seen row (historical load) and must NOT auto-expand.
        let firstSeenIndex = rows.firstIndex {
            !$0.messageIdHex.isEmpty && seenMessageIds.contains($0.messageIdHex)
        }

        var toExpand: [String] = []
        for (index, row) in rows.enumerated() {
            guard !row.messageIdHex.isEmpty,
                  !seenMessageIds.contains(row.messageIdHex),
                  Self.isExpandableAgentResponse(row, agentSenders: allAgents, myAccountId: myAccountId)
            else { continue }
            if let firstSeenIndex, index < firstSeenIndex {
                continue
            }
            toExpand.append(row.messageIdHex)
        }
        return toExpand
    }

    private func initialUnreadAgentMessageIds(
        in rows: [WindowRow],
        readState: ReadState,
        agentSenders: Set<String>,
        myAccountId: String?
    ) -> [String] {
        // 1. Exact firstUnreadMessageIdHex anchor: >= firstUnreadIndex
        if let firstUnreadId = readState.firstUnreadMessageIdHex,
           !firstUnreadId.isEmpty,
           let firstUnreadIndex = rows.firstIndex(where: { $0.messageIdHex == firstUnreadId }) {
            return rows[firstUnreadIndex...].compactMap { row in
                Self.isExpandableAgentResponse(row, agentSenders: agentSenders, myAccountId: myAccountId)
                    ? row.messageIdHex : nil
            }
        }

        // 2. Fallback: > lastReadMessageIdHex
        if let lastReadId = readState.lastReadMessageIdHex,
           !lastReadId.isEmpty,
           let lastReadIndex = rows.firstIndex(where: { $0.messageIdHex == lastReadId }) {
            let nextIndex = rows.index(after: lastReadIndex)
            guard nextIndex < rows.endIndex else { return [] }
            return rows[nextIndex...].compactMap { row in
                Self.isExpandableAgentResponse(row, agentSenders: agentSenders, myAccountId: myAccountId)
                    ? row.messageIdHex : nil
            }
        }

        // 3. Fallback: >= lastReadTimelineAt excluding lastReadMessageIdHex
        if let lastReadAt = readState.lastReadTimelineAt {
            return rows.compactMap { row in
                guard row.timelineAt >= lastReadAt,
                      row.messageIdHex != readState.lastReadMessageIdHex,
                      Self.isExpandableAgentResponse(row, agentSenders: agentSenders, myAccountId: myAccountId)
                else { return nil }
                return row.messageIdHex
            }
        }

        // 4. Fallback: uninitialized, non-manually-marked-unread chat
        if !readState.initialized && !readState.manuallyMarkedUnread {
            return rows.compactMap { row in
                Self.isExpandableAgentResponse(row, agentSenders: agentSenders, myAccountId: myAccountId)
                    ? row.messageIdHex : nil
            }
        }

        return []
    }
}

// MARK: - Composer Slash-Command Autocomplete

nonisolated struct AgentSlashCommandCandidate: Identifiable, Equatable, Sendable {
    let name: String
    let hint: String
    let description: String?
    let agentAccountIdHex: String
    let agentDisplayName: String?

    var id: String { "\(name.lowercased())|\(agentAccountIdHex.lowercased())" }
    var displayCommand: String { "/\(name)" }
}

/// Pure query/filtering/ranking engine for composer `/` slash-command autocomplete.
nonisolated enum AgentSlashCommandQuery {
    struct Session: Equatable, Sendable {
        /// The token text after the leading `/` (e.g. `"rev"` for `"/rev"`).
        let query: String
        /// UTF-16 range covering the leading `/token` (always starts at 0).
        let tokenUTF16Length: Int
    }

    struct SourceSession: Equatable, Sendable {
        let agentAccountIdHex: String
        let agentDisplayName: String
        let commands: [AgentItemBody.SessionCommand]
    }

    struct ReplacementResult: Equatable, Sendable {
        let text: String
        let caretUTF16Location: Int
    }

    /// Activates whenever `draft` starts with `/` and the caret sits inside the
    /// leading `/token` (before any whitespace/newline). Closes once a space is typed.
    static func active(in draft: String, selectionUTF16: NSRange? = nil) -> Session? {
        guard draft.first == "/" else { return nil }

        // Find end of leading `/token` (up to first whitespace or newline).
        let tokenEndIndex = draft.firstIndex(where: { $0.isWhitespace || $0.isNewline }) ?? draft.endIndex
        let tokenUTF16Length = draft[..<tokenEndIndex].utf16.count
        let totalUTF16 = draft.utf16.count

        let selection = selectionUTF16 ?? NSRange(location: totalUTF16, length: 0)
        // Must have caret inside the leading `/token` (at or after `/`, up to tokenEnd).
        guard selection.location >= 1,
              selection.location + selection.length <= tokenUTF16Length
        else { return nil }

        let afterSlash = draft.index(after: draft.startIndex)
        let query = String(draft[afterSlash..<tokenEndIndex])
        return Session(query: query, tokenUTF16Length: tokenUTF16Length)
    }

    /// Collects commands across all agents' current sessions, deduplicated and
    /// ranked: exact -> prefix -> substring -> description/hint match.
    /// Shows the agent's name only when 2+ agents advertise commands.
    static func candidates(
        from sessions: [SourceSession],
        matching query: String
    ) -> [AgentSlashCommandCandidate] {
        let agentsWithCommands = Set(
            sessions
                .filter { !$0.commands.isEmpty }
                .map { $0.agentAccountIdHex.lowercased() }
        )
        let showsAgentName = agentsWithCommands.count >= 2

        var seenNames: Set<String> = []
        var collected: [AgentSlashCommandCandidate] = []
        for source in sessions {
            for command in source.commands {
                let trimmedName = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !trimmedName.isEmpty else { continue }
                let dedupKey = trimmedName.lowercased()
                guard seenNames.insert(dedupKey).inserted else { continue }
                collected.append(AgentSlashCommandCandidate(
                    name: trimmedName,
                    hint: command.hint.trimmingCharacters(in: .whitespacesAndNewlines),
                    description: command.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                    agentAccountIdHex: source.agentAccountIdHex,
                    agentDisplayName: showsAgentName ? source.agentDisplayName : nil
                ))
            }
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if needle.isEmpty {
            return collected.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }

        let scored: [(rank: Int, candidate: AgentSlashCommandCandidate)] = collected.compactMap { candidate in
            let nameLower = candidate.name.lowercased()
            if nameLower == needle {
                return (0, candidate)
            }
            if nameLower.hasPrefix(needle) {
                return (1, candidate)
            }
            if nameLower.contains(needle) {
                return (2, candidate)
            }
            let descLower = candidate.description?.lowercased() ?? ""
            let hintLower = candidate.hint.lowercased()
            if descLower.contains(needle) || hintLower.contains(needle) {
                return (3, candidate)
            }
            return nil
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.candidate.name.localizedCaseInsensitiveCompare(rhs.candidate.name) == .orderedAscending
            }
            .map(\.candidate)
    }

    /// Replaces the leading `/token` with `/<name> `, preserving any trailing text
    /// without duplicating an existing single space.
    static func replacing(
        session: Session,
        in draft: String,
        with commandName: String
    ) -> ReplacementResult {
        let cleanName = commandName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let nsDraft = draft as NSString
        let safeEnd = min(session.tokenUTF16Length, nsDraft.length)
        let suffix = nsDraft.substring(from: safeEnd)
        let inserted: String
        let caret: Int
        if suffix.first == " " {
            inserted = "/\(cleanName)"
            caret = inserted.utf16.count + 1
        } else {
            inserted = "/\(cleanName) "
            caret = inserted.utf16.count
        }
        return ReplacementResult(
            text: inserted + suffix,
            caretUTF16Location: caret
        )
    }
}

// MARK: - Off-Window Session & Liveness State Folding

/// Folds raw durable kind-1201, kind-1009, and kind-5 records from MDK storage
/// to recover each agent's latest `session` item and liveness `status` notice
/// even when their first events have scrolled above the active timeline window.
///
/// Follows `features/agents-in-chats.md`:
/// - Items are identified strictly by their first-event `messageIdHex` (never merged by `item_id`).
/// - Only same-author kind-1009 edits with a valid readable item shape and higher `v` apply
///   (tie-breaking equal `v` by `timelineAt`, then `messageIdHex`).
/// - Late-joiner edits whose first event is absent form a single row from the earliest
///   observed non-deleted edit's author, with `firstEventMissing = true`.
/// - Author-deleted first events and author-deleted versions are ignored.
nonisolated enum AgentOffWindowStateFolder {
    struct Snapshot: Equatable, Sendable {
        let latestSessionsByAgent: [String: AgentItemProjection]
        let latestLivenessByAgent: [String: AgentItemProjection]

        static let empty = Snapshot(latestSessionsByAgent: [:], latestLivenessByAgent: [:])
    }

    private struct ParsedVersion {
        let eventId: String
        let sender: String
        let timelineAt: UInt64
        let receivedAt: UInt64
        let item: AgentItemFfi
        let plaintext: String
        let tags: [MessageTagFfi]
    }

    static func fold(
        records: [AppMessageRecordFfi],
        blockedSenders: Set<String> = []
    ) -> Snapshot {
        func isBlocked(_ sender: String) -> Bool {
            !blockedSenders.isEmpty && blockedSenders.contains(sender.lowercased())
        }

        // 1. Collect author-issued kind-5 deletions: (sender.lowercased, targetEventId.lowercased).
        var deletedTargets: Set<String> = []
        for record in records where record.kind == MessageSemantics.kindDelete {
            for target in MessageSemantics.allValues(of: MessageSemantics.eventRefTag, in: record.tags)
            where !target.isEmpty {
                deletedTargets.insert("\(record.sender.lowercased())|\(target.lowercased())")
            }
        }
        func isDeletedByAuthor(_ record: AppMessageRecordFfi) -> Bool {
            deletedTargets.contains("\(record.sender.lowercased())|\(record.messageIdHex.lowercased())")
        }

        // 2. Index first events (kind 1201) and candidate versions (kind 1009).
        var firstEventsById: [String: AppMessageRecordFfi] = [:]
        var readableFirstById: [String: ParsedVersion] = [:]
        var editsByTargetId: [String: [ParsedVersion]] = [:]

        for record in records {
            guard !record.messageIdHex.isEmpty,
                  !record.invalidated,
                  !isBlocked(record.sender),
                  !isDeletedByAuthor(record)
            else { continue }

            if record.kind == MessageSemantics.kindAgentActivity {
                firstEventsById[record.messageIdHex] = record
                if let parsed = parseReadableItem(from: record, strippingEditTarget: false) {
                    readableFirstById[record.messageIdHex] = parsed
                }
            } else if record.kind == MessageSemantics.kindEdit {
                guard let targetId = singleEditTargetId(in: record.tags),
                      let parsed = parseReadableItem(from: record, strippingEditTarget: true)
                else { continue }
                editsByTargetId[targetId, default: []].append(parsed)
            }
        }

        // 3. Reconstruct the current version of each item (keyed by first-event id).
        struct ReconstructedItem {
            let firstEventId: String
            let firstTimelineAt: UInt64
            let firstSeq: UInt64
            let projection: AgentItemProjection
        }

        var allTargetIds = Set(firstEventsById.keys)
        allTargetIds.formUnion(editsByTargetId.keys)

        var reconstructed: [ReconstructedItem] = []

        for targetId in allTargetIds {
            if let firstRecord = firstEventsById[targetId] {
                let firstVersion = readableFirstById[targetId]
                let firstVersionNumber: UInt64 = firstVersion?.item.version ?? 0
                let sameAuthorEdits = (editsByTargetId[targetId] ?? []).filter { edit in
                    edit.sender.caseInsensitiveCompare(firstRecord.sender) == .orderedSame
                        && edit.item.version > firstVersionNumber
                }
                var best = firstVersion
                for candidate in sameAuthorEdits {
                    if let current = best {
                        if versionIsNewer(candidate, than: current) {
                            best = candidate
                        }
                    } else {
                        best = candidate
                    }
                }
                guard let winner = best else { continue }
                let projection = AgentItemProjection.parse(
                    messageIdHex: targetId,
                    sender: firstRecord.sender,
                    item: winner.item,
                    firstEventMissing: false,
                    thread: nil,
                    plaintext: winner.plaintext,
                    tags: winner.tags
                )
                reconstructed.append(ReconstructedItem(
                    firstEventId: targetId,
                    firstTimelineAt: firstRecord.recordedAt,
                    firstSeq: firstVersion?.item.seq ?? winner.item.seq,
                    projection: projection
                ))
            } else if let orphanEdits = editsByTargetId[targetId], !orphanEdits.isEmpty {
                // Late joiner: choose the first received edit's author (tie-break by event id).
                let anchor = orphanEdits.min { lhs, rhs in
                    if lhs.receivedAt != rhs.receivedAt { return lhs.receivedAt < rhs.receivedAt }
                    return lhs.eventId < rhs.eventId
                }!
                let authorEdits = orphanEdits.filter {
                    $0.sender.caseInsensitiveCompare(anchor.sender) == .orderedSame
                }
                var best = anchor
                for candidate in authorEdits where versionIsNewer(candidate, than: best) {
                    best = candidate
                }
                let projection = AgentItemProjection.parse(
                    messageIdHex: targetId,
                    sender: anchor.sender,
                    item: best.item,
                    firstEventMissing: true,
                    thread: nil,
                    plaintext: best.plaintext,
                    tags: best.tags
                )
                reconstructed.append(ReconstructedItem(
                    firstEventId: targetId,
                    firstTimelineAt: anchor.timelineAt,
                    firstSeq: anchor.item.seq,
                    projection: projection
                ))
            }
        }

        // 4. Keep only the latest `session` and latest `notice(kind: "status")` per agent.
        var latestSession: [String: ReconstructedItem] = [:]
        var latestLiveness: [String: ReconstructedItem] = [:]

        func itemIsLater(_ lhs: ReconstructedItem, than rhs: ReconstructedItem) -> Bool {
            if lhs.firstTimelineAt != rhs.firstTimelineAt { return lhs.firstTimelineAt > rhs.firstTimelineAt }
            if lhs.firstSeq != rhs.firstSeq { return lhs.firstSeq > rhs.firstSeq }
            return lhs.firstEventId > rhs.firstEventId
        }

        for entry in reconstructed {
            let sender = entry.projection.sender
            if case .session = entry.projection.body {
                if let existing = latestSession[sender] {
                    if itemIsLater(entry, than: existing) { latestSession[sender] = entry }
                } else {
                    latestSession[sender] = entry
                }
            } else if entry.projection.isLivenessStatusNotice {
                if let existing = latestLiveness[sender] {
                    if itemIsLater(entry, than: existing) { latestLiveness[sender] = entry }
                } else {
                    latestLiveness[sender] = entry
                }
            }
        }

        return Snapshot(
            latestSessionsByAgent: latestSession.mapValues(\.projection),
            latestLivenessByAgent: latestLiveness.mapValues(\.projection)
        )
    }

    private static func versionIsNewer(_ lhs: ParsedVersion, than rhs: ParsedVersion) -> Bool {
        if lhs.item.version != rhs.item.version { return lhs.item.version > rhs.item.version }
        if lhs.timelineAt != rhs.timelineAt { return lhs.timelineAt > rhs.timelineAt }
        return lhs.eventId > rhs.eventId
    }

    private static func singleEditTargetId(in tags: [MessageTagFfi]) -> String? {
        guard let target = MessageSemantics.singleValue(of: MessageSemantics.eventRefTag, in: tags),
              Hex.isLowercase32Bytes(target)
        else { return nil }
        return target
    }

    private static func parsePositiveCounter(_ raw: String?) -> UInt64? {
        guard let raw, !raw.isEmpty, raw.first != "0",
              raw.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let value = UInt64(raw), value >= 1, value <= UInt64(Int64.max)
        else { return nil }
        return value
    }

    private static func parseState(_ raw: String?) -> AgentItemStateFfi? {
        switch raw {
        case "running": .running
        case "waiting": .waiting
        case "done": .done
        case "failed": .failed
        case "declined": .declined
        case "cancelled": .cancelled
        default: nil
        }
    }

    private struct FieldsTypeOnly: Decodable {
        let type: String
    }

    private static func parseReadableItem(
        from record: AppMessageRecordFfi,
        strippingEditTarget: Bool
    ) -> ParsedVersion? {
        let itemTags: [MessageTagFfi]
        if strippingEditTarget {
            itemTags = record.tags.filter { $0.values.first != MessageSemantics.eventRefTag }
        } else {
            itemTags = record.tags
        }
        guard let version = parsePositiveCounter(MessageSemantics.singleValue(of: "v", in: itemTags)),
              let state = parseState(MessageSemantics.singleValue(of: "state", in: itemTags)),
              let title = MessageSemantics.singleValue(of: "title", in: itemTags),
              let harness = MessageSemantics.singleValue(of: "harness", in: itemTags), !harness.isEmpty,
              let itemId = MessageSemantics.singleValue(of: "item_id", in: itemTags), !itemId.isEmpty,
              let seq = parsePositiveCounter(MessageSemantics.singleValue(of: "seq", in: itemTags)),
              let fieldsJson = MessageSemantics.singleValue(of: "fields", in: itemTags),
              fieldsJson.utf8.count <= AgentItemBody.maxFieldsJsonBytes,
              let fieldsData = fieldsJson.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(FieldsTypeOnly.self, from: fieldsData),
              !envelope.type.isEmpty
        else { return nil }

        // Optional single-cardinality tags must not appear more than once.
        let sessionCount = itemTags.filter { $0.values.first == "session" }.count
        let turnCount = itemTags.filter { $0.values.first == "turn" }.count
        let startedByCount = itemTags.filter { $0.values.first == "started_by" }.count
        guard sessionCount <= 1, turnCount <= 1, startedByCount <= 1 else { return nil }

        let session = MessageSemantics.singleValue(of: "session", in: itemTags)
        let turn = MessageSemantics.singleValue(of: "turn", in: itemTags)
        let startedBy = MessageSemantics.singleValue(of: "started_by", in: itemTags)
        if let startedBy, !Hex.isLowercase32Bytes(startedBy) { return nil }

        let settles = MessageSemantics.allValues(of: "settles", in: itemTags)
        guard settles.allSatisfy(Hex.isLowercase32Bytes) else { return nil }

        let alerts = (state == .waiting && (envelope.type == "approval" || envelope.type == "question"))
            || (state == .failed && envelope.type == "turn")

        let ffi = AgentItemFfi(
            version: version,
            state: state,
            title: title,
            harness: harness,
            itemId: itemId,
            seq: seq,
            itemType: envelope.type,
            fieldsJson: fieldsJson,
            session: session,
            turn: turn,
            startedByMessageIdHex: startedBy,
            settles: settles,
            alerts: alerts
        )
        return ParsedVersion(
            eventId: record.messageIdHex,
            sender: record.sender,
            timelineAt: record.recordedAt,
            receivedAt: record.receivedAt,
            item: ffi,
            plaintext: record.plaintext,
            tags: itemTags
        )
    }
}

// MARK: - Composer Draft Insertion & Session Target Resolution

/// Pure helper keeping agent slash-command and option-button insertions from
/// overwriting unsent drafts or active message edits.
nonisolated enum AgentDraftInsertion {
    static func inserting(
        _ text: String,
        into currentDraft: String,
        isEditingMessage: Bool
    ) -> String? {
        guard !isEditingMessage else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if currentDraft.last?.isWhitespace == true {
            return currentDraft + text
        }
        return currentDraft + "\n" + text
    }
}

/// Resolves which agent session `AgentSessionControlsSheet` should control
/// without silently redirecting a chosen agent to a different one when its
/// session leaves the loaded timeline.
nonisolated enum AgentSessionSelection: Equatable, Sendable {
    case selected(AgentItemProjection)
    case unavailable(targetPubkeyHex: String, alternatives: [AgentItemProjection])
    case empty

    static func resolve(
        sessions: [AgentItemProjection],
        selectedAgentPubkeyHex: String?,
        initialAgentPubkeyHex: String?
    ) -> AgentSessionSelection {
        if let target = selectedAgentPubkeyHex ?? initialAgentPubkeyHex {
            if let match = sessions.first(where: { $0.sender == target }) {
                return .selected(match)
            }
            return .unavailable(targetPubkeyHex: target, alternatives: sessions)
        }
        if let last = sessions.last {
            return .selected(last)
        }
        return .empty
    }
}
