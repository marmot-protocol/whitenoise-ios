import Foundation
import MarmotKit

nonisolated enum ComposerText {
    private static let whitespacesAndNewlines = CharacterSet.whitespacesAndNewlines

    static func hasNonWhitespaceScalar(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            if scalar.value < 0x80 {
                return !(scalar.value == 0x20 || (0x09...0x0D).contains(scalar.value))
            }
            return !whitespacesAndNewlines.contains(scalar)
        }
    }
}

struct ComposerMentionCandidate: Identifiable, Equatable {
    let id: String
    let memberIdHex: String
    let displayName: String
    let npub: String
    let avatarPictureURL: URL?

    // Lowercased forms of the stable match fields, precomputed once at
    // construction. `filter` runs on every keystroke while composing a
    // mention; caching these avoids re-lowercasing/re-allocating per
    // candidate on the MainActor typing hot path (see issue #300).
    let displayNameLowercased: String
    let npubLowercased: String
    let memberIdHexLowercased: String

    init(details: GroupMemberDetailsFfi, appState: AppState) {
        memberIdHex = details.memberIdHex
        npub = details.npub
        let accountIdHex = GroupMemberDetailsPresentation.profileAccountIdHex(for: details)
        displayName = IdentityPresentation.text(
            accountIdHex: accountIdHex,
            knownName: appState.contactNickname(forAccountIdHex: accountIdHex)
                ?? ContentSanitizer.displayName(details.displayName)
                ?? appState.knownDisplayName(forAccountIdHex: accountIdHex)
        )
        avatarPictureURL = appState.avatarURL(forAccountIdHex: accountIdHex)
        id = memberIdHex
        displayNameLowercased = displayName.lowercased()
        npubLowercased = npub.lowercased()
        memberIdHexLowercased = memberIdHex.lowercased()
    }

    init?(member: AppGroupMemberRecordFfi, appState: AppState) {
        guard !member.local else { return nil }
        let accountHex = member.account ?? member.memberIdHex
        guard let npub = NostrProfileReference.npub(fromAccountIdHex: accountHex)
        else { return nil }
        memberIdHex = member.memberIdHex
        self.npub = npub
        displayName = appState.displayName(forAccountIdHex: accountHex)
        avatarPictureURL = appState.avatarURL(forAccountIdHex: accountHex)
        id = memberIdHex
        displayNameLowercased = displayName.lowercased()
        npubLowercased = self.npub.lowercased()
        memberIdHexLowercased = memberIdHex.lowercased()
    }
}

enum ComposerMentionQuery {
    struct Session: Equatable {
        let atIndex: String.Index
        let query: String

        func replacementRange(in draft: String) -> Range<String.Index> {
            atIndex..<draft.endIndex
        }
    }

    static let maxVisibleCandidates = 8
    private static let completeNpubBodyLength = 58

    static func active(in draft: String) -> Session? {
        guard let atIndex = draft.lastIndex(of: "@") else { return nil }
        if atIndex > draft.startIndex {
            let before = draft[draft.index(before: atIndex)]
            guard before.isWhitespace || before.isNewline else { return nil }
        }
        let queryStart = draft.index(after: atIndex)
        guard queryStart <= draft.endIndex else { return nil }
        let query = String(draft[queryStart...])
        guard !query.contains(where: \.isWhitespace) else { return nil }
        guard !query.contains(where: \.isNewline) else { return nil }
        return Session(atIndex: atIndex, query: query)
    }

    static func looksLikeCompleteNpub(_ query: String) -> Bool {
        query.hasPrefix("npub1") && query.count >= 5 + completeNpubBodyLength
    }

    static func filter(_ candidates: [ComposerMentionCandidate], matching query: String)
        -> [ComposerMentionCandidate]
    {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [ComposerMentionCandidate]
        if trimmed.isEmpty {
            filtered = candidates
        } else {
            let needle = trimmed.lowercased()
            filtered = candidates.filter { candidate in
                candidate.displayNameLowercased.contains(needle)
                    || candidate.npubLowercased.contains(needle)
                    || candidate.memberIdHexLowercased.contains(needle)
            }
        }
        return Array(filtered.prefix(maxVisibleCandidates))
    }

