import SwiftUI
import MarmotKit

/// Compact visible-track context fill bar (D-198) used in both the bottom
/// activity bar and the session controls sheet.
struct AgentContextMeterView: View {
    let context: AgentItemBody.SessionContext
    var compact: Bool = true

    private var fillTint: Color {
        if context.percentage >= 95 { return .red }
        if context.percentage >= 85 { return .orange }
        return .primary.opacity(0.75)
    }

    private var tokenBreakdown: String {
        let used = AgentItemFormatting.tokenCountString(context.used)
        let size = AgentItemFormatting.tokenCountString(context.size)
        return L10n.formatted("%@ / %@ tokens", used, size)
    }

    var body: some View {
        if compact {
            HStack(spacing: 5) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.18))
                        Capsule()
                            .fill(fillTint)
                            .frame(width: max(2, proxy.size.width * context.fraction))
                    }
                }
                .frame(width: 28, height: 4)
                Text("\(context.percentage)%")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.formatted("Context: %lld%%", Int64(context.percentage)))
            .accessibilityValue(tokenBreakdown)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L10n.formatted("Context: %lld%%", Int64(context.percentage)))
                        .font(.subheadline)
                    Spacer()
                    Text(tokenBreakdown)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.16))
                        Capsule()
                            .fill(fillTint)
                            .frame(width: max(4, proxy.size.width * context.fraction))
                    }
                }
                .frame(height: 6)
            }
        }
    }
}

/// Pure formatting helpers for liveness status labels & mid-turn inline hints.
nonisolated enum AgentActivityBarPresentation {
    enum LeadingStatus: Equatable {
        case runningTurn(AgentItemProjection)
        case liveness(AgentItemBody.NoticeLiveness)
        case sessionTitle(String)
        case harness(String)
    }

    static func leadingStatus(for participant: AgentChatParticipant) -> LeadingStatus? {
        if let runningTurn = participant.runningTurn {
            return .runningTurn(runningTurn)
        }
        if let liveness = participant.livenessNotice?.livenessBody {
            return .liveness(liveness)
        }
        if let title = participant.sessionTitle {
            return .sessionTitle(title)
        }
        if let harness = participant.session?.item.harness, !harness.isEmpty {
            return .harness(harness)
        }
        return nil
    }

    static func livenessLabel(_ state: AgentItemBody.AgentLivenessState) -> String {
        switch state {
        case .running: L10n.string("Online")
        case .stopped: L10n.string("Offline")
        case .stale: L10n.string("Not responding")
        }
    }

    static func midTurnInlineHint(_ behavior: AgentItemBody.MidTurnBehavior?) -> String? {
        guard let behavior else { return nil }
        switch behavior {
        case .restart:
            return L10n.string("Sending a message restarts this turn")
        case .queue:
            return L10n.string("Messages wait until this turn finishes")
        case .fold:
            return L10n.string("Messages fold into this turn")
        case .unknown:
            return nil
        }
    }

    static func attachmentWarning(
        filesIn: AgentItemBody.FilesInCapability?,
        hasAnyAttachment: Bool,
        hasNonImageAttachment: Bool
    ) -> String? {
        guard hasAnyAttachment, let filesIn else { return nil }
        switch filesIn {
        case .none:
            return L10n.string("This agent doesn't read file attachments.")
        case .images where hasNonImageAttachment:
            return L10n.string("This agent reads image attachments only.")
        default:
            return nil
        }
    }
}

/// Persistent bottom activity bar sitting directly above the composer
/// whenever the conversation has an agent participant.
struct AgentBottomActivityBar: View {
    private enum Metrics {
        static let itemSpacing: CGFloat = 8
        static let stackedRowSpacing: CGFloat = 8
        static let pillHorizontalPadding: CGFloat = 11
        static let compactPillHorizontalPadding: CGFloat = 10
        static let pillVerticalPadding: CGFloat = 6
        static let pillMinHeight: CGFloat = 36
        static let interactiveMinWidth: CGFloat = 44
        static let interactiveHitExpansion: CGFloat = 4
        static let topPadding: CGFloat = 6
        static let bottomPadding: CGFloat = 2
    }

    let participant: AgentChatParticipant
    let activeSubagents: [AgentActiveSubagent]
    let waitingInteractions: [AgentWaitingInteraction]
    let canSendMessages: Bool
    let showsAgentName: Bool
    let agentDisplayName: (String) -> String
    let onStopRunningTurn: (AgentItemProjection) -> Void
    let onTapWaiting: (AgentWaitingInteraction) -> Void
    let onOpenSubagentThread: (AgentItemProjection) -> Void
    let onOpenSessionControls: (String) -> Void

