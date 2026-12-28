import Foundation
import MarmotKit

/// The composer's `/` menu: the agents' commands that fit the draft, and what
/// picking one writes into it.
@MainActor
final class ConversationAgentCommands {
    /// The chat's members, as far as they're known.
    struct Roster {
        let details: [GroupMemberDetailsFfi]
        let members: [AppGroupMemberRecordFfi]
        let isResolved: Bool
    }

    private weak var appState: AppState?
    private let agents: ConversationAgents
    private let mentions: ComposerMentionController
    private let currentRoster: () -> Roster
    private var roster: Roster { currentRoster() }

    init(
        appState: AppState?, agents: ConversationAgents, mentions: ComposerMentionController,
        roster: @escaping () -> Roster
    ) {
        self.appState = appState
        self.agents = agents
        self.mentions = mentions
        currentRoster = roster
    }

    func sessionToken(
        for draft: String,
        selectionUTF16: NSRange?
    ) -> String? {
        let sources = eligibleSources()
        guard let session = activeSession(
            for: draft,
            selectionUTF16: selectionUTF16,
            sources: sources
        ) else {
            return nil
        }
        let account = appState?.activeAccountRef ?? ""
        let addressed = session.addressedAgentAccountIdHex ?? ""
        return "\(account)|\(agents.chat.groupIdHex())|\(addressed)|/\(session.query)"
    }

    func candidates(
        for draft: String,
        selectionUTF16: NSRange?
    ) -> [AgentSlashCommandCandidate] {
        let sources = eligibleSources()
        guard !sources.isEmpty,
              let session = activeSession(
                  for: draft,
                  selectionUTF16: selectionUTF16,
                  sources: sources
              ) else {
            return []
        }
        let multiAgent = isMultiAgentChat(sources: sources)
        return AgentSlashCommandQuery.candidates(
            from: sources,
            matching: session.query,
            addressedAgentAccountIdHex: session.addressedAgentAccountIdHex,
            showsAgentName: multiAgent
        )
    }

    func apply(
        _ candidate: AgentSlashCommandCandidate,
        to draft: inout String,
        selectionUTF16: NSRange?
    ) -> Int? {
        let sources = eligibleSources()
        guard let session = activeSession(
            for: draft,
            selectionUTF16: selectionUTF16,
            sources: sources
        ) else {
            return nil
        }
        let candidateKey = candidate.agentAccountIdHex.lowercased()
        // Reject stale candidate taps if the leading mention addresses a different agent
        // or the agent is no longer eligible in this conversation.
        if let addressed = session.addressedAgentAccountIdHex, addressed != candidateKey {
            return nil
        }
        guard let matchedSource = sources.first(where: { $0.agentAccountIdHex.lowercased() == candidateKey }) else {
            return nil
        }

        let explicitDisplayName: String? = if session.addressedAgentAccountIdHex == nil,
                                              isMultiAgentChat(sources: sources) {
            matchedSource.agentDisplayName
        } else {
            nil
        }

        let oldDraft = draft
        let result = AgentSlashCommandQuery.replacing(
            session: session,
            in: oldDraft,
            with: candidate.name,
            explicitAgentDisplayName: explicitDisplayName,
            explicitAgentAccountIdHex: candidate.agentAccountIdHex
        )
        draft = result.text

        let candidateNpub = IdentityPresentation.canonicalNpub(accountIdHex: candidate.agentAccountIdHex) ?? ""
        var leadingMention: (displayName: String, npub: String)?
        if let insertedName = result.insertedLeadingMentionDisplayName, !candidateNpub.isEmpty {
            leadingMention = (insertedName, candidateNpub)
        } else if session.addressedAgentAccountIdHex == candidateKey,
                  !candidateNpub.isEmpty,
                  !mentions.selectedMentions.contains(where: { $0.utf16Location == 0 }),
                  NostrMentionScanner.canonicalNpub(in: result.text, at: result.text.startIndex) == nil {
            // If the user free-typed `@DisplayName /cmd` (any casing) without picking from
            // the `@` menu, bind that exact leading token to the selected agent's npub so
            // ComposerMentionCanonicalizer serializes it reliably on send.
            let nsResult = result.text as NSString
            let safeStart = min(max(0, session.tokenStartUTF16), nsResult.length)
            let leadingSlice = nsResult.substring(to: safeStart)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if leadingSlice.hasPrefix("@") {
                let typedName = String(leadingSlice.dropFirst())
                if !typedName.isEmpty {
                    leadingMention = (typedName, candidateNpub)
                }
            }
        }
        mentions.applyProgrammaticReplacement(
            replacedRangeUTF16: result.replacedRangeUTF16,
            replacementUTF16Length: result.replacementUTF16Length,
            leadingMention: leadingMention,
            from: oldDraft,
            to: result.text
        )
        return result.caretUTF16Location
    }