    static func replacing(
        session: Session,
        in draft: String,
        with displayName: String
    ) -> String {
        var updated = draft
        updated.replaceSubrange(session.replacementRange(in: draft), with: "@\(displayName) ")
        return updated
    }
}

nonisolated struct ComposerMentionSelection: Equatable, Sendable {
    var utf16Location: Int
    let utf16Length: Int
    let displayName: String
    let npub: String
}

nonisolated enum ComposerMentionRosterResolution: Equatable, Sendable {
    case unresolved
    case resolved
}

nonisolated struct ComposerMentionDraftState: Equatable, Sendable {
    let draft: String
    let selectedMentions: [ComposerMentionSelection]

    init(draft: String, selectedMentions: [ComposerMentionSelection]) {
        self.draft = draft
        self.selectedMentions = selectedMentions
    }

    init(
        canonicalText: String,
        mentionDisplayName: MarkdownMentionResolver?
    ) {
        let projection = CanonicalMentionDisplayProjection.project(canonicalText) { npub in
            mentionDisplayName?(MarkdownNostrEntityFfi(hrp: .npub, bech32: npub))
        }
        draft = projection.text
        selectedMentions = projection.selectedMentions
    }

    var canonicalText: String {
        ComposerMentionCanonicalizer.canonicalize(
            draft,
            candidates: [],
            selectedMentions: selectedMentions,
            rosterResolution: .unresolved
        )
    }
}

/// Converts canonical `@npub...` references back to display-name mentions
/// without losing the identity bound to each rendered occurrence.
nonisolated struct CanonicalMentionDisplayProjection: Equatable, Sendable {
    let text: String
    let selectedMentions: [ComposerMentionSelection]

    static func project(
        _ text: String,
        displayName: (String) -> String?
    ) -> CanonicalMentionDisplayProjection {
        guard text.contains("@") else {
            return CanonicalMentionDisplayProjection(text: text, selectedMentions: [])
        }

        var projected = ""
        var selections: [ComposerMentionSelection] = []
        var index = text.startIndex
        while index < text.endIndex {
            if let match = canonicalMention(in: text, at: index),
               let name = ContentSanitizer.displayName(displayName(match.npub)) {
                let location = projected.utf16.count
                let rendered = "@\(name)"
                projected += rendered
                selections.append(ComposerMentionSelection(
                    utf16Location: location,
                    utf16Length: rendered.utf16.count,
                    displayName: name,
                    npub: match.npub
                ))
                index = match.endIndex
                continue
            }
            projected.append(text[index])
            index = text.index(after: index)
        }

        return CanonicalMentionDisplayProjection(text: projected, selectedMentions: selections)
    }

    static func canonicalMention(in text: String, at index: String.Index) -> (npub: String, endIndex: String.Index)? {
        guard text[index] == "@", NostrMentionScanner.leftBoundaryAllowsMention(at: index, in: text) else { return nil }
        return NostrMentionScanner.canonicalNpub(in: text, at: index).map { ($0.npub, $0.endIndex) }
    }
}