    @State private var showActiveSubagentsSheet = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = UInt64(max(0, context.date.timeIntervalSince1970))
            let leadingStatus = AgentActivityBarPresentation.leadingStatus(for: participant)
            bottomInputGlassContainer(spacing: Metrics.itemSpacing) {
                ViewThatFits(in: .horizontal) {
                    singleRowContent(
                        leadingStatus: leadingStatus,
                        nowUnixSeconds: now,
                        showsMidTurnHint: true
                    )
                    singleRowContent(
                        leadingStatus: leadingStatus,
                        nowUnixSeconds: now,
                        showsMidTurnHint: false
                    )
                    stackedRowContent(
                        leadingStatus: leadingStatus,
                        nowUnixSeconds: now,
                        showsMidTurnHint: true
                    )
                    compactStackedRowContent(
                        leadingStatus: leadingStatus,
                        nowUnixSeconds: now
                    )
                }
            }
            .wnChromeDynamicType()
            .padding(.horizontal, ComposerInputChrome.horizontalInset)
            .padding(.top, Metrics.topPadding)
            .padding(.bottom, Metrics.bottomPadding)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showActiveSubagentsSheet) {
            AgentActiveSubagentsSheet(
                subagents: activeSubagents,
                showsAgentName: showsAgentName,
                agentDisplayName: agentDisplayName,
                onSelect: { task in
                    showActiveSubagentsSheet = false
                    onOpenSubagentThread(task)
                }
            )
            .presentationDetents([.medium, .large])
            .appAppearance()
        }
    }

    private func singleRowContent(
        leadingStatus: AgentActivityBarPresentation.LeadingStatus?,
        nowUnixSeconds: UInt64,
        showsMidTurnHint: Bool
    ) -> some View {
        HStack(spacing: Metrics.itemSpacing) {
            if let leadingStatus {
                leadingStatusCluster(
                    leadingStatus,
                    nowUnixSeconds: nowUnixSeconds,
                    showsMidTurnHint: showsMidTurnHint
                )
            }

            Spacer(minLength: 4)

            if !waitingInteractions.isEmpty, let firstWaiting = waitingInteractions.first {
                waitingPillButton(firstWaiting)
            }

            if !activeSubagents.isEmpty {
                activeSubagentsPillButton
            }

            if let sessionContext = participant.context {
                contextMeterPill(sessionContext)
            }

            sessionPillButton
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
        }
    }

    private func stackedRowContent(
        leadingStatus: AgentActivityBarPresentation.LeadingStatus?,
        nowUnixSeconds: UInt64,
        showsMidTurnHint: Bool
    ) -> some View {
        VStack(spacing: Metrics.stackedRowSpacing) {
            if leadingStatus != nil || !waitingInteractions.isEmpty {
                HStack(spacing: Metrics.itemSpacing) {
                    if let leadingStatus {
                        leadingStatusCluster(
                            leadingStatus,
                            nowUnixSeconds: nowUnixSeconds,
                            showsMidTurnHint: showsMidTurnHint
                        )
                    }

                    Spacer(minLength: 4)

                    if !waitingInteractions.isEmpty, let firstWaiting = waitingInteractions.first {
                        waitingPillButton(firstWaiting)
                    }
                }
            }

            HStack(spacing: Metrics.itemSpacing) {
                if !activeSubagents.isEmpty {
                    activeSubagentsPillButton
                }

                Spacer(minLength: 4)

                if let sessionContext = participant.context {
                    contextMeterPill(sessionContext)
                }

                sessionPillButton
                    .layoutPriority(2)
            }
        }
    }

    private func compactStackedRowContent(
        leadingStatus: AgentActivityBarPresentation.LeadingStatus?,
        nowUnixSeconds: UInt64
    ) -> some View {
        VStack(spacing: Metrics.stackedRowSpacing) {
            if let leadingStatus {
                HStack(spacing: Metrics.itemSpacing) {
                    leadingStatusCluster(
                        leadingStatus,
                        nowUnixSeconds: nowUnixSeconds,
                        showsMidTurnHint: false
                    )
                    Spacer(minLength: 0)
                }
            }

            if !waitingInteractions.isEmpty, let firstWaiting = waitingInteractions.first {
                HStack(spacing: Metrics.itemSpacing) {
                    Spacer(minLength: 0)
                    waitingPillButton(firstWaiting, allowsTruncation: true)
                }
            }

            HStack(spacing: Metrics.itemSpacing) {
                if !activeSubagents.isEmpty {
                    activeSubagentsPillButton
                }

                Spacer(minLength: 4)

                if let sessionContext = participant.context {
                    contextMeterPill(sessionContext)
                }

                sessionPillButton
                    .layoutPriority(2)
            }
        }
    }

    private func waitingPillButton(
        _ firstWaiting: AgentWaitingInteraction,
        allowsTruncation: Bool = false
    ) -> some View {
        Button {
            Haptics.tap()
            onTapWaiting(firstWaiting)
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(L10n.formatted("Waiting for you: %lld", Int64(waitingInteractions.count)))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .agentActivityBarPill(
                horizontalPadding: Metrics.compactPillHorizontalPadding,
                verticalPadding: Metrics.pillVerticalPadding,
                minWidth: Metrics.interactiveMinWidth,
                minHeight: Metrics.pillMinHeight,
                interactive: true
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle().inset(by: -Metrics.interactiveHitExpansion))
        .fixedSize(horizontal: !allowsTruncation, vertical: false)
        .layoutPriority(2)
    }

    private var activeSubagentsPillButton: some View {
        Button {
            Haptics.tap()
            if activeSubagents.count == 1, let only = activeSubagents.first {
                onOpenSubagentThread(only.task)
            } else {
                showActiveSubagentsSheet = true
            }
        } label: {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Image(systemName: "person.2.wave.2")
                    .font(.caption2)
                Text("\(activeSubagents.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
            }
            .foregroundStyle(.primary)
            .agentActivityBarPill(
                horizontalPadding: Metrics.compactPillHorizontalPadding,
                verticalPadding: Metrics.pillVerticalPadding,
                minWidth: Metrics.interactiveMinWidth,
                minHeight: Metrics.pillMinHeight,
                interactive: true
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle().inset(by: -Metrics.interactiveHitExpansion))
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .accessibilityLabel(L10n.plural("%lld subagents running", Int64(activeSubagents.count)))
    }

    private func contextMeterPill(_ sessionContext: AgentItemBody.SessionContext) -> some View {
        AgentContextMeterView(context: sessionContext, compact: true)
            .agentActivityBarPill(
                horizontalPadding: Metrics.compactPillHorizontalPadding,
                verticalPadding: Metrics.pillVerticalPadding,
                minWidth: nil,
                minHeight: Metrics.pillMinHeight,
                interactive: false
            )
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
    }

    @ViewBuilder
    private func leadingStatusCluster(
        _ status: AgentActivityBarPresentation.LeadingStatus,
        nowUnixSeconds: UInt64,
        showsMidTurnHint: Bool
    ) -> some View {
        switch status {
        case .runningTurn(let runningTurn):
            HStack(spacing: Metrics.itemSpacing) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .fixedSize()

                    Text(runningTurn.sanitizedTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    if showsMidTurnHint,
                       let inlineHint = AgentActivityBarPresentation.midTurnInlineHint(participant.midTurnBehavior) {
                        Text(inlineHint)
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    }
                }
                .frame(minWidth: 0, alignment: .leading)
                .agentActivityBarPill(
                    horizontalPadding: Metrics.pillHorizontalPadding,
                    verticalPadding: Metrics.pillVerticalPadding,
                    minWidth: nil,
                    minHeight: Metrics.pillMinHeight,
                    interactive: false
                )

                if canSendMessages, participant.canInterrupt {
                    stopRunningTurnButton(runningTurn)
                }
            }
        case .liveness(let liveness):
            let state = liveness.evaluatedState(nowUnixSeconds: nowUnixSeconds)
            let updatedDate = Date(timeIntervalSince1970: TimeInterval(state.updatedAt))
            HStack(spacing: 5) {
                Circle()
                    .fill(livenessDotColor(state))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(AgentActivityBarPresentation.livenessLabel(state))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .agentActivityBarPill(
                horizontalPadding: Metrics.pillHorizontalPadding,
                verticalPadding: Metrics.pillVerticalPadding,
                minWidth: nil,
                minHeight: Metrics.pillMinHeight,
                interactive: false
            )
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
            .accessibilityValue(RelativeTime.chatList(updatedDate))
        case .sessionTitle(let title):
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .agentActivityBarPill(
                    horizontalPadding: Metrics.pillHorizontalPadding,
                    verticalPadding: Metrics.pillVerticalPadding,
                    minWidth: nil,
                    minHeight: Metrics.pillMinHeight,
                    interactive: false
                )
        case .harness(let harness):
            Text(harness)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .agentActivityBarPill(
                    horizontalPadding: Metrics.pillHorizontalPadding,
                    verticalPadding: Metrics.pillVerticalPadding,
                    minWidth: nil,
                    minHeight: Metrics.pillMinHeight,
                    interactive: false
                )
        }
    }

    private func stopRunningTurnButton(_ runningTurn: AgentItemProjection) -> some View {
        let pending = participant.isStopPending
        return Button {
            Haptics.tap()
            onStopRunningTurn(runningTurn)
        } label: {
            Image(systemName: "stop.circle.fill")
                .font(.subheadline)
                .foregroundStyle(pending ? Color.secondary : Color.red)
                .frame(width: Metrics.pillMinHeight, height: Metrics.pillMinHeight)
                .contentShape(Circle())
                .compatibleInputCircleChrome(interactive: true)
        }
        .buttonStyle(.plain)
        .contentShape(Circle().inset(by: -Metrics.interactiveHitExpansion))
        .disabled(pending)
        .fixedSize()
        .layoutPriority(3)
        .accessibilityLabel(L10n.string("Stop"))
    }

    private var sessionPillButton: some View {
        Button {
            Haptics.tap()
            onOpenSessionControls(participant.agentAccountIdHex)
        } label: {
            HStack(spacing: 5) {
                if participant.hasPendingSessionControl {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2.weight(.semibold))
                }
                Text(participant.modelName ?? L10n.string("Agent Session"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.primary)
            .agentActivityBarPill(
                horizontalPadding: Metrics.pillHorizontalPadding,
                verticalPadding: Metrics.pillVerticalPadding,
                minWidth: Metrics.interactiveMinWidth,
                minHeight: Metrics.pillMinHeight,
                interactive: true
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle().inset(by: -Metrics.interactiveHitExpansion))
        .accessibilityLabel(participant.modelName ?? L10n.string("Agent Session"))
        .accessibilityValue(participant.modelParametersSubtitle ?? "")
    }

    private func livenessDotColor(_ state: AgentItemBody.AgentLivenessState) -> Color {
        switch state {
        case .running: .green
        case .stale: .orange
        case .stopped: .secondary
        }
    }
}

private extension View {
    func agentActivityBarPill(
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        minWidth: CGFloat?,
        minHeight: CGFloat,
        interactive: Bool
    ) -> some View {
        padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(minWidth: minWidth, minHeight: minHeight)
            .contentShape(Capsule())
            .compatibleInputCapsuleChrome(interactive: interactive)
    }
}

/// Subtle warning shown only when attachments conflict with `session.capabilities.files_in`.
struct AgentAttachmentWarningBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .compatibleInputRoundedChrome(cornerRadius: 15, interactive: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ComposerInputChrome.horizontalInset)
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
    }
}

/// Sheet listing currently open subagents with live elapsed time, row count,
/// waiting count, and tap-to-open thread.
struct AgentActiveSubagentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let subagents: [AgentActiveSubagent]
    let showsAgentName: Bool
    let agentDisplayName: (String) -> String
    let onSelect: (AgentItemProjection) -> Void

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = Int(context.date.timeIntervalSince1970)
                List(subagents) { entry in
                    Button {
                        onSelect(entry.task)
                    } label: {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            VStack(alignment: .leading, spacing: 3) {
                                if showsAgentName {
                                    Text(agentDisplayName(entry.task.sender))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(entry.pathLabels.joined(separator: " › "))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                HStack(spacing: 8) {
                                    if entry.startedAt > 0 {
                                        let elapsed = max(0, now - Int(entry.startedAt))
                                        Text(L10n.formatted("Running for %@", AgentItemFormatting.elapsedString(seconds: elapsed)))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    if entry.entryCount > 0 {
                                        Text(L10n.plural("%lld items", Int64(entry.entryCount)))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer(minLength: 6)
                            if !entry.waitingInteractions.isEmpty {
                                Text(L10n.formatted("Waiting: %lld", Int64(entry.waitingInteractions.count)))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle(L10n.string("Active Subagents"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("Done")) { dismiss() }
                }
            }
        }
    }
}

/// Sheet presenting an agent's latest `session` item: Multi-agent picker, Liveness,
/// Context meter, Pending controls, Settings, Permissions (D-200), Harness Actions,
/// New Session, Capabilities, and collapsible Slash Commands.
struct AgentSessionControlsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: ConversationViewModel
    let initialAgentPubkeyHex: String?
    let onInsertSlashCommand: (String) -> Void

    @State private var selectedAgentPubkeyHex: String?
    @State private var editingSetting: (agent: String, setting: AgentItemBody.SessionSetting)?
    @State private var customSettingValue = ""
    @State private var slashCommandsExpanded = false

    private var sessions: [AgentItemProjection] {
        viewModel.agents.latestSessions
    }

    private var sessionSelection: AgentSessionSelection {
        AgentSessionSelection.resolve(
            sessions: sessions,
            selectedAgentPubkeyHex: selectedAgentPubkeyHex,
            initialAgentPubkeyHex: initialAgentPubkeyHex
        )
    }

    private func participant(for agentPubkeyHex: String) -> AgentChatParticipant? {
        viewModel.agents.participants.first {
            $0.agentAccountIdHex.caseInsensitiveCompare(agentPubkeyHex) == .orderedSame
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch sessionSelection {
                case .selected(let projection):
                    if case .session(let session) = projection.body {
                        sessionForm(projection: projection, session: session)
                    } else {
                        noActiveSessionView
                    }
                case .unavailable(let target, let alternatives):
                    unavailableSessionView(targetPubkeyHex: target, alternatives: alternatives)
                case .empty:
                    noActiveSessionView
                }
            }
            .navigationTitle(L10n.string("Agent Session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("Done")) { dismiss() }
                }
            }
            .alert(
                editingSetting?.setting.label ?? L10n.string("Update setting"),
                isPresented: Binding(
                    get: { editingSetting != nil },
                    set: { if !$0 { editingSetting = nil } }
                )
            ) {
                TextField(L10n.string("Value"), text: $customSettingValue)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button(L10n.string("Save")) {
                    if let target = editingSetting {
                        let trimmed = customSettingValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            Task {
                                await viewModel.agents.sendSetting(
                                    agentPubkeyHex: target.agent,
                                    setting: target.setting,
                                    value: trimmed
                                )
                            }
                        }
                    }
                    editingSetting = nil
                }
                Button(L10n.string("Cancel"), role: .cancel) {
                    editingSetting = nil
                }
            }
        }
    }

    private var noActiveSessionView: some View {
        ContentUnavailableView(
            L10n.string("No active agent session"),
            systemImage: "cpu",
            description: Text(L10n.string("Agent settings and actions will appear here once an agent starts a session."))
        )
    }

    private func unavailableSessionView(
        targetPubkeyHex: String,
        alternatives: [AgentItemProjection]
    ) -> some View {
        Form {
            Section {
                ContentUnavailableView(
                    L10n.string("No active agent session"),
                    systemImage: "cpu",
                    description: Text(viewModel.windowDisplayName(for: targetPubkeyHex))
                )
            }
            if !alternatives.isEmpty {
                Section(L10n.string("Agent")) {
                    ForEach(alternatives, id: \.sender) { item in
                        Button {
                            selectedAgentPubkeyHex = item.sender
                        } label: {
                            HStack {
                                Text(viewModel.windowDisplayName(for: item.sender))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func sessionForm(projection: AgentItemProjection, session: AgentItemBody.Session) -> some View {
        let agent = projection.sender
        let currentParticipant = participant(for: agent)
        let pendingSessionRequests = currentParticipant?.sessionRequests ?? []
        let newSessionPending = viewModel.agents.interactions.isControlDisabled(
            key: AgentInteractionStore.newSessionKey(agentPubkeyHex: agent)
        )
        let isViewerOwner = AgentRightsPresentation.isViewerOwner(
            ownerHex: session.owner,
            myAccountId: viewModel.myAccountId
        )

        return Form {
            if sessions.count > 1 {
                Section(L10n.string("Agent")) {
                    Picker(
                        L10n.string("Agent"),
                        selection: Binding(
                            get: { agent },
                            set: { selectedAgentPubkeyHex = $0 }
                        )
                    ) {
                        ForEach(sessions, id: \.sender) { item in
                            Text(viewModel.windowDisplayName(for: item.sender)).tag(item.sender)
                        }
                    }
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(viewModel.windowDisplayName(for: agent))
                            .font(.headline)
                        if let label = session.label.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 40) }),
                           !label.isEmpty {
                            Text(label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }
                    let harnessLine = [projection.item.harness, session.harnessVersion]
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !harnessLine.isEmpty {
                        Text(harnessLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let title = session.title.flatMap({ ContentSanitizer.compactSingleLine($0, maxLength: 120) }),
                       !title.isEmpty {
                        Text(title)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    if let model = session.modelSummary {
                        HStack(spacing: 6) {
                            Text(model)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                            if let params = session.modelParametersSubtitle {
                                Text(params)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                if let liveness = viewModel.agents.liveness(ofAgent: agent)?.livenessBody {
                    livenessRow(liveness)
                }

                if let context = session.context {
                    AgentContextMeterView(context: context, compact: false)
                }

                if let owner = session.owner, !owner.isEmpty {
                    LabeledContent(L10n.string("Owner")) {
                        Text(ownerDisplayName(owner))
                            .foregroundStyle(.secondary)
                    }
                }

                if !pendingSessionRequests.isEmpty {
                    ForEach(pendingSessionRequests, id: \.clientToken) { pending in
                        HStack(spacing: 8) {
                            if !pending.statusUnknown {
                                ProgressView().controlSize(.small)
                            }
                            Text(L10n.formatted("You sent \"%@\". Waiting for the agent…", pending.summary))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if pending.statusUnknown, viewModel.canSendMessages {
                                Spacer(minLength: 4)
                                Button(L10n.string("Retry")) {
                                    Task { await viewModel.agents.recheckRequestStatus(forKey: pending.key) }
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    }
                }

                Button {
                    Task { await viewModel.agents.sendNewSession(agentPubkeyHex: agent) }
                } label: {
                    HStack {
                        Label(L10n.string("New Session"), systemImage: "plus.bubble")
                        Spacer()
                        if newSessionPending {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(newSessionPending || !viewModel.canSendMessages)
            }

            if !session.harnessSettings.isEmpty {
                Section(L10n.string("Settings")) {
                    ForEach(session.harnessSettings) { setting in
                        settingControlRow(
                            agent: agent,
                            setting: setting,
                            isPermissionSetting: false,
                            isEditable: setting.isEditable(
                                ownerHex: session.owner,
                                myAccountId: viewModel.myAccountId
                            )
                        )
                    }
                }
            }

            if !session.actions.isEmpty {
                Section(L10n.string("Actions")) {
                    ForEach(session.actions) { action in
                        let pending = viewModel.agents.interactions.isControlDisabled(
                            key: AgentInteractionStore.ownActionKey(agentPubkeyHex: agent, actionId: action.id)
                        )
                        Button {
                            Task { await viewModel.agents.sendOwnAction(agentPubkeyHex: agent, action: action) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(action.label)
                                        .foregroundStyle(.primary)
                                    if let desc = action.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if pending {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(pending || !viewModel.canSendMessages)
                    }
                }
            }

            if !session.permissionSettings.isEmpty || session.rights != nil {
                Section {
                    ForEach(session.permissionSettings) { setting in
                        settingControlRow(
                            agent: agent,
                            setting: setting,
                            isPermissionSetting: true,
                            isEditable: setting.isEditable(
                                ownerHex: session.owner,
                                myAccountId: viewModel.myAccountId
                            )
                        )
                    }
                    if let rights = session.rights {
                        if let promptHolders = rights.prompt {
                            LabeledContent(L10n.string("Can prompt")) {
                                Text(holdersLabel(promptHolders))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let approveHolders = rights.approve {
                            LabeledContent(L10n.string("Can approve")) {
                                Text(holdersLabel(approveHolders))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(L10n.string("Permissions"))
                } footer: {
                    if !session.permissionSettings.isEmpty, isViewerOwner != true {
                        Text(L10n.string("Only the owner can change chat permissions."))
                    }
                }
            }

            if let capabilities = session.capabilities, hasCapabilitiesDetail(capabilities) {
                Section(L10n.string("Capabilities")) {
                    if let midTurn = capabilities.midTurn, midTurn != .unknown {
                        LabeledContent(L10n.string("Mid-turn")) {
                            Text(midTurnSummaryLabel(midTurn))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let filesIn = capabilities.filesIn, filesIn != .unknown {
                        LabeledContent(L10n.string("Attachments")) {
                            Text(filesInSummaryLabel(filesIn))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !session.commands.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $slashCommandsExpanded) {
                        ForEach(session.commands) { command in
                            Button {
                                onInsertSlashCommand("/\(command.name) ")
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text("/\(command.name)")
                                            .font(.subheadline.monospaced().weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if !command.hint.isEmpty {
                                            Text(command.hint)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let desc = command.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    } label: {
                        HStack {
                            Text(L10n.string("Slash Commands"))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(session.commands.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func settingControlRow(
        agent: String,
        setting: AgentItemBody.SessionSetting,
        isPermissionSetting: Bool,
        isEditable: Bool
    ) -> some View {
        if !isEditable {
            readOnlySettingRow(
                setting: setting,
                isPermissionSetting: isPermissionSetting
            )
        } else {
            let pending = viewModel.agents.interactions.isControlDisabled(
                key: AgentInteractionStore.setSettingKey(agentPubkeyHex: agent, settingId: setting.id)
            )
            if let options = setting.options, !options.isEmpty {
                if !isPermissionSetting, setting.prefersDetailedOptionPicker {
                    NavigationLink {
                        AgentSettingOptionPickerView(
                            setting: setting,
                            options: options,
                            selectedRawValue: setting.value,
                            onSelect: { rawOption in
                                Task {
                                    await viewModel.agents.sendSetting(
                                        agentPubkeyHex: agent,
                                        setting: setting,
                                        value: rawOption
                                    )
                                }
                            }
                        )
                    } label: {
                        settingRowLabel(
                            setting: setting,
                            pending: pending,
                            isPermissionSetting: false,
                            showsMenuChevron: false
                        )
                    }
                    .disabled(pending || !viewModel.canSendMessages)
                } else {
                    Menu {
                        ForEach(options, id: \.self) { option in
                            Button {
                                Task {
                                    await viewModel.agents.sendSetting(
                                        agentPubkeyHex: agent,
                                        setting: setting,
                                        value: option
                                    )
                                }
                            } label: {
                                let label = isPermissionSetting
                                    ? permissionOptionLabel(option)
                                    : setting.displayLabel(for: option)
                                if option == setting.value {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    } label: {
                        settingRowLabel(
                            setting: setting,
                            pending: pending,
                            isPermissionSetting: isPermissionSetting,
                            showsMenuChevron: true
                        )
                    }
                    .disabled(pending || !viewModel.canSendMessages)
                }
            } else {
                Button {
                    customSettingValue = setting.value ?? ""
                    editingSetting = (agent, setting)
                } label: {
                    settingRowLabel(
                        setting: setting,
                        pending: pending,
                        isPermissionSetting: isPermissionSetting
                    )
                }
                .disabled(pending || !viewModel.canSendMessages)
            }
        }
    }

    private func livenessRow(_ liveness: AgentItemBody.NoticeLiveness) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = UInt64(max(0, context.date.timeIntervalSince1970))
            let state = liveness.evaluatedState(nowUnixSeconds: now)
            let updatedDate = Date(timeIntervalSince1970: TimeInterval(state.updatedAt))
            let timeText = RelativeTime.chatList(updatedDate)
            HStack(spacing: 8) {
                Circle()
                    .fill(livenessDotColor(state))
                    .frame(width: 8, height: 8)
                Text(AgentActivityBarPresentation.livenessLabel(state))
                    .font(.subheadline)
                Spacer(minLength: 8)
                Text(timeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func hasCapabilitiesDetail(_ capabilities: AgentItemBody.SessionCapabilities) -> Bool {
        let hasMidTurn = capabilities.midTurn != nil && capabilities.midTurn != .unknown
        let hasFilesIn = capabilities.filesIn != nil && capabilities.filesIn != .unknown
        return hasMidTurn || hasFilesIn
    }

    private func midTurnSummaryLabel(_ midTurn: AgentItemBody.MidTurnBehavior) -> String {
        switch midTurn {
        case .fold: L10n.string("Folds into turn")
        case .restart: L10n.string("Restarts turn")
        case .queue: L10n.string("Waits until done")
        case .unknown: ""
        }
    }

    private func filesInSummaryLabel(_ filesIn: AgentItemBody.FilesInCapability) -> String {
        switch filesIn {
        case .none: L10n.string("None")
        case .images: L10n.string("Images only")
        case .any: L10n.string("Any file")
        case .unknown: ""
        }
    }

    private func livenessDotColor(_ state: AgentItemBody.AgentLivenessState) -> Color {
        switch state {
        case .running: .green
        case .stale: .orange
        case .stopped: .secondary
        }
    }

    private func ownerDisplayName(_ ownerHex: String) -> String {
        if let me = viewModel.myAccountId, ownerHex.caseInsensitiveCompare(me) == .orderedSame {
            return L10n.string("You")
        }
        return viewModel.windowDisplayName(for: ownerHex)
    }

    private func holdersLabel(_ holders: AgentItemBody.SessionRightHolders) -> String {
        switch holders {
        case .everyone:
            return L10n.string("Everyone")
        case .members(let keys):
            if keys.isEmpty {
                return L10n.string("None")
            }
            if keys.count == 1, let only = keys.first {
                return ownerDisplayName(only)
            }
            return L10n.plural("%lld members", Int64(keys.count))
        case .unknown:
            return L10n.string("Custom")
        }
    }

    private func permissionSettingLabel(_ setting: AgentItemBody.SessionSetting) -> String {
        switch setting.id {
        case "prompt": L10n.string("Who may prompt")
        case "approve": L10n.string("Who may approve")
        default: setting.label
        }
    }

    private func permissionOptionLabel(_ value: String) -> String {
        switch value {
        case "default": L10n.string("Default")
        case "owner": L10n.string("Owner")
        case "everyone": L10n.string("Everyone")
        default: value
        }
    }

    private func settingDisplayParts(
        setting: AgentItemBody.SessionSetting,
        isPermissionSetting: Bool
    ) -> (title: String, value: String, parametersSubtitle: String?) {
        let activePresentation: AgentItemBody.SessionSetting.OptionPresentation? = {
            guard !isPermissionSetting, let raw = setting.value, !raw.isEmpty else { return nil }
            return setting.optionPresentation(for: raw)
        }()
        let title = isPermissionSetting ? permissionSettingLabel(setting) : setting.label
        let value: String = {
            if isPermissionSetting {
                let rawValue = setting.value?.isEmpty == false ? setting.value! : "default"
                return permissionOptionLabel(rawValue)
            }
            return activePresentation?.primaryLabel ?? L10n.string("Default")
        }()
        return (title: title, value: value, parametersSubtitle: activePresentation?.parametersSubtitle)
    }

    private func readOnlySettingRow(
        setting: AgentItemBody.SessionSetting,
        isPermissionSetting: Bool
    ) -> some View {
        let parts = settingDisplayParts(setting: setting, isPermissionSetting: isPermissionSetting)
        return LabeledContent {
            Text(parts.value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(parts.title)
                        .foregroundStyle(.primary)
                    if setting.approve {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L10n.string("Requires approval right"))
                    }
                }
                if let params = parts.parametersSubtitle {
                    Text(params)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    private func settingRowLabel(
        setting: AgentItemBody.SessionSetting,
        pending: Bool,
        isPermissionSetting: Bool = false,
        showsMenuChevron: Bool = true
    ) -> some View {
        let parts = settingDisplayParts(setting: setting, isPermissionSetting: isPermissionSetting)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(parts.title)
                        .foregroundStyle(.primary)
                    if setting.approve {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L10n.string("Requires approval right"))
                    }
                }
                if let params = parts.parametersSubtitle {
                    Text(params)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if pending {
                ProgressView().controlSize(.small)
            } else {
                Text(parts.value)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if showsMenuChevron {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// Detailed option picker for session settings with many choices or Cursor-style
/// bracketed parameter suffixes (`name[k=v,k2=v2]`), showing `option_labels`
/// as the primary title and formatted parameters as a clean secondary subtitle
/// while always sending the exact raw wire value on selection (D-201).
private struct AgentSettingOptionPickerView: View {
    @Environment(\.dismiss) private var dismiss
    let setting: AgentItemBody.SessionSetting
    let options: [String]
    let selectedRawValue: String?
    let onSelect: (String) -> Void

    @State private var searchText = ""

    private var filteredOptions: [AgentItemBody.SessionSetting.OptionPresentation] {
        let presented = options.map { setting.optionPresentation(for: $0) }
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return presented }
        return presented.filter { item in
            item.primaryLabel.lowercased().contains(needle)
                || (item.parametersSubtitle?.lowercased().contains(needle) ?? false)
                || item.rawValue.lowercased().contains(needle)
        }
    }

    var body: some View {
        let list = List(filteredOptions, id: \.rawValue) { option in
            Button {
                Haptics.tap()
                onSelect(option.rawValue)
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.primaryLabel)
                            .font(.body)
                            .foregroundStyle(.primary)
                        if let subtitle = option.parametersSubtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    if option.rawValue == selectedRawValue {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .navigationTitle(setting.label)
        .navigationBarTitleDisplayMode(.inline)

        if options.count > 8 {
            list.searchable(text: $searchText)
        } else {
            list
        }
    }
}

/// Thread sheet for a NIP-22 subagent (`task` item of kind `subagent`), showing
/// its kind-1201 items, kind-1111 words, nested subagents, a thread-scoped Stop,
/// and a bottom bar clarifying messages go to the main chat with "Back to Main Chat".
struct AgentSubagentThreadView: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: ConversationViewModel
    let rootTaskMessageIdHex: String
    let onOpenSessionControls: (AgentItemProjection) -> Void
    let onInsertDraftText: (String) -> Void

    var body: some View {
        NavigationStack {
            AgentSubagentThreadContent(
                viewModel: viewModel,
                taskMessageIdHex: rootTaskMessageIdHex,
                onOpenSessionControls: onOpenSessionControls,
                onInsertDraftText: onInsertDraftText,
                onBackToMainChat: { dismiss() }
            )
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("Done")) { dismiss() }
                }
            }
        }
    }
}

private struct AgentSubagentThreadContent: View {
    @Environment(AppState.self) private var appState
    let viewModel: ConversationViewModel
    let taskMessageIdHex: String
    let onOpenSessionControls: (AgentItemProjection) -> Void
    let onInsertDraftText: (String) -> Void
    let onBackToMainChat: () -> Void

    @State private var nestedTaskId: String?

    private var taskProjection: AgentItemProjection? {
        viewModel.agents.item(forMessageId: taskMessageIdHex)
    }

    private var threadItems: [TimelineItem] {
        viewModel.agents.subagentThreadItems(forTaskMessageId: taskMessageIdHex)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let task = taskProjection {
                taskHeader(task)
                Divider()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if threadItems.isEmpty {
                        ContentUnavailableView(
                            L10n.string("No activity yet"),
                            systemImage: "person.2.wave.2",
                            description: Text(L10n.string("Subagent steps and messages will appear here as it works."))
                        )
                        .padding(.top, 40)
                    } else {
                        ForEach(threadItems) { item in
                            threadRow(for: item)
                        }
                    }
                }
                .padding(.vertical, 12)
            }

            Divider()
            HStack(spacing: 10) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.string("Messages sent go to the main chat."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    Haptics.tap()
                    onBackToMainChat()
                } label: {
                    Text(L10n.string("Back to Main Chat"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))
        }
        .navigationTitle(taskProjection?.subagentTaskLabel ?? L10n.string("Subagent"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $nestedTaskId) { childId in
            AgentSubagentThreadContent(
                viewModel: viewModel,
                taskMessageIdHex: childId,
                onOpenSessionControls: onOpenSessionControls,
                onInsertDraftText: onInsertDraftText,
                onBackToMainChat: onBackToMainChat
            )
        }
    }

    private func taskHeader(_ task: AgentItemProjection) -> some View {
        let stopPending = viewModel.agents.interactions.isControlDisabled(
            key: AgentInteractionStore.stopKey(agentPubkeyHex: task.sender, targetEventIdHex: task.messageIdHex)
        )
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.subagentTaskLabel)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(viewModel.windowDisplayName(for: task.sender))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            AgentItemStateBadge(state: task.item.state)
            if task.item.state == .running, viewModel.canSendMessages, viewModel.agents.canInterrupt(task.sender) {
                Button {
                    Task {
                        await viewModel.agents.sendInterrupt(
                            agentPubkeyHex: task.sender,
                            targetEventIdHex: task.messageIdHex
                        )
                    }
                } label: {
                    HStack(spacing: 4) {
                        if stopPending {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "stop.circle.fill").font(.caption)
                        }
                        Text(stopPending ? L10n.string("Stopping…") : L10n.string("Stop"))
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.14), in: Capsule())
                    .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .disabled(stopPending)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }

    @ViewBuilder
    private func threadRow(for item: TimelineItem) -> some View {
        if case .message(let record, _) = item.kind {
            if let projection = viewModel.agents.item(forMessageId: record.messageIdHex) {
                let subagentSummary = projection.isSubagentTask
                    ? viewModel.agents.subagentThread(forTaskMessageId: projection.messageIdHex)
                    : nil
                AgentItemRow(
                    projection: projection,
                    timestamp: item.timestamp,
                    formatGeneration: appState.markdownTimestampClock.formatGeneration,
                    senderName: viewModel.windowDisplayName(for: record.sender),
                    showsSenderName: false,
                    isTwoPersonChat: viewModel.agents.isTwoPersonChat,
                    canInteract: viewModel.canSendMessages,
                    pendingRequest: viewModel.agents.interactions.pendingRequest(forItemEventId: projection.messageIdHex),
                    stopPending: viewModel.agents.interactions.isControlDisabled(
                        key: AgentInteractionStore.stopKey(
                            agentPubkeyHex: projection.sender,
                            targetEventIdHex: projection.messageIdHex
                        )
                    ),
                    answeredByName: viewModel.agents.answeredByName(for: projection),
                    subagentSummary: subagentSummary,
                    pendingSubagentRequests: viewModel.agents.interactions.pendingRequests(for: subagentSummary),
                    onApproveChoice: { choice, target in
                        Task { await viewModel.agents.sendApprovalChoice(choice, for: target) }
                    },
                    onAnswerQuestion: { answers, target, secret, summary in
                        Task {
                            await viewModel.agents.sendQuestionAnswers(
                                answers,
                                for: target,
                                containsSecret: secret,
                                summary: summary
                            )
                        }
                    },
                    onStop: { target in
                        Task {
                            await viewModel.agents.sendInterrupt(
                                agentPubkeyHex: target.sender,
                                targetEventIdHex: target.messageIdHex
                            )
                        }
                    },
                    onOpenSessionControls: onOpenSessionControls,
                    onOpenSubagentThread: { childTask in
                        nestedTaskId = childTask.messageIdHex
                    },
                    onInsertDraftText: onInsertDraftText,
                    onRecheckPendingStatus: { key in
                        Task { await viewModel.agents.recheckRequestStatus(forKey: key) }
                    },
                    canInterrupt: viewModel.agents.canInterrupt(projection.sender),
                    waitingForText: {
                        switch projection.body {
                        case .approval:
                            return viewModel.agents.waitingForText(for: projection, isApproval: true)
                        case .question:
                            return viewModel.agents.waitingForText(for: projection, isApproval: false)
                        default:
                            return nil
                        }
                    }()
                )
                .equatable()
            } else {
                // Subagent words (kind 1111 comment) or human reply in thread.
                let display = AgentSubagentReplyPresentation.display(
                    record: record,
                    isDeleted: viewModel.isDeleted(record.messageIdHex),
                    deletionSource: viewModel.deletionSource(for: record.messageIdHex),
                    myAccountId: viewModel.myAccountId
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.windowDisplayName(for: record.sender))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if display.isDeleted {
                        HStack(spacing: 6) {
                            Image(systemName: "trash")
                            Text(display.text)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(display.text)
                            .font(display.isCommentary ? .subheadline : .body)
                            .foregroundStyle(display.isCommentary ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: 540, alignment: .leading)
                .background(
                    Color(.secondarySystemBackground).opacity(display.isCommentary ? 0.65 : 1),
                    in: .rect(cornerRadius: 14, style: .continuous)
                )
                .padding(.horizontal, ChatBubbleMetrics.timelineMargin)
            }
        }
    }
}

/// Pure presentation decision for non-`agent_item` rows inside a subagent thread
/// (kind-1111 replies and commentary): deleted rows never expose `record.plaintext`.
nonisolated enum AgentSubagentReplyPresentation {
    struct Display: Equatable {
        let text: String
        let isDeleted: Bool
        let isCommentary: Bool
    }

    static func display(
        record: AppMessageRecordFfi,
        isDeleted: Bool,
        deletionSource: DeletionSourceFfi,
        myAccountId: String?
    ) -> Display {
        if isDeleted {
            let isFromMe = MessageOwnership.isMine(
                direction: record.direction,
                sender: record.sender,
                myAccountId: myAccountId
            )
            return Display(
                text: MessageDeletionPresentation.bubbleText(
                    source: deletionSource,
                    isFromMe: isFromMe
                ),
                isDeleted: true,
                isCommentary: false
            )
        }
        return Display(
            text: ContentSanitizer.messageBody(record.plaintext),
            isDeleted: false,
            isCommentary: MessageSemantics.isAgentCommentary(tags: record.tags)
        )
    }
}