    private func activeSession(
        for draft: String,
        selectionUTF16: NSRange?,
        sources: [AgentSlashCommandQuery.SourceSession]
    ) -> AgentSlashCommandQuery.Session? {
        guard AgentSlashCommandQuery.mightContainActiveToken(in: draft) else { return nil }
        let selectedMentions = mentions.captureDraftState(for: draft).selectedMentions
        var leadingCandidates: [AgentSlashCommandQuery.LeadingMentionCandidate] = []
        var seenAccounts: Set<String> = []
        for source in sources {
            let key = source.agentAccountIdHex.lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(accountIdHex: key, displayName: source.agentDisplayName))
            }
        }
        // Include non-agent members as well so free-typing `@Human /cmd` resolves
        // to that member and returns no agent commands instead of falling back.
        for member in roster.details where !member.isSelf {
            let key = GroupMemberDetailsPresentation.profileAccountIdHex(for: member).lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(
                    accountIdHex: key,
                    displayName: agents.chat.displayName(key)
                ))
            }
        }
        for member in roster.members where !member.local {
            let key = (member.account ?? member.memberIdHex).lowercased()
            if seenAccounts.insert(key).inserted {
                leadingCandidates.append(.init(
                    accountIdHex: key,
                    displayName: agents.chat.displayName(key)
                ))
            }
        }
        return AgentSlashCommandQuery.active(
            in: draft,
            selectionUTF16: selectionUTF16,
            selectedMentions: selectedMentions,
            leadingMentionCandidates: leadingCandidates
        )
    }

    private func eligibleSources() -> [AgentSlashCommandQuery.SourceSession] {
        let rosterIds = currentNonLocalMemberAccountIds()
        let enforceRoster = roster.isResolved || !rosterIds.isEmpty
        return agents.latestSessions.compactMap { proj in
            guard let body = proj.sessionBody, !body.commands.isEmpty else { return nil }
            let senderKey = proj.sender.lowercased()
            if enforceRoster, !rosterIds.contains(senderKey) { return nil }
            return AgentSlashCommandQuery.SourceSession(
                agentAccountIdHex: proj.sender,
                agentDisplayName: agents.chat.displayName(proj.sender),
                commands: body.commands
            )
        }
    }

    private func currentNonLocalMemberAccountIds() -> Set<String> {
        if !roster.details.isEmpty {
            return Set(
                roster.details
                    .filter { !$0.isSelf }
                    .map { GroupMemberDetailsPresentation.profileAccountIdHex(for: $0).lowercased() }
            )
        }
        return Set(
            roster.members
                .filter { !$0.local }
                .map { ($0.account ?? $0.memberIdHex).lowercased() }
        )
    }

    private func isMultiAgentChat(sources: [AgentSlashCommandQuery.SourceSession]) -> Bool {
        var agentIds = Set(sources.map { $0.agentAccountIdHex.lowercased() })
        let rosterIds = currentNonLocalMemberAccountIds()
        let enforceRoster = roster.isResolved || !rosterIds.isEmpty
        for participant in agents.participants {
            let key = participant.agentAccountIdHex.lowercased()
            if !enforceRoster || rosterIds.contains(key) {
                agentIds.insert(key)
            }
        }
        return agentIds.count >= 2
    }
}