/// Keeps selected mention identities attached to the text occurrence the user
/// tapped. Edits outside a token shift its UTF-16 range; edits touching a token
/// discard the binding so ambiguous free text always fails closed.
nonisolated enum ComposerMentionSelectionTracker {
    static func reconcile(
        _ selections: [ComposerMentionSelection],
        from oldText: String,
        to newText: String
    ) -> [ComposerMentionSelection] {
        guard !selections.isEmpty else { return [] }
        let newUnits = Array(newText.utf16)
        guard oldText != newText else {
            return selections.filter { selectionIsPresent($0, in: newUnits) }
        }

        let oldUnits = Array(oldText.utf16)
        var commonPrefix = 0
        while commonPrefix < oldUnits.count,
              commonPrefix < newUnits.count,
              oldUnits[commonPrefix] == newUnits[commonPrefix] {
            commonPrefix += 1
        }

        var commonSuffix = 0
        while commonSuffix < oldUnits.count - commonPrefix,
              commonSuffix < newUnits.count - commonPrefix {
            let oldIndex = oldUnits.count - commonSuffix - 1
            let newIndex = newUnits.count - commonSuffix - 1
            guard oldUnits[oldIndex] == newUnits[newIndex] else { break }
            commonSuffix += 1
        }

        let oldChangeEnd = oldUnits.count - commonSuffix
        let newChangeEnd = newUnits.count - commonSuffix
        let delta = newChangeEnd - oldChangeEnd
        let ambiguousNames = Set(selections.lazy.map(\.displayName).filter { displayName in
            let token = "@\(displayName)"
            let oldCount = occurrenceCount(of: token, in: oldText)
            let newCount = occurrenceCount(of: token, in: newText)
            // Prefix/suffix inference cannot tell which identical token was
            // inserted or removed. Discard every affected binding rather than
            // attach a tapped identity to the wrong surviving occurrence.
            return oldCount != newCount && max(oldCount, newCount) > 1
        })

        return selections.compactMap { selection in
            guard !ambiguousNames.contains(selection.displayName) else { return nil }
            let selectionEnd = selection.utf16Location + selection.utf16Length
            var adjusted = selection
            if selectionEnd <= commonPrefix {
                // The edit is entirely after this token.
            } else if selection.utf16Location >= oldChangeEnd {
                adjusted.utf16Location += delta
            } else {
                return nil
            }
            return selectionIsPresent(adjusted, in: newUnits) ? adjusted : nil
        }
    }

    private static func selectionIsPresent(_ selection: ComposerMentionSelection, in units: [UInt16]) -> Bool {
        let end = selection.utf16Location + selection.utf16Length
        guard selection.utf16Location >= 0, selection.utf16Length >= 0, end <= units.count else { return false }
        let token = String(decoding: units[selection.utf16Location..<end], as: UTF16.self)
        return token == "@\(selection.displayName)"
    }

    private static func occurrenceCount(of token: String, in text: String) -> Int {
        let haystack = text as NSString
        var searchRange = NSRange(location: 0, length: haystack.length)
        var count = 0
        while searchRange.length > 0 {
            let match = haystack.range(of: token, options: [], range: searchRange)
            guard match.location != NSNotFound else { break }
            count += 1
            let nextLocation = NSMaxRange(match)
            searchRange = NSRange(location: nextLocation, length: haystack.length - nextLocation)
        }
        return count
    }
}

