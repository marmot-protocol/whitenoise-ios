import SwiftUI
import MarmotKit

/// Renders a structured agent item (kind 1201 with `AgentItemFfi`) in the
/// main conversation timeline or inside a subagent thread, aligned flush with
/// normal received chat bubbles on `ChatBubbleMetrics.timelineMargin`.
struct AgentItemRow: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let projection: AgentItemProjection
    let timestamp: UInt64
    let formatGeneration: Int
    let senderName: String
    let showsSenderName: Bool
    let isTwoPersonChat: Bool
    let canInteract: Bool
    let pendingRequest: AgentInteractionStore.PendingRequest?
    let stopPending: Bool
    let answeredByName: String?
    let subagentSummary: AgentSubagentThreadSummary?
    let pendingSubagentRequests: [String: AgentInteractionStore.PendingRequest]
    let onApproveChoice: (AgentItemBody.ApprovalChoice, AgentItemProjection) -> Void
    let onAnswerQuestion: ([AgentQuestionReplyPayload], AgentItemProjection, Bool, String) -> Void
    let onStop: (AgentItemProjection) -> Void
    let onOpenSessionControls: (AgentItemProjection) -> Void
    let onOpenSubagentThread: (AgentItemProjection) -> Void
    let onInsertDraftText: (String) -> Void
    var onRecheckPendingStatus: (String) -> Void = { _ in }
    var replyPreview: ConversationReplyPreview? = nil
    var onTapReplyPreview: (() -> Void)? = nil
    var canInterrupt: Bool = true
    var waitingForText: String? = nil
    var debugStyle: MessageDebugStyle? = nil

    @State private var isExpanded = false
    @State private var showAllPlanSteps = false
    @State private var copiedRecently = false
    @State private var selectedOptionsByQuestion: [String: [String]] = [:]
    @State private var typedTextByQuestion: [String: String] = [:]

    private var oppositeInset: CGFloat {
        sizeClass == .regular ? ChatBubbleMetrics.regularOppositeInset : ChatBubbleMetrics.compactOppositeInset
    }

    private var cardMaxWidth: CGFloat? {
        sizeClass == .regular ? ChatBubbleMetrics.regularMaximumWidth : nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            cardContent
                .frame(maxWidth: cardMaxWidth, alignment: .leading)
            Spacer(minLength: oppositeInset)
        }
        .padding(.horizontal, ChatBubbleMetrics.timelineMargin)
        .padding(.vertical, 2)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let replyPreview, showsStartedByQuote {
                AgentStartedByQuoteBanner(preview: replyPreview, onTap: onTapReplyPreview)
            }
            headerRow
            bodyContent
            if !projection.cuts.isEmpty {
                cutsFooter
            }
            if let debugStyle {
                debugFooter(debugStyle)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: .rect(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: cardBorderWidth)
        }
    }

    private var showsStartedByQuote: Bool {
        guard projection.item.startedByMessageIdHex != nil else { return false }
        switch projection.body {
        case .turn:
            return true
        case .notice(let notice):
            return notice.kind == "refused"
        default:
            return false
        }
    }

    private var formattedTimestamp: String? {
        guard timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(timestamp))
            .formatted(date: .omitted, time: .shortened)
    }

    private var showsStateBadge: Bool {
        // Sessions stay `running` across turns until closed; never show a turn-like
        // spinning "Running" badge if a session card is ever rendered directly.
        if case .session = projection.body, projection.item.state == .running {
            return false
        }
        return true
    }

    // MARK: - Header

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsSenderName || projection.firstEventMissing {
                HStack(spacing: 6) {
                    if showsSenderName {
                        Text(senderName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if projection.firstEventMissing {
                        Text(L10n.string("Earlier activity"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                }
            }

            HStack(alignment: .center, spacing: 6) {
                Image(systemName: headerIconName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(headerIconColor)
                    .accessibilityHidden(true)

                Text(projection.sanitizedTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isErrorItem ? Color.red : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                if showsStateBadge {
                    AgentItemStateBadge(state: projection.item.state)
                }

                if let formattedTimestamp {
                    Text(formattedTimestamp)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - Per-type body

    @ViewBuilder
    private var bodyContent: some View {
        switch projection.body {
        case .turn(let turn):
            turnBody(turn)
        case .tool(let tool):
            toolBody(tool)
        case .reasoning:
            reasoningBody
        case .plan(let plan):
            planBody(plan)
        case .notice(let notice):
            noticeBody(notice)
        case .error(let err):
            errorBody(err)
        case .session(let session):
            sessionBody(session)
        case .approval(let approval):
            approvalBody(approval)
        case .question(let question):
            questionBody(question)
        case .task(let task):
            taskBody(task)
        case .message, .unknown:
            fallbackBody
        }
    }

    // MARK: - Turn (visible for failed turns or in debug mode)

    private func turnBody(_ turn: AgentItemBody.Turn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let startedBy = turn.startedBy {
                    Text(startedByLabel(startedBy))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let ms = turn.durationMs {
                    Text(AgentItemFormatting.durationString(milliseconds: ms))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let usage = turn.usage {
                    let parts = usageParts(usage)
                    if !parts.isEmpty {
                        Text(parts.joined(separator: " · "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if projection.item.state == .running, canInteract, canInterrupt {
                    stopActionPill
                }
            }
            if let text = sanitizedFullPlaintext, !text.isEmpty {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(projection.item.state == .failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Tool

    private func toolBody(_ tool: AgentItemBody.Tool) -> some View {
        let copyText = toolCopyableText(tool)
        return VStack(alignment: .leading, spacing: 6) {
            if let summary = toolSummaryLine(tool) {
                Text(summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(isExpanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
            }

            if tool.exitCode != nil || tool.durationMs != nil || !tool.changes.isEmpty {
                HStack(spacing: 8) {
                    if let exitCode = tool.exitCode {
                        Text("exit \(exitCode)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(exitCode == 0 ? Color.secondary : Color.red)
                    }
                    if let ms = tool.durationMs {
                        Text(AgentItemFormatting.durationString(milliseconds: ms))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if !tool.changes.isEmpty {
                        Text(L10n.plural("%lld files", Int64(tool.changes.count)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }

            if toolHasExpandableDetails(tool) || copyText != nil {
                HStack(spacing: 8) {
                    if toolHasExpandableDetails(tool) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                Text(toolDisclosureLabel(tool))
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 2)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 0)

                    if let copyText {
                        copyButton(text: copyText)
                    }
                }
            }

            if isExpanded {
                toolExpandedDetails(tool)
            }
        }
    }

    private func toolExpandedDetails(_ tool: AgentItemBody.Tool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let cwd = tool.cwd, !cwd.isEmpty {
                Text(cwd)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            if let error = tool.error, !error.isEmpty {
                Text(error)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let output = tool.output, !output.isEmpty {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(output)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
            }
            if !tool.changes.isEmpty {
                ForEach(tool.changes) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if let kind = change.change {
                                Text(kind.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(changeKindColor(kind))
                            }
                            Text(change.path)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        if !change.diff.isEmpty {
                            ScrollView(.horizontal, showsIndicators: true) {
                                DiffLinesView(diff: change.diff)
                            }
                            .padding(8)
                            .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
            if let input = tool.inputPrettyJson, !input.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.string("Input"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(input)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                    .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    // MARK: - Reasoning

    private var reasoningBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text = sanitizedFullPlaintext, !text.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                            Text(L10n.string("Reasoning"))
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    copyButton(text: text)
                }

                if isExpanded {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Plan (folds when > 5 steps: first 3 + disclosure)

    private func planBody(_ plan: AgentItemBody.Plan) -> some View {
        let shouldFoldEntries = plan.entries.count > 5
        let visibleEntries = (shouldFoldEntries && !showAllPlanSteps)
            ? Array(plan.entries.prefix(3))
            : plan.entries
        let hiddenCount = max(0, plan.entries.count - visibleEntries.count)

        return VStack(alignment: .leading, spacing: 6) {
            if !plan.entries.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(visibleEntries.enumerated()), id: \.offset) { _, entry in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: planEntryIcon(entry.state))
                                .font(.caption)
                                .foregroundStyle(planEntryColor(entry.state))
                                .padding(.top, 2)
                            Text(entry.text)
                                .font(.caption)
                                .foregroundStyle(entry.state == "done" ? .secondary : .primary)
                                .strikethrough(entry.state == "done")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if shouldFoldEntries {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAllPlanSteps.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showAllPlanSteps ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                            Text(showAllPlanSteps
                                 ? L10n.string("Show fewer steps")
                                 : L10n.plural("Show %lld more steps", Int64(hiddenCount)))
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let planText = plan.text, !planText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let isLong = planText.count > 220
                Text(planText)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(isExpanded || !isLong ? nil : 5)
                    .fixedSize(horizontal: false, vertical: true)
                if isLong {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
                    } label: {
                        Text(isExpanded ? L10n.string("Show less") : L10n.string("Show full plan"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            } else if plan.entries.isEmpty, let fallback = sanitizedFullPlaintext {
                Text(fallback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Notice

    private func noticeBody(_ notice: AgentItemBody.Notice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let text = sanitizedFullPlaintext, !text.isEmpty {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(notice.kind == "refused" ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if notice.kind == "refused", let reason = notice.reason, !reason.isEmpty {
                Text(reason.replacingOccurrences(of: "_", with: " "))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            } else if let ms = notice.durationMs {
                Text(AgentItemFormatting.durationString(milliseconds: ms))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Error

    private func errorBody(_ err: AgentItemBody.ErrorBody) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let text = sanitizedFullPlaintext, !text.isEmpty {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if let request = err.request, !request.isEmpty {
                    Text(request)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let code = err.code {
                    Text("code \(code)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if err.willRetry == true {
                    Text(L10n.string("Will retry"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - Session (debug fallback only; normally hidden from transcript)

    private func sessionBody(_ session: AgentItemBody.Session) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(projection.item.harness)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if !session.harnessVersion.isEmpty {
                    Text(session.harnessVersion)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let label = session.label.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 40) }),
                   !label.isEmpty {
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 0)
                if canInteract {
                    Button {
                        onOpenSessionControls(projection)
                    } label: {
                        Label(L10n.string("Controls"), systemImage: "slider.horizontal.3")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let title = session.title.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 120) }),
               !title.isEmpty {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - Approval (Interactive)

    private func approvalBody(_ approval: AgentItemBody.Approval) -> some View {
        let settledChoiceLabel: String? = approval.answer?.choice.flatMap { id in
            approval.choices.first(where: { $0.id == id })?.label ?? id
        }
        let redundantSettledText = projection.item.state != .waiting
            && settledChoiceLabel.map { label in
                sanitizedFullPlaintext?.caseInsensitiveCompare("Answered: \(label)") == .orderedSame
            } == true
        let isPendingOrInFlight = pendingRequest != nil && pendingRequest?.sendFailed != true

        return VStack(alignment: .leading, spacing: 8) {
            if let text = sanitizedFullPlaintext, !text.isEmpty, !redundantSettledText {
                Text(text)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
            }

            if projection.item.state == .waiting {
                if let waitingForText, !waitingForText.isEmpty {
                    Text(waitingForText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let pending = pendingRequest, !pending.sendFailed {
                    pendingStatusRow(pending)
                }
                if canInteract {
                    if pendingRequest?.sendFailed == true {
                        Text(L10n.string("Couldn't send answer. Try again."))
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    if approval.choices.count >= 4 {
                        AgentFlowLayout(spacing: 6) {
                            ForEach(approval.choices) { choice in
                                approvalChoiceButton(choice, compact: true, disabled: isPendingOrInFlight)
                            }
                        }
                    } else {
                        VStack(spacing: 6) {
                            ForEach(approval.choices) { choice in
                                approvalChoiceButton(choice, compact: false, disabled: isPendingOrInFlight)
                            }
                        }
                    }
                }
            } else {
                settledApprovalFooter(approval)
            }
        }
    }

    private func approvalChoiceButton(
        _ choice: AgentItemBody.ApprovalChoice,
        compact: Bool,
        disabled: Bool
    ) -> some View {
        Button {
            onApproveChoice(choice, projection)
        } label: {
            Text(choice.label)
                .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? 36 : 44)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    choice.isAllow
                        ? Color.accentColor
                        : (choice.isDeny ? Color.red.opacity(0.14) : Color(.tertiarySystemFill)),
                    in: .rect(cornerRadius: 10, style: .continuous)
                )
                .foregroundStyle(
                    choice.isAllow
                        ? WNNeutralAccent.foreground
                        : (choice.isDeny ? Color.red : Color.primary)
                )
                .opacity(disabled ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func settledApprovalFooter(_ approval: AgentItemBody.Approval) -> some View {
        let chosenLabel: String? = approval.answer?.choice.flatMap { id in
            approval.choices.first(where: { $0.id == id })?.label ?? id
        }
        return HStack(spacing: 6) {
            if let chosenLabel {
                if let who = answeredByName {
                    Text(L10n.formatted("Answered: %@ · by %@", chosenLabel, who))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.formatted("Answered: %@", chosenLabel))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            } else if let who = answeredByName {
                Text(L10n.formatted("Answered by %@", who))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Question (Interactive)

    private func questionBody(_ question: AgentItemBody.Question) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if projection.item.state == .waiting {
                if let waitingForText, !waitingForText.isEmpty {
                    Text(waitingForText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if question.requiresTerminalForSecrets(isTwoPersonChat: isTwoPersonChat) {
                    ForEach(question.questions) { asked in
                        askedQuestionPrompt(asked)
                    }
                    Label(
                        L10n.string("Answer it at the terminal"),
                        systemImage: "lock.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 10, style: .continuous))
                } else if question.isAnsweredByMessage {
                    ForEach(question.questions) { asked in
                        VStack(alignment: .leading, spacing: 6) {
                            askedQuestionPrompt(asked)
                            if !asked.options.isEmpty {
                                ForEach(asked.options) { option in
                                    Button {
                                        onInsertDraftText(option.label)
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(option.label)
                                                    .font(.subheadline.weight(.medium))
                                                if let desc = option.description, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer(minLength: 4)
                                            Image(systemName: "arrow.uturn.left")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .frame(minHeight: 40, alignment: .leading)
                                        .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    Text(L10n.string("Reply with a chat message to answer."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if let pending = pendingRequest, !pending.sendFailed {
                    ForEach(question.questions) { asked in
                        askedQuestionPrompt(asked)
                    }
                    pendingStatusRow(pending)
                } else if canInteract {
                    if pendingRequest?.sendFailed == true {
                        Text(L10n.string("Couldn't send answer. Try again."))
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    let isSingleQuickPick = question.questions.count == 1
                        && !question.questions[0].multiple
                        && !question.questions[0].allowText
                        && !question.questions[0].options.isEmpty

                    ForEach(question.questions) { asked in
                        VStack(alignment: .leading, spacing: 6) {
                            askedQuestionPrompt(asked)
                            if !asked.options.isEmpty {
                                ForEach(asked.options) { option in
                                    let isSelected = selectedOptionsByQuestion[asked.id]?.contains(option.id) == true
                                    Button {
                                        if isSingleQuickPick {
                                            let reply = AgentQuestionReplyPayload(
                                                question: asked.id,
                                                options: [option.id],
                                                text: nil
                                            )
                                            onAnswerQuestion([reply], projection, asked.secret, option.label)
                                        } else {
                                            toggleQuestionOption(question: asked, optionId: option.id)
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            if !isSingleQuickPick {
                                                Image(systemName: optionSelectionIcon(multiple: asked.multiple, selected: isSelected))
                                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(option.label)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                if let desc = option.description, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer(minLength: 4)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .frame(minHeight: 40, alignment: .leading)
                                        .background(
                                            isSelected ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemBackground),
                                            in: .rect(cornerRadius: 10, style: .continuous)
                                        )
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            if asked.allowText || asked.options.isEmpty {
                                let binding = Binding<String>(
                                    get: { typedTextByQuestion[asked.id] ?? "" },
                                    set: { typedTextByQuestion[asked.id] = $0 }
                                )
                                Group {
                                    if asked.secret {
                                        SecureField(L10n.string("Type secret answer…"), text: binding)
                                    } else {
                                        TextField(L10n.string("Type your answer…"), text: binding)
                                    }
                                }
                                .font(.subheadline)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }

                    if !isSingleQuickPick {
                        Button {
                            submitQuestionForm(question)
                        } label: {
                            Text(L10n.string("Send Answer"))
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    canSubmitQuestionForm(question) ? Color.accentColor : Color(.tertiarySystemFill),
                                    in: .rect(cornerRadius: 10, style: .continuous)
                                )
                                .foregroundStyle(canSubmitQuestionForm(question) ? WNNeutralAccent.foreground : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmitQuestionForm(question))
                    }
                }
            } else {
                settledQuestionFooter(question)
            }
        }
    }

    private func askedQuestionPrompt(_ asked: AgentItemBody.AskedQuestion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let header = asked.header, !header.isEmpty {
                Text(header)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                if asked.secret {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text(asked.text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func settledQuestionFooter(_ question: AgentItemBody.Question) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let answers = question.answer, !answers.isEmpty {
                ForEach(Array(answers.enumerated()), id: \.offset) { _, ans in
                    let asked = question.questions.first(where: { $0.id == ans.question })
                    if question.isAnswerSecret(ans) {
                        Text(L10n.string("Answered (secret)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        let optionLabels = ans.options.map { optId in
                            asked?.options.first(where: { $0.id == optId })?.label ?? optId
                        }
                        let parts = optionLabels + [ans.text].compactMap { $0 }.filter { !$0.isEmpty }
                        if !parts.isEmpty {
                            Text(parts.joined(separator: ", "))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else if let text = sanitizedPlaintext {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let who = answeredByName {
                Text(L10n.formatted("Answered by %@", who))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Task (Subagent Thread Row)

    private func taskBody(_ task: AgentItemBody.TaskBody) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let label = projection.subagentTaskLabel
            if label != projection.sanitizedTitle {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Live elapsed time while running, plus duration/usage when available.
            HStack(spacing: 8) {
                if projection.item.state == .running, timestamp > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let elapsedSeconds = max(0, Int(context.date.timeIntervalSince1970) - Int(timestamp))
                        Text(L10n.formatted("Running for %@", AgentItemFormatting.elapsedString(seconds: elapsedSeconds)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if let ms = task.durationMs {
                    Text(AgentItemFormatting.durationString(milliseconds: ms))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let usage = task.usage {
                    let parts = usageParts(usage)
                    if !parts.isEmpty {
                        Text(parts.joined(separator: " · "))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }

            if task.kind == "subagent" {
                // Waiting approval/question inside the subagent's thread lifts right into the main chat.
                if let waitingList = subagentSummary?.waitingInteractions, !waitingList.isEmpty {
                    ForEach(waitingList, id: \.messageIdHex) { waiting in
                        subagentWaitingBanner(waiting)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        onOpenSubagentThread(projection)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.caption)
                            let count = subagentSummary?.totalEntryCount ?? 0
                            Text(count > 0
                                 ? L10n.formatted("Open Thread (%lld)", Int64(count))
                                 : L10n.string("Open Thread"))
                                .font(.caption.weight(.semibold))
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(minHeight: 38)
                        .background(Color.accentColor.opacity(0.10), in: .rect(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    if projection.item.state == .running, canInteract, canInterrupt {
                        stopActionPill
                    }
                }
            }
        }
    }

    private var stopActionPill: some View {
        Button {
            onStop(projection)
        } label: {
            HStack(spacing: 4) {
                if stopPending {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "stop.circle.fill")
                        .font(.subheadline)
                }
                Text(stopPending ? L10n.string("Stopping…") : L10n.string("Stop"))
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .background(Color.red.opacity(0.14), in: .rect(cornerRadius: 10, style: .continuous))
            .foregroundStyle(.red)
        }
        .buttonStyle(.plain)
        .disabled(stopPending)
        .accessibilityLabel(L10n.string("Stop"))
    }

    private func subagentWaitingBanner(_ waiting: AgentItemProjection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(waiting.sanitizedTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text(L10n.string("Needs you"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            if let text = ContentSanitizer.compactSingleLine(waiting.plaintext, maxLength: 140), !text.isEmpty {
                Text(text)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if case .approval(let approval) = waiting.body {
                if let pending = pendingSubagentRequests[waiting.messageIdHex], !pending.sendFailed {
                    pendingStatusRow(pending)
                } else if canInteract {
                    AgentFlowLayout(spacing: 6) {
                        ForEach(approval.choices) { choice in
                            Button {
                                onApproveChoice(choice, waiting)
                            } label: {
                                Text(choice.label)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        choice.isAllow
                                            ? Color.accentColor
                                            : (choice.isDeny ? Color.red.opacity(0.14) : Color(.tertiarySystemFill)),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(
                                        choice.isAllow
                                            ? WNNeutralAccent.foreground
                                            : (choice.isDeny ? Color.red : Color.primary)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if case .question = waiting.body {
                if let pending = pendingSubagentRequests[waiting.messageIdHex], !pending.sendFailed {
                    pendingStatusRow(pending)
                } else if canInteract {
                    Button {
                        onOpenSubagentThread(projection)
                    } label: {
                        Text(L10n.string("Answer in thread"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(WNNeutralAccent.foreground)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.10), in: .rect(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }

    // MARK: - Fallback

    @ViewBuilder
    private var fallbackBody: some View {
        if let text = sanitizedFullPlaintext, !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Shared subviews & helpers

    private func copyButton(text: String) -> some View {
        Button {
            SensitiveClipboard.copyLocalOnly(text)
            Haptics.tap()
            copiedRecently = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                copiedRecently = false
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                Text(copiedRecently ? L10n.string("Copied") : L10n.string("Copy"))
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func pendingStatusRow(_ pending: AgentInteractionStore.PendingRequest) -> some View {
        HStack(spacing: 8) {
            if !pending.statusUnknown {
                ProgressView().controlSize(.small)
            }
            Text(L10n.formatted("Pending: %@", pending.summary))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            if pending.statusUnknown, canInteract {
                Spacer(minLength: 4)
                Button(L10n.string("Retry")) {
                    onRecheckPendingStatus(pending.key)
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(.vertical, 4)
    }

    private var cutsFooter: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(projection.cuts, id: \.self) { cut in
                Label(cut.displayLabel, systemImage: "scissors")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func debugFooter(_ style: MessageDebugStyle) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(style.kindLabel) · v\(projection.item.version) · \(projection.item.itemType)")
                .font(.caption2.monospaced())
            if !style.tagsSummary.isEmpty {
                Text(style.tagsSummary)
                    .font(.caption2.monospaced())
            }
        }
        .foregroundStyle(style.category.accentColor.opacity(0.85))
        .padding(.top, 2)
    }

    private func usageParts(_ usage: AgentItemBody.Usage) -> [String] {
        [
            usage.inputTokens.map { "\(AgentItemFormatting.tokenCountString($0)) in" },
            usage.outputTokens.map { "\(AgentItemFormatting.tokenCountString($0)) out" },
        ].compactMap { $0 }
    }

    private var sanitizedPlaintext: String? {
        ContentSanitizer.compactSingleLine(projection.plaintext, maxLength: 240)
    }

    private var sanitizedFullPlaintext: String? {
        let trimmed = projection.plaintext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ContentSanitizer.messageBody(trimmed)
    }

    private var isErrorItem: Bool {
        if case .error = projection.body { return true }
        return projection.item.state == .failed
    }

    private var isWaitingActionItem: Bool {
        projection.isWaitingInteraction || (subagentSummary?.waitingInteractions.isEmpty == false)
    }

    private var cardBackground: Color {
        if case .error = projection.body {
            return Color.red.opacity(0.08)
        }
        if case .notice(let notice) = projection.body, notice.kind == "refused" {
            return Color.orange.opacity(0.08)
        }
        if isWaitingActionItem {
            return Color.orange.opacity(0.07)
        }
        return Color(.secondarySystemBackground)
    }

    private var cardBorderColor: Color {
        if case .error = projection.body {
            return Color.red.opacity(0.45)
        }
        if case .notice(let notice) = projection.body, notice.kind == "refused" {
            return Color.orange.opacity(0.4)
        }
        if isWaitingActionItem {
            return Color.orange.opacity(0.55)
        }
        return Color.primary.opacity(0.08)
    }

    private var cardBorderWidth: CGFloat {
        (isWaitingActionItem || isErrorItem) ? 1.25 : 0.75
    }

    private var headerIconName: String {
        switch projection.body {
        case .turn: return "bolt.circle"
        case .tool(let tool): return toolIconName(tool.kind)
        case .reasoning: return "brain"
        case .plan: return "checklist"
        case .notice(let notice): return noticeIconName(notice.kind)
        case .error: return "exclamationmark.octagon.fill"
        case .session: return "cpu"
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.circle.fill"
        case .task: return "person.2.wave.2.fill"
        case .message, .unknown: return "sparkles"
        }
    }

    private var headerIconColor: Color {
        switch projection.body {
        case .error: return .red
        case .approval, .question: return projection.item.state == .waiting ? .orange : .secondary
        case .notice(let n) where n.kind == "refused" || n.kind == "warning": return .orange
        case .task: return .accentColor
        default: return .secondary
        }
    }

    private func toolIconName(_ kind: AgentItemBody.ToolKind) -> String {
        switch kind {
        case .command: "terminal"
        case .edit: "pencil.and.outline"
        case .read: "doc.text"
        case .search: "magnifyingglass"
        case .fetch: "globe"
        case .mcp: "puzzlepiece.extension"
        case .subagent: "person.2.wave.2"
        case .other: "wrench.and.screwdriver"
        }
    }

    private func noticeIconName(_ kind: String) -> String {
        switch kind {
        case "refused": "hand.raised.slash.fill"
        case "warning": "exclamationmark.triangle.fill"
        case "compaction": "arrow.triangle.merge"
        case "waiting": "hourglass"
        case "retry": "arrow.clockwise"
        case "model_changed": "cpu"
        case "command_output": "terminal"
        default: "info.circle"
        }
    }

    private func startedByLabel(_ startedBy: String) -> String {
        switch startedBy {
        case "user": L10n.string("Started by user")
        case "agent": L10n.string("Started by agent")
        case "control": L10n.string("Started by control")
        default: startedBy
        }
    }

    private func toolSummaryLine(_ tool: AgentItemBody.Tool) -> String? {
        if let command = tool.command, !command.isEmpty { return command }
        if !tool.changes.isEmpty {
            return tool.changes.map(\.path).joined(separator: ", ")
        }
        if let query = tool.query, !query.isEmpty { return query }
        if let path = tool.path, !path.isEmpty { return path }
        if let text = sanitizedPlaintext, !text.isEmpty { return text }
        if !tool.name.isEmpty { return tool.name }
        return nil
    }

    private func toolHasExpandableDetails(_ tool: AgentItemBody.Tool) -> Bool {
        (tool.output?.isEmpty == false)
            || !tool.changes.isEmpty
            || (tool.error?.isEmpty == false)
            || (tool.inputPrettyJson?.isEmpty == false)
            || (tool.cwd?.isEmpty == false)
    }

    private func toolDisclosureLabel(_ tool: AgentItemBody.Tool) -> String {
        if !tool.changes.isEmpty { return L10n.string("Diff") }
        if tool.output?.isEmpty == false { return L10n.string("Output") }
        if tool.inputPrettyJson?.isEmpty == false { return L10n.string("Input") }
        return L10n.string("Details")
    }

    private func toolCopyableText(_ tool: AgentItemBody.Tool) -> String? {
        if let output = tool.output, !output.isEmpty { return output }
        if !tool.changes.isEmpty {
            let diffs = tool.changes.compactMap { $0.diff.isEmpty ? nil : $0.diff }
            if !diffs.isEmpty { return diffs.joined(separator: "\n") }
        }
        if let error = tool.error, !error.isEmpty { return error }
        if let input = tool.inputPrettyJson, !input.isEmpty { return input }
        if let command = tool.command, !command.isEmpty { return command }
        if let query = tool.query, !query.isEmpty { return query }
        return nil
    }

    private func changeKindColor(_ kind: String) -> Color {
        switch kind {
        case "add": .green
        case "delete": .red
        default: .orange
        }
    }

    private func planEntryIcon(_ state: String) -> String {
        switch state {
        case "done": "checkmark.circle.fill"
        case "running": "clock.arrow.circlepath"
        default: "circle"
        }
    }

    private func planEntryColor(_ state: String) -> Color {
        switch state {
        case "done": .green
        case "running": .accentColor
        default: .secondary
        }
    }

    private func optionSelectionIcon(multiple: Bool, selected: Bool) -> String {
        if multiple {
            return selected ? "checkmark.square.fill" : "square"
        }
        return selected ? "largecircle.fill.circle" : "circle"
    }

    private func toggleQuestionOption(question: AgentItemBody.AskedQuestion, optionId: String) {
        var current = selectedOptionsByQuestion[question.id] ?? []
        if question.multiple {
            if let idx = current.firstIndex(of: optionId) {
                current.remove(at: idx)
            } else {
                current.append(optionId)
            }
        } else {
            current = current == [optionId] ? [] : [optionId]
        }
        selectedOptionsByQuestion[question.id] = current
    }

    private func canSubmitQuestionForm(_ question: AgentItemBody.Question) -> Bool {
        question.questions.contains { asked in
            let hasOption = !(selectedOptionsByQuestion[asked.id] ?? []).isEmpty
            let hasText = !(typedTextByQuestion[asked.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return hasOption || hasText
        }
    }

    private func submitQuestionForm(_ question: AgentItemBody.Question) {
        var replies: [AgentQuestionReplyPayload] = []
        var summaryParts: [String] = []
        let hasSecret = question.hasSecretQuestion
        for asked in question.questions {
            let options = selectedOptionsByQuestion[asked.id] ?? []
            let rawText = typedTextByQuestion[asked.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (rawText?.isEmpty == false) ? rawText : nil
            guard !options.isEmpty || text != nil else { continue }
            replies.append(AgentQuestionReplyPayload(question: asked.id, options: options, text: text))
            if !asked.secret {
                let labels = options.map { id in asked.options.first(where: { $0.id == id })?.label ?? id }
                summaryParts.append(contentsOf: labels)
                if let text { summaryParts.append(text) }
            }
        }
        guard !replies.isEmpty else { return }
        let summary = hasSecret ? L10n.string("Answer sent") : (summaryParts.isEmpty ? L10n.string("Answered") : summaryParts.joined(separator: ", "))
        onAnswerQuestion(replies, projection, hasSecret, summary)
    }
}

extension AgentItemRow: Equatable {
    static func == (lhs: AgentItemRow, rhs: AgentItemRow) -> Bool {
        lhs.projection == rhs.projection
            && lhs.timestamp == rhs.timestamp
            && lhs.formatGeneration == rhs.formatGeneration
            && lhs.senderName == rhs.senderName
            && lhs.showsSenderName == rhs.showsSenderName
            && lhs.isTwoPersonChat == rhs.isTwoPersonChat
            && lhs.canInteract == rhs.canInteract
            && lhs.pendingRequest == rhs.pendingRequest
            && lhs.stopPending == rhs.stopPending
            && lhs.answeredByName == rhs.answeredByName
            && lhs.subagentSummary == rhs.subagentSummary
            && lhs.pendingSubagentRequests == rhs.pendingSubagentRequests
            && lhs.replyPreview == rhs.replyPreview
            && (lhs.onTapReplyPreview == nil) == (rhs.onTapReplyPreview == nil)
            && lhs.canInterrupt == rhs.canInterrupt
            && lhs.waitingForText == rhs.waitingForText
            && lhs.debugStyle == rhs.debugStyle
    }
}

/// Wrapping horizontal flow layout used for 4+ approval options (e.g. Codex).
struct AgentFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > 0, currentX + spacing + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            if currentX > 0 { currentX += spacing }
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
            totalWidth = max(totalWidth, currentX)
        }
        return CGSize(width: min(totalWidth, maxWidth), height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > bounds.minX, (currentX - bounds.minX) + spacing + size.width > maxWidth {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            if currentX > bounds.minX { currentX += spacing }
            subview.place(at: CGPoint(x: currentX, y: currentY), anchor: .topLeading, proposal: ProposedViewSize(size))
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Compact pill showing an `AgentItemStateFfi`.
struct AgentItemStateBadge: View {
    let state: AgentItemStateFfi

    var body: some View {
        HStack(spacing: 4) {
            if state == .running {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(AgentItemFormatting.stateLabel(state))
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(foregroundColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(backgroundColor, in: Capsule())
    }

    private var foregroundColor: Color {
        switch state {
        case .running: .accentColor
        case .waiting: .orange
        case .done: .secondary
        case .failed: .red
        case .declined: .orange
        case .cancelled: .secondary
        }
    }

    private var backgroundColor: Color {
        switch state {
        case .done: Color.primary.opacity(0.08)
        default: foregroundColor.opacity(0.14)
        }
    }
}

/// Renders unified diff lines with subtle red/green tinting.
private struct DiffLinesView: View {
    let diff: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, rawLine in
                let line = String(rawLine)
                Text(line.isEmpty ? " " : line)
                    .font(.caption2.monospaced())
                    .foregroundStyle(color(for: line))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .background(background(for: line))
            }
        }
        .textSelection(.enabled)
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return .accentColor }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.10) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.10) }
        return .clear
    }
}

/// Compact quote chip displayed above a `turn` or `refused` item naming its
/// `started_by` prompt message (`features/agents-in-chats.md`).
struct AgentStartedByQuoteBanner: View {
    let preview: ConversationReplyPreview
    var onTap: (() -> Void)? = nil

    var body: some View {
        let content = HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.secondary.opacity(0.55))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(preview.name)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !preview.text.isEmpty {
                    Text(preview.text)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))

        if let onTap {
            Button(action: onTap) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }
}
