import Foundation
import MarmotKit

/// Compact banner shown at the top of `ChatsListView` ONLY when the active
/// account has an active `.critical` relay health warning.
nonisolated struct RelayHealthCriticalBannerPresentation: Equatable, Sendable {
    let title: String
    let message: String
    let actionTitle: String
}

/// Pure, unit-testable presentation models for MDK's per-account relay health,
/// NIP-11 capability summaries, warning dismissal, and consent-gated relay
/// repair proposals.
nonisolated enum RelayHealthPresentation {
    // MARK: - Chats Critical Banner

    /// Returns a banner model ONLY when `health?.activeHighestSeverity == .critical`.
    /// Returns `nil` for `.warning`, `.notice`, `nil`, loading, or offline states.
    static func criticalBanner(
        for health: AccountRelayHealthFfi?
    ) -> RelayHealthCriticalBannerPresentation? {
        guard let health, health.activeHighestSeverity == .critical else { return nil }
        let activeCritical = sortedWarnings(from: health.warnings)
            .first { !$0.dismissed && $0.severity == .critical }
        let title = warningTitle(for: activeCritical?.kind ?? .noAllowedInboxRelay)
        let message: String = switch activeCritical?.kind {
        case .inboxListEmpty:
            L10n.string("Your published inbox relay list is empty, so people can’t send you new chat invitations.")
        case .allInboxRelaysUnreachable:
            L10n.string("None of your inbox relays can be reached right now, so new chat invitations may not arrive.")
        case .noAllowedInboxRelay:
            L10n.string("Your inbox relays need attention so people can send you new chat invitations.")
        default:
            L10n.string("Your relay settings need attention so new chat invitations can reach this device.")
        }
        return RelayHealthCriticalBannerPresentation(
            title: title,
            message: message,
            actionTitle: L10n.string("Fix Relays")
        )
    }

    // MARK: - Severity Ordering & Warning Presentation

    static func severityRank(_ severity: RelayWarningSeverityFfi) -> Int {
        switch severity {
        case .critical: 3
        case .warning: 2
        case .notice: 1
        }
    }

    static func severityLabel(_ severity: RelayWarningSeverityFfi) -> String {
        switch severity {
        case .critical: L10n.string("Critical")
        case .warning: L10n.string("Warning")
        case .notice: L10n.string("Notice")
        }
    }

    /// Stable sort from highest severity (`.critical`) down to `.notice`,
    /// preserving MDK's relative order within the same severity tier.
    static func sortedWarnings(
        from warnings: [AccountRelayWarningFfi]
    ) -> [AccountRelayWarningFfi] {
        warnings
            .enumerated()
            .sorted { lhs, rhs in
                let leftRank = severityRank(lhs.element.severity)
                let rightRank = severityRank(rhs.element.severity)
                if leftRank != rightRank {
                    return leftRank > rightRank
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    struct WarningItem: Identifiable, Equatable, Sendable {
        let id: String
        let kind: RelayWarningKindFfi
        let severity: RelayWarningSeverityFfi
        let severityLabel: String
        let title: String
        let message: String
        let affectedRelays: [String]
        let affectedRelaysFingerprint: String
        let dismissed: Bool
        let isDismissible: Bool
    }

    static func warningID(_ warning: AccountRelayWarningFfi) -> String {
        "\(warningKindKey(warning.kind)):\(severityRank(warning.severity)):\(warning.affectedRelaysFingerprint)"
    }

    static func warningItems(from health: AccountRelayHealthFfi) -> [WarningItem] {
        sortedWarnings(from: health.warnings).map(warningItem(for:))
    }

    static func activeWarnings(from health: AccountRelayHealthFfi) -> [WarningItem] {
        sortedWarnings(from: health.warnings.filter { !$0.dismissed }).map(warningItem(for:))
    }

    static func dismissedWarnings(from health: AccountRelayHealthFfi) -> [WarningItem] {
        sortedWarnings(from: health.warnings.filter(\.dismissed)).map(warningItem(for:))
    }

    static func dismissedWarningCount(from health: AccountRelayHealthFfi) -> Int {
        health.warnings.filter(\.dismissed).count
    }

    static func warningItem(for warning: AccountRelayWarningFfi) -> WarningItem {
        let affected = warning.relays.compactMap { relayDisplayHost($0) }
        return WarningItem(
            id: warningID(warning),
            kind: warning.kind,
            severity: warning.severity,
            severityLabel: severityLabel(warning.severity),
            title: warningTitle(for: warning.kind),
            message: warningMessage(for: warning),
            affectedRelays: affected,
            affectedRelaysFingerprint: warning.affectedRelaysFingerprint,
            dismissed: warning.dismissed,
            isDismissible: warning.severity != .critical
        )
    }

    static func warningTitle(for kind: RelayWarningKindFfi) -> String {
        switch kind {
        case .inboxListEmpty:
            L10n.string("No inbox relays published")
        case .noAllowedInboxRelay:
            L10n.string("No usable inbox relay")
        case .inboxRelaysNotAllowed:
            L10n.string("Some inbox relays aren’t allowed")
        case .singleInboxRelay:
            L10n.string("Only one working inbox relay")
        case .inboxRelayFailing:
            L10n.string("Inbox relay refused connection")
        case .tooManyInboxRelays:
            L10n.string("Too many inbox relays")
        case .tooManyRelays:
            L10n.string("Too many relays")
        case .inboxRelayUnreachable:
            L10n.string("Inbox relay unreachable")
        case .allInboxRelaysUnreachable:
            L10n.string("All inbox relays are unreachable")
        case .nip65RelayUnreachable:
            L10n.string("Account relay unreachable")
        case .nip65RelaysNotAllowed:
            L10n.string("Some account relays aren’t allowed")
        case .relayEventLimitTooSmall:
            L10n.string("Relay message size limit is low")
        case .inboxRelayRestrictsSenders:
            L10n.string("Inbox relay restricts senders")
        case .relayRequiresHighPow:
            L10n.string("Relay requires high proof of work")
        }
    }

    static func warningMessage(for warning: AccountRelayWarningFfi) -> String {
        switch warning.kind {
        case .inboxListEmpty:
            return L10n.string("Your published inbox relay list is empty, so people can’t send you new chat invitations.")
        case .noAllowedInboxRelay:
            return L10n.string("None of your published inbox relays can receive invitations right now. Fix your inbox relays so people can invite you to chats.")
        case .inboxRelaysNotAllowed:
            return L10n.string("Some relays in your inbox list are retired, invalid, or unsafe. Invitations sent only to them won’t reach this device.")
        case .singleInboxRelay:
            return L10n.string("Adding a second inbox relay improves reliability if your current relay goes offline.")
        case .inboxRelayFailing:
            return L10n.string("One or more of your inbox relays refused to serve your inbox during the last check.")
        case .tooManyInboxRelays:
            if let observed = warning.observedValue, let recommended = warning.recommendedValue {
                return L10n.formatted(
                    "Your inbox list has %lld relays (recommended: %lld or fewer). Extra inbox relays slow down invitation delivery.",
                    Int64(clamping: observed),
                    Int64(clamping: recommended)
                )
            }
            return L10n.string("Your inbox list has more relays than recommended.")
        case .tooManyRelays:
            if let observed = warning.observedValue, let recommended = warning.recommendedValue {
                return L10n.formatted(
                    "Your relay lists include %lld distinct relays (recommended: %lld or fewer). Using fewer relays improves reliability and battery life.",
                    Int64(clamping: observed),
                    Int64(clamping: recommended)
                )
            }
            return L10n.string("Your relay lists include more relays than recommended.")
        case .inboxRelayUnreachable:
            if let seconds = warning.observedValue, seconds > 0 {
                return L10n.formatted(
                    "One or more inbox relays haven’t been reachable for %@. Invitations sent only there won’t arrive.",
                    formatDuration(seconds: seconds)
                )
            }
            return L10n.string("One or more inbox relays haven’t been reachable. Invitations sent only there won’t arrive.")
        case .allInboxRelaysUnreachable:
            if let seconds = warning.observedValue, seconds > 0 {
                return L10n.formatted(
                    "None of your inbox relays could be reached for at least %@. People can’t send you new chat invitations until a working inbox relay is added.",
                    formatDuration(seconds: seconds)
                )
            }
            return L10n.string("None of your inbox relays could be reached. People can’t send you new chat invitations until a working inbox relay is added.")
        case .nip65RelayUnreachable:
            if let seconds = warning.observedValue, seconds > 0 {
                return L10n.formatted(
                    "One or more account relays haven’t been reachable for %@.",
                    formatDuration(seconds: seconds)
                )
            }
            return L10n.string("One or more account relays haven’t been reachable.")
        case .nip65RelaysNotAllowed:
            return L10n.string("Some relays in your account relay list are retired, invalid, or unsafe and won’t be used.")
        case .relayEventLimitTooSmall:
            if let observed = warning.observedValue, let recommended = warning.recommendedValue {
                return L10n.formatted(
                    "One or more relays limit events to %@ (recommended: at least %@). Large group updates or invitations may be rejected.",
                    formatByteLimit(observed),
                    formatByteLimit(recommended)
                )
            }
            return L10n.string("One or more relays advertise a low maximum event size. Large group updates or invitations may be rejected.")
        case .inboxRelayRestrictsSenders:
            return L10n.string("One or more inbox relays require authentication, payment, or restricted writes, which can block others from sending you chat invitations.")
        case .relayRequiresHighPow:
            if let observed = warning.observedValue, let recommended = warning.recommendedValue {
                return L10n.formatted(
                    "One or more relays require %lld-bit proof of work (recommended: %lld or less), which can slow down or block publishing.",
                    Int64(clamping: observed),
                    Int64(clamping: recommended)
                )
            }
            return L10n.string("One or more relays require high proof of work, which can slow down or block publishing.")
        }
    }

    private static func warningKindKey(_ kind: RelayWarningKindFfi) -> String {
        switch kind {
        case .inboxListEmpty: "inboxListEmpty"
        case .noAllowedInboxRelay: "noAllowedInboxRelay"
        case .inboxRelaysNotAllowed: "inboxRelaysNotAllowed"
        case .singleInboxRelay: "singleInboxRelay"
        case .inboxRelayFailing: "inboxRelayFailing"
        case .tooManyInboxRelays: "tooManyInboxRelays"
        case .tooManyRelays: "tooManyRelays"
        case .inboxRelayUnreachable: "inboxRelayUnreachable"
        case .allInboxRelaysUnreachable: "allInboxRelaysUnreachable"
        case .nip65RelayUnreachable: "nip65RelayUnreachable"
        case .nip65RelaysNotAllowed: "nip65RelaysNotAllowed"
        case .relayEventLimitTooSmall: "relayEventLimitTooSmall"
        case .inboxRelayRestrictsSenders: "inboxRelayRestrictsSenders"
        case .relayRequiresHighPow: "relayRequiresHighPow"
        }
    }

    // MARK: - Per-Relay Health Row & NIP-11 Capabilities

    enum StatusTone: Equatable, Sendable {
        case healthy
        case neutral
        case warning
        case error
    }

    struct CapabilityBadge: Identifiable, Equatable, Sendable {
        let id: String
        let text: String
        let isWarning: Bool
    }

    struct RowPresentation: Identifiable, Equatable, Sendable {
        let id: String
        let displayURL: String
        let roleLabels: [String]
        let statusLabel: String
        let statusSymbol: String
        let statusTone: StatusTone
        let isChecking: Bool
        let faultDetail: String?
        let nip11StatusLabel: String?
        let capabilityBadges: [CapabilityBadge]
        let operatorName: String?
    }

    static func rowPresentation(for row: RelayHealthRowFfi) -> RowPresentation {
        let displayURL = relayDisplayLine(row.url)
        let roleLabels = row.roles.map(roleLabel(for:))
        let status = statusInfo(for: row)
        let faultDetail = row.fault.map(faultLabel(for:))
        let nip11 = capabilitiesSummary(for: row.capabilities, isInbox: row.roles.contains(.inbox))
        let operatorName = row.capabilities.name.flatMap {
            ContentSanitizer.relayDisplayLine($0, maxLength: 120)
        }

        return RowPresentation(
            id: row.url,
            displayURL: displayURL,
            roleLabels: roleLabels,
            statusLabel: status.label,
            statusSymbol: status.symbol,
            statusTone: status.tone,
            isChecking: row.checking,
            faultDetail: faultDetail,
            nip11StatusLabel: nip11.statusLabel,
            capabilityBadges: nip11.badges,
            operatorName: operatorName
        )
    }

    static func roleLabel(for role: RelayRoleFfi) -> String {
        switch role {
        case .inbox: L10n.string("Inbox")
        case .write: L10n.string("Write")
        case .read: L10n.string("Read")
        }
    }

    private static func statusInfo(
        for row: RelayHealthRowFfi
    ) -> (label: String, symbol: String, tone: StatusTone) {
        if row.checking {
            return (L10n.string("Checking…"), "arrow.triangle.2.circlepath", .neutral)
        }
        switch row.state {
        case .healthy:
            return (L10n.string("Healthy"), "checkmark.circle.fill", .healthy)
        case .unchecked:
            return (L10n.string("Unchecked"), "questionmark.circle", .neutral)
        case .suspected:
            // MDK contract: render `.suspected` as "could not verify", never as a failure.
            return (L10n.string("Couldn’t verify"), "exclamationmark.circle.fill", .warning)
        case .failing:
            return (L10n.string("Failing"), "xmark.circle.fill", .error)
        case .notAllowed:
            return (L10n.string("Not allowed"), "nosign", .error)
        }
    }

    static func faultLabel(for fault: RelayHealthFaultFfi) -> String {
        switch fault {
        case .retired:
            L10n.string("Retired relay")
        case .invalid:
            L10n.string("Invalid relay address")
        case .unsafe:
            L10n.string("Unsafe relay address")
        case .authenticationRequired:
            L10n.string("Requires sign-in")
        case .paymentRequired:
            L10n.string("Requires payment")
        case .restricted:
            L10n.string("Access restricted")
        case .unreachable:
            L10n.string("Unreachable")
        case .timedOut:
            L10n.string("Timed out")
        case .unexplained:
            L10n.string("Unexpected response")
        }
    }

    private static func capabilitiesSummary(
        for capabilities: RelayCapabilitiesSummaryFfi,
        isInbox: Bool
    ) -> (statusLabel: String?, badges: [CapabilityBadge]) {
        var badges: [CapabilityBadge] = []

        if let maxBytes = capabilities.effectiveMaxEventBytes {
            badges.append(
                CapabilityBadge(
                    id: "maxEventBytes",
                    text: L10n.formatted("Max event: %@", formatByteLimit(maxBytes)),
                    isWarning: maxBytes < 131_072
                )
            )
        }

        if let minPow = capabilities.minPowDifficulty, minPow > 0 {
            badges.append(
                CapabilityBadge(
                    id: "minPow",
                    text: L10n.formatted("PoW: %lld bits", Int64(minPow)),
                    isWarning: minPow >= 16
                )
            )
        }

        if capabilities.authRequired {
            badges.append(
                CapabilityBadge(
                    id: "authRequired",
                    text: L10n.string("Auth required"),
                    isWarning: isInbox
                )
            )
        }

        if capabilities.paymentRequired {
            badges.append(
                CapabilityBadge(
                    id: "paymentRequired",
                    text: L10n.string("Payment required"),
                    isWarning: isInbox
                )
            )
        }

        if capabilities.restrictedWrites {
            badges.append(
                CapabilityBadge(
                    id: "restrictedWrites",
                    text: L10n.string("Restricted writes"),
                    isWarning: isInbox
                )
            )
        }

        let statusLabel: String? = switch capabilities.nip11Status {
        case .available:
            nil
        case .unavailable:
            L10n.string("NIP-11 unavailable")
        case .malformed:
            L10n.string("Invalid NIP-11 info")
        case .unknown:
            nil
        }

        return (statusLabel, badges)
    }

    // MARK: - Formatting Helpers

    static func formatByteLimit(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .binary)
    }

    static func formatDuration(seconds: UInt64) -> String {
        if seconds >= 86_400 {
            let days = seconds / 86_400
            return L10n.plural("%lld days", Int64(clamping: days))
        }
        let hours = max(1, seconds / 3_600)
        return L10n.plural("%lld hours", Int64(clamping: hours))
    }

    static func relayDisplayHost(_ endpoint: String) -> String? {
        AccountSetupRelayFindingPresentation.host(endpoint)
    }

    static func relayDisplayLine(_ raw: String) -> String {
        ContentSanitizer.relayDisplayLine(raw, maxLength: 120) ?? L10n.string("Invalid relay")
    }
}

// MARK: - Consent-Gated Relay Repair Presentation

/// Display model for MDK's `RelayRepairProposalFfi` returned by
/// `proposeRelayRepair(accountRef:scope:)`.
///
/// Renders MDK's exact lossless per-list tag diffs (`inboxChanges`,
/// `nip65Changes`) and refuses approval unless those per-list tag diffs are
/// present.
nonisolated struct RelayRepairProposalPresentation: Equatable, Sendable {
    enum ChangeKind: Equatable, Sendable {
        case added
        case removed
        case retained
    }

    struct ChangeRow: Identifiable, Equatable, Sendable {
        let id: String
        let kind: ChangeKind
        let title: String
        let detail: String?
        /// Sanitized ordered raw tag representation when a tag carries extra
        /// fields beyond a standard relay entry or is a preserved non-relay tag.
        let rawTagDetail: String?
        let roleLabels: [String]
        let reasonText: String?
    }

    let proposal: RelayRepairProposalFfi
    let mode: RelayRepairModeFfi
    let inboxRows: [ChangeRow]
    let nip65Rows: [ChangeRow]
    /// True when any tag field or field list exceeded the display budget so the
    /// complete tag could not be shown verbatim; requires manual review.
    let hasTruncatedRawFields: Bool

    init(proposal: RelayRepairProposalFfi) {
        self.proposal = proposal
        self.mode = proposal.mode
        let inbox = Self.tagRows(proposal.inboxChanges, prefix: "inbox")
        let nip65 = Self.tagRows(proposal.nip65Changes, prefix: "nip65")
        self.inboxRows = inbox.rows
        self.nip65Rows = nip65.rows
        self.hasTruncatedRawFields = inbox.truncated || nip65.truncated
    }

    /// Approval requires `.applicable`, a lossless per-list diff accounting for
    /// published tags, and no truncated raw fields (every changed/retained tag
    /// must be completely inspectable before confirmation).
    var canApply: Bool {
        mode == .applicable && hasPerListDiffs && !hasTruncatedRawFields
    }

    var isManualReview: Bool {
        mode == .manualReview
    }

    var isNoChanges: Bool {
        mode == .noChanges
    }

    /// True when the lossless per-list tag diffs contain at least one entry.
    var hasPerListDiffs: Bool {
        !inboxRows.isEmpty || !nip65Rows.isEmpty
    }

    static func reasonDescription(for reason: RelayRepairReasonFfi) -> String {
        switch reason {
        case .retired:
            L10n.string("This relay is no longer supported.")
        case .invalid:
            L10n.string("This isn’t a valid relay address.")
        case .unsafe:
            L10n.string("This relay isn’t safe to connect to.")
        case .failing:
            L10n.string("This relay refused to serve your account.")
        case .persistentlyUnreachable:
            L10n.string("This relay has been persistently unreachable.")
        case .eventLimitTooSmall:
            L10n.string("This relay’s message size limit is too small.")
        case .restrictsSenders:
            L10n.string("This relay restricts who can send you invitations.")
        case .requiresHighPow:
            L10n.string("This relay requires high proof of work.")
        case .excessCount:
            L10n.string("Reduces your relay list to the recommended count.")
        case .restoresMinimumRedundancy:
            L10n.string("Added to restore reliable relay coverage.")
        }
    }

    private static let maxFieldDisplayLength = 2_048
    private static let maxTagPreviewFields = 16

    /// Escapes a single tag field inside double quotes while preserving exact
    /// spacing and converting control, newline, tab, and invisible/bidi format
    /// scalars to visible `\u{XXXX}` escapes. Keeps hostile Unicode safe to
    /// render without collapsing distinct values like `"a  b"` vs `"a b"`.
    private static func escapedVisibleScalars(_ value: String) -> String {
        var result = String()
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\":
                result.append("\\\\")
            case "\"":
                result.append("\\\"")
            case "\n":
                result.append("\\n")
            case "\r":
                result.append("\\r")
            case "\t":
                result.append("\\t")
            case " ":
                result.append(" ")
            default:
                let category = scalar.properties.generalCategory
                let isUnsafeOrInvisible = scalar.properties.isDefaultIgnorableCodePoint
                    || ContentSanitizer.isInvisibleBlank(scalar)
                    || category == .control
                    || category == .format
                    || category == .lineSeparator
                    || category == .paragraphSeparator
                    || category == .privateUse
                    || category == .surrogate
                    || category == .unassigned
                    || (category == .spaceSeparator && scalar != " ")
                if isUnsafeOrInvisible {
                    result.append(String(format: "\\u{%04X}", scalar.value))
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    /// Renders raw Nostr tag fields in exact order with unambiguous quoting,
    /// visible escapes for control/invisible characters, and explicit
    /// truncation flags when a field or field list exceeds the display budget.
    static func formattedRawFields(_ rawFields: [String]) -> (text: String, truncated: Bool)? {
        guard !rawFields.isEmpty else { return nil }
        let shownFields = rawFields.prefix(maxTagPreviewFields)
        var rendered: [String] = []
        rendered.reserveCapacity(shownFields.count)
        var anyTruncated = false
        for field in shownFields {
            let escaped = escapedVisibleScalars(field)
            if escaped.count > maxFieldDisplayLength {
                anyTruncated = true
                let truncated = String(escaped.prefix(maxFieldDisplayLength))
                rendered.append("\"\(L10n.formatted("%@… (truncated)", truncated))\"")
            } else {
                rendered.append("\"\(escaped)\"")
            }
        }
        let body = rendered.joined(separator: ", ")
        let remaining = rawFields.count - shownFields.count
        if remaining > 0 {
            anyTruncated = true
            return (L10n.formatted("[%@] (+%lld more)", body, Int64(remaining)), true)
        }
        return ("[\(body)]", anyTruncated)
    }

    /// True when a recognized relay tag differs from the standard
    /// `["r", canonicalURL]`, `["relay", canonicalURL]`, or
    /// `["r", canonicalURL, "read"|"write"]` form — including when MDK
    /// canonicalized the raw URL field — so raw fields stay inspectable.
    private static func hasNonStandardRelayRawFields(
        _ change: RelayRepairTagChangeFfi,
        canonicalURL: String
    ) -> Bool {
        let fields = change.rawFields
        guard !fields.isEmpty else { return false }
        let tagName = fields[0]
        if fields.count == 2 && (tagName == "r" || tagName == "relay") && fields[1] == canonicalURL {
            return false
        }
        if fields.count == 3
            && tagName == "r"
            && fields[1] == canonicalURL
            && (fields[2] == "read" || fields[2] == "write") {
            return false
        }
        return true
    }

    private static func tagRows(
        _ changes: [RelayRepairTagChangeFfi],
        prefix: String
    ) -> (rows: [ChangeRow], truncated: Bool) {
        var anyTruncated = false
        let rows: [ChangeRow] = changes.enumerated().map { index, change in
            let kind: ChangeKind = switch change.disposition {
            case .added: .added
            case .removed: .removed
            case .retained: .retained
            }
            let title: String
            let detail: String?
            let rawTagDetail: String?
            if let url = change.url {
                title = RelayHealthPresentation.relayDisplayHost(url)
                    ?? RelayHealthPresentation.relayDisplayLine(url)
                let sanitized = ContentSanitizer.relayDisplayLine(url, maxLength: maxFieldDisplayLength)
                let urlLossyOrTruncated = sanitized != url
                detail = sanitized != title ? sanitized : nil
                if (urlLossyOrTruncated || hasNonStandardRelayRawFields(change, canonicalURL: url)),
                   let formatted = formattedRawFields(change.rawFields) {
                    rawTagDetail = formatted.text
                    anyTruncated = anyTruncated || formatted.truncated
                } else {
                    if urlLossyOrTruncated {
                        anyTruncated = true
                    }
                    rawTagDetail = nil
                }
            } else {
                title = L10n.string("Other entry")
                detail = nil
                if let formatted = formattedRawFields(change.rawFields) {
                    rawTagDetail = formatted.text
                    anyTruncated = anyTruncated || formatted.truncated
                } else {
                    rawTagDetail = nil
                }
            }
            return ChangeRow(
                id: "\(prefix)-\(index)",
                kind: kind,
                title: title,
                detail: detail,
                rawTagDetail: rawTagDetail,
                roleLabels: change.roles.map(RelayHealthPresentation.roleLabel(for:)),
                reasonText: change.reason.map(reasonDescription(for:))
            )
        }
        return (rows, anyTruncated)
    }
}

/// Pure summary of `RelayRepairApplyOutcomeFfi`, distinguishing full success,
/// partial publication (one list published, one failed), and total failure.
nonisolated struct RelayRepairApplyOutcomePresentation: Equatable, Sendable {
    enum ResultKind: Equatable, Sendable {
        case succeeded
        case partialFailure
        case failed
    }

    let kind: ResultKind
    let title: String
    let message: String
    let inboxError: String?
    let nip65Error: String?

    init(outcome: RelayRepairApplyOutcomeFfi) {
        let sanitizedInboxError = outcome.inboxError.flatMap {
            ContentSanitizer.relayDisplayLine($0, maxLength: 300)
        }
        let sanitizedNip65Error = outcome.nip65Error.flatMap {
            ContentSanitizer.relayDisplayLine($0, maxLength: 300)
        }
        self.inboxError = sanitizedInboxError
        self.nip65Error = sanitizedNip65Error

        let hasInboxError = outcome.inboxError != nil
        let hasNip65Error = outcome.nip65Error != nil

        if !hasInboxError && !hasNip65Error {
            self.kind = .succeeded
            self.title = L10n.string("Relay repair applied")
            if outcome.inboxPublished && outcome.nip65Published {
                self.message = L10n.string("Updated your inbox and account relay lists.")
            } else if outcome.inboxPublished {
                self.message = L10n.string("Updated your inbox relay list.")
            } else if outcome.nip65Published {
                self.message = L10n.string("Updated your account relay list.")
            } else {
                self.message = L10n.string("Your relay lists are up to date.")
            }
        } else if outcome.inboxPublished || outcome.nip65Published {
            self.kind = .partialFailure
            self.title = L10n.string("Relay repair partially applied")
            if outcome.inboxPublished && hasNip65Error {
                self.message = L10n.string("Your inbox relay list was updated, but publishing your account relay list failed.")
            } else if outcome.nip65Published && hasInboxError {
                self.message = L10n.string("Your account relay list was updated, but publishing your inbox relay list failed.")
            } else {
                self.message = L10n.string("Only part of your relay repair was published. Review your relay lists and try again.")
            }
        } else {
            self.kind = .failed
            self.title = L10n.string("Relay repair failed")
            if hasInboxError && hasNip65Error {
                self.message = L10n.string("Couldn’t publish your updated inbox or account relay lists.")
            } else if hasInboxError {
                self.message = L10n.string("Couldn’t publish your updated inbox relay list.")
            } else {
                self.message = L10n.string("Couldn’t publish your updated account relay list.")
            }
        }
    }
}