nonisolated enum ComposerMentionCanonicalizer {
    struct PreparedCandidates {
        struct Entry {
            let displayName: String
            let displayNameCount: Int
            /// Non-nil when every valid candidate sharing `displayName` has the
            /// same npub; nil marks an ambiguous name that must fail closed.
            let uniqueNpub: String?
        }

        private enum NameResolution {
            case unique(String)
            case ambiguous
        }

        let entries: [Entry]
        let validNpubs: Set<String>

        static let empty = PreparedCandidates(entries: [], validNpubs: [])

        init(candidates: [ComposerMentionCandidate]) {
            var resolutions: [String: NameResolution] = [:]
            var orderedNames: [String] = []
            var validNpubs: Set<String> = []

            for candidate in candidates {
                guard !candidate.npub.isEmpty,
                      ComposerText.hasNonWhitespaceScalar(candidate.displayName)
                else { continue }
                validNpubs.insert(candidate.npub)
                switch resolutions[candidate.displayName] {
                case nil:
                    resolutions[candidate.displayName] = .unique(candidate.npub)
                    orderedNames.append(candidate.displayName)
                case .unique(let existing) where existing == candidate.npub:
                    break
                case .unique, .ambiguous:
                    resolutions[candidate.displayName] = .ambiguous
                }
            }

            self.validNpubs = validNpubs
            self.entries = orderedNames
                .map { name in
                    let uniqueNpub: String? = switch resolutions[name] {
                    case .unique(let npub): npub
                    case .ambiguous, nil: nil
                    }
                    return Entry(
                        displayName: name,
                        displayNameCount: name.count,
                        uniqueNpub: uniqueNpub
                    )
                }
                .sorted { lhs, rhs in
                    lhs.displayNameCount > rhs.displayNameCount
                }
        }

        private init(entries: [Entry], validNpubs: Set<String>) {
            self.entries = entries
            self.validNpubs = validNpubs
        }
    }

    static func canonicalize(
        _ text: String,
        candidates: [ComposerMentionCandidate],
        selectedMentions: [ComposerMentionSelection] = [],
        rosterResolution: ComposerMentionRosterResolution = .resolved
    ) -> String {
        guard text.contains("@") else { return text }
        return canonicalize(
            text,
            prepared: PreparedCandidates(candidates: candidates),
            selectedMentions: selectedMentions,
            rosterResolution: rosterResolution
        )
    }

    static func canonicalize(
        _ text: String,
        prepared: PreparedCandidates,
        selectedMentions: [ComposerMentionSelection] = [],
        rosterResolution: ComposerMentionRosterResolution = .resolved
    ) -> String {
        guard text.contains("@") else { return text }

        var canonical = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "@", NostrMentionScanner.leftBoundaryAllowsMention(at: index, in: text) {
                let token: String
                let endIndex: String.Index
                if let match = NostrMentionScanner.canonicalNpub(in: text, at: index) {
                    token = "@\(match.npub)"
                    endIndex = match.endIndex
                } else if let match = matchCandidate(
                    in: text,
                    at: index,
                    prepared: prepared,
                    selectedMentions: selectedMentions,
                    rosterResolution: rosterResolution
                ) {
                    token = "@\(match.npub)"
                    endIndex = match.endIndex
                } else {
                    token = ""
                    endIndex = index
                }
                if !token.isEmpty {
                    canonical += token
                    index = endIndex
                    continue
                }
            }
            canonical.append(text[index])
            index = text.index(after: index)
        }
        return canonical
    }

    private static func matchCandidate(
        in text: String,
        at atIndex: String.Index,
        prepared: PreparedCandidates,
        selectedMentions: [ComposerMentionSelection],
        rosterResolution: ComposerMentionRosterResolution
    ) -> (npub: String, endIndex: String.Index)? {
        switch selectedMention(
            in: text,
            at: atIndex,
            validNpubs: prepared.validNpubs,
            selectedMentions: selectedMentions,
            rosterResolution: rosterResolution
        ) {
        case .resolved(let npub, let endIndex):
            return (npub, endIndex)
        case .rejected:
            return nil
        case .none:
            break
        }

        let nameStart = text.index(after: atIndex)
        for entry in prepared.entries {
            guard text[nameStart...].hasPrefix(entry.displayName) else { continue }
            let nameEnd = text.index(nameStart, offsetBy: entry.displayNameCount)
            guard rightBoundaryAllowsMention(at: nameEnd, in: text) else { continue }
            guard let npub = entry.uniqueNpub else { return nil }
            return (npub, nameEnd)
        }
        return nil
    }

    private enum SelectedMentionResolution {
        case none
        case resolved(npub: String, endIndex: String.Index)
        case rejected
    }

    private static func selectedMention(
        in text: String,
        at atIndex: String.Index,
        validNpubs: Set<String>,
        selectedMentions: [ComposerMentionSelection],
        rosterResolution: ComposerMentionRosterResolution
    ) -> SelectedMentionResolution {
        let location = text[..<atIndex].utf16.count
        guard let selected = selectedMentions.first(where: { $0.utf16Location == location }) else {
            return .none
        }

        let rendered = "@\(selected.displayName)"
        guard selected.utf16Length == rendered.utf16.count,
              text[atIndex...].hasPrefix(rendered),
              let endIndex = text.index(
                  atIndex,
                  offsetBy: rendered.count,
                  limitedBy: text.endIndex
              ),
              rightBoundaryAllowsMention(at: endIndex, in: text)
        else { return .none }

        switch rosterResolution {
        case .unresolved:
            // This binding was persisted when the user picked a concrete
            // member. Preserve that identity while the asynchronous roster
            // snapshot is unavailable; free-typed names never enter here.
            guard NostrProfileReference.pubkeyHex(fromBech32: selected.npub) != nil else {
                return .rejected
            }
            return .resolved(npub: selected.npub, endIndex: endIndex)
        case .resolved:
            // Match by stable identity rather than the member's current
            // display name so a profile rename cannot detach a saved draft.
            guard validNpubs.contains(selected.npub) else {
                return .rejected
            }
            return .resolved(npub: selected.npub, endIndex: endIndex)
        }
    }

    private static func rightBoundaryAllowsMention(at index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex else { return true }
        return NostrMentionScanner.isBoundary(text[index])
    }
}

/// Identifies the inputs the cached `@`-mention candidate list was built from.
/// Both generations are monotonic: `rosterGeneration` bumps on group
/// membership/admin changes, `profileGeneration` bumps when resolved
/// display-name/avatar/npub data refreshes. A change in either invalidates the
/// cache so freshly resolved names still surface in autocomplete. Non-private so
/// the invalidation contract can be unit-tested (#300).
nonisolated struct MentionCandidateCacheKey: Equatable {
    let rosterGeneration: UInt64
    let profileGeneration: Int
}

/// Builds + caches the conversation's `@`-mention candidate list and applies a
/// selection back into the draft. Extracted from `ConversationViewModel`: it
/// reads the roster (passed per call) but owns no conversation state beyond the
/// keystroke-hot-path cache, which invalidates on roster/profile generation
/// changes (#300).
@MainActor
final class ComposerMentionController {
    private var cachedCandidates: [ComposerMentionCandidate]?
    private var cachedPreparedCandidates: ComposerMentionCanonicalizer.PreparedCandidates?
    private var cachedKey: MentionCandidateCacheKey?
    private(set) var selectedMentions: [ComposerMentionSelection] = []
    private var observedDraft: String?

    func candidates(
        for draft: String,
        appState: AppState?,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        rosterGeneration: UInt64
    ) -> [ComposerMentionCandidate] {
        synchronizeSelections(with: draft)
        guard let appState,
              let session = ComposerMentionQuery.active(in: draft),
              !ComposerMentionQuery.looksLikeCompleteNpub(session.query)
        else { return [] }
        return ComposerMentionQuery.filter(
            allCandidates(
                appState: appState,
                members: members,
                groupMemberDetails: groupMemberDetails,
                rosterGeneration: rosterGeneration
            ),
            matching: session.query
        )
    }

    func applySelection(_ candidate: ComposerMentionCandidate, to draft: inout String) {
        synchronizeSelections(with: draft)
        guard let session = ComposerMentionQuery.active(in: draft) else { return }
        let updated = ComposerMentionQuery.replacing(
            session: session,
            in: draft,
            with: candidate.displayName
        )
        selectedMentions = ComposerMentionSelectionTracker.reconcile(
            selectedMentions,
            from: draft,
            to: updated
        )
        if !candidate.npub.isEmpty {
            let location = draft[..<session.atIndex].utf16.count
            let length = "@\(candidate.displayName)".utf16.count
            let end = location + length
            selectedMentions.removeAll {
                max(location, $0.utf16Location) < min(end, $0.utf16Location + $0.utf16Length)
            }
            selectedMentions.append(ComposerMentionSelection(
                utf16Location: location,
                utf16Length: length,
                displayName: candidate.displayName,
                npub: candidate.npub
            ))
        }
        observedDraft = updated
        draft = updated
    }

    /// Updates stored mention ranges deterministically for a programmatic range
    /// replacement (such as slash-command insertion), preserving trailing bindings
    /// even when prepending a duplicate display name.
    func applyProgrammaticReplacement(
        replacedRangeUTF16: NSRange,
        replacementUTF16Length: Int,
        leadingMention: (displayName: String, npub: String)?,
        from oldDraft: String,
        to updatedDraft: String
    ) {
        synchronizeSelections(with: oldDraft)
        let replaceStart = replacedRangeUTF16.location
        let replaceEnd = replacedRangeUTF16.location + replacedRangeUTF16.length
        let delta = replacementUTF16Length - replacedRangeUTF16.length

        var updated: [ComposerMentionSelection] = []
        for var selection in selectedMentions {
            let selStart = selection.utf16Location
            let selEnd = selection.utf16Location + selection.utf16Length
            if selEnd <= replaceStart {
                updated.append(selection)
            } else if selStart >= replaceEnd {
                selection.utf16Location += delta
                updated.append(selection)
            }
        }

        if let leadingMention, !leadingMention.npub.isEmpty {
            let token = "@\(leadingMention.displayName)"
            if updatedDraft.hasPrefix(token) {
                let length = token.utf16.count
                updated.removeAll {
                    max(0, $0.utf16Location) < min(length, $0.utf16Location + $0.utf16Length)
                }
                updated.append(ComposerMentionSelection(
                    utf16Location: 0,
                    utf16Length: length,
                    displayName: leadingMention.displayName,
                    npub: leadingMention.npub
                ))
            }
        }

        selectedMentions = updated
        observedDraft = updatedDraft
    }

    func clearSelections() {
        selectedMentions = []
        observedDraft = nil
    }

    func captureDraftState(for draft: String) -> ComposerMentionDraftState {
        synchronizeSelections(with: draft)
        return ComposerMentionDraftState(draft: draft, selectedMentions: selectedMentions)
    }

    func restoreDraftState(_ state: ComposerMentionDraftState) {
        selectedMentions = state.selectedMentions
        observedDraft = state.draft
    }

    func prepareEditingText(
        _ canonicalText: String,
        appState: AppState?,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        rosterGeneration: UInt64
    ) -> String {
        clearSelections()
        guard let appState else {
            observedDraft = canonicalText
            return canonicalText
        }
        let candidates = allCandidates(
            appState: appState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            rosterGeneration: rosterGeneration
        )
        let namesByNpub = Dictionary(
            candidates.map { ($0.npub, $0.displayName) },
            uniquingKeysWith: { first, _ in first }
        )
        let projection = CanonicalMentionDisplayProjection.project(canonicalText) {
            namesByNpub[$0]
        }
        selectedMentions = projection.selectedMentions
        observedDraft = projection.text
        return projection.text
    }

    func outgoingText(
        for text: String,
        appState: AppState?,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        rosterGeneration: UInt64,
        rosterResolution: ComposerMentionRosterResolution
    ) -> String? {
        synchronizeSelections(with: text)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.contains("@") else { return trimmed }
        let normalizedSelections = ComposerMentionSelectionTracker.reconcile(
            selectedMentions,
            from: text,
            to: trimmed
        )
        let prepared = appState.map {
            preparedCandidates(
                appState: $0,
                members: members,
                groupMemberDetails: groupMemberDetails,
                rosterGeneration: rosterGeneration
            )
        } ?? .empty
        return ComposerMentionCanonicalizer.canonicalize(
            trimmed,
            prepared: prepared,
            selectedMentions: normalizedSelections,
            rosterResolution: rosterResolution
        )
    }

    private func synchronizeSelections(with draft: String) {
        guard let observedDraft else {
            self.observedDraft = draft
            return
        }
        selectedMentions = ComposerMentionSelectionTracker.reconcile(
            selectedMentions,
            from: observedDraft,
            to: draft
        )
        self.observedDraft = draft
    }

    private func preparedCandidates(
        appState: AppState,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        rosterGeneration: UInt64
    ) -> ComposerMentionCanonicalizer.PreparedCandidates {
        let candidates = allCandidates(
            appState: appState,
            members: members,
            groupMemberDetails: groupMemberDetails,
            rosterGeneration: rosterGeneration
        )
        if let cachedPreparedCandidates {
            return cachedPreparedCandidates
        }
        let prepared = ComposerMentionCanonicalizer.PreparedCandidates(candidates: candidates)
        cachedPreparedCandidates = prepared
        return prepared
    }

    private func allCandidates(
        appState: AppState,
        members: [AppGroupMemberRecordFfi],
        groupMemberDetails: [GroupMemberDetailsFfi],
        rosterGeneration: UInt64
    ) -> [ComposerMentionCandidate] {
        let key = MentionCandidateCacheKey(
            rosterGeneration: rosterGeneration,
            profileGeneration: appState.profileRefreshGeneration
        )
        if let cachedCandidates, cachedKey == key {
            return cachedCandidates
        }
        let candidates: [ComposerMentionCandidate]
        if !groupMemberDetails.isEmpty {
            candidates = groupMemberDetails
                .filter { !$0.isSelf }
                .map { ComposerMentionCandidate(details: $0, appState: appState) }
        } else {
            candidates = members.compactMap { ComposerMentionCandidate(member: $0, appState: appState) }
        }
        cachedCandidates = candidates
        cachedPreparedCandidates = nil
        cachedKey = key
        return candidates
    }
}
