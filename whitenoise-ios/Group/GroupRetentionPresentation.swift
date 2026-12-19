import Foundation

/// Pure decisions behind the disappearing-messages timer editor: the preset
/// table, custom-duration parsing/bounds, and whether a change needs the
/// retroactive-prune confirmation.
nonisolated enum GroupRetentionPresentation {

    /// Off plus the standard timer presets, in display order. `0` disables.
    static let presetSeconds: [UInt64] = [
        0,
        30,
        5 * 60,
        60 * 60,
        8 * 60 * 60,
        24 * 60 * 60,
        7 * 24 * 60 * 60,
        30 * 24 * 60 * 60,
    ]

    /// Shown wherever a timer is set or read: relay expiry counts from send
    /// time, so someone who stays offline through it never receives the message.
    static var offlineNotice: String {
        L10n.string("If someone stays offline from the time a message is sent until its timer runs out, they may miss it.")
    }

    /// What a timer does. Shown in the timer footers and on the read-only Group Details row.
    static var deletionNotice: String {
        L10n.string("Messages are deleted for everyone after the selected time.")
    }

    /// Footer under the timer choices, one paragraph per sentence: what a timer does, then the
    /// delivery caveat. They are never joined into one string, because the space between
    /// sentences is not the same in every language.
    static func timerFooterParagraphs(isOff: Bool) -> [String] {
        if isOff {
            return [L10n.string("Messages are kept until you delete them.")]
        }
        return [
            deletionNotice,
            offlineNotice,
        ]
    }

    static let minCustomSeconds: UInt64 = 30
    static let maxCustomSeconds: UInt64 = 365 * 24 * 60 * 60

    /// The engine prunes retroactively: enabling a timer or shortening one
    /// immediately deletes every message older than the new window. Turning
    /// the timer off or lengthening it deletes nothing extra.
    static func requiresRetroactivePruneConfirmation(
        currentSeconds: UInt64,
        newSeconds: UInt64
    ) -> Bool {
        guard newSeconds > 0 else { return false }
        return currentSeconds == 0 || newSeconds < currentSeconds
    }

    enum CustomUnit: CaseIterable, Identifiable, Hashable, Sendable {
        case seconds
        case minutes
        case hours
        case days
        case weeks

        var id: Self { self }

        var secondsPerUnit: UInt64 {
            switch self {
            case .seconds: 1
            case .minutes: 60
            case .hours: 60 * 60
            case .days: 24 * 60 * 60
            case .weeks: 7 * 24 * 60 * 60
            }
        }

        var label: String {
            switch self {
            case .seconds: L10n.string("Seconds")
            case .minutes: L10n.string("Minutes")
            case .hours: L10n.string("Hours")
            case .days: L10n.string("Days")
            case .weeks: L10n.string("Weeks")
            }
        }
    }

    /// Parses a typed custom duration from ASCII or locale-specific Unicode
    /// decimal digits (e.g. Arabic-Indic `٠-٩`, Persian `۰-۹`, Devanagari `०-९`).
    /// Returns `nil` for non-numeric input, zero, overflow, or values outside `range`.
    static func customSeconds(
        value: String,
        unit: CustomUnit,
        in range: ClosedRange<UInt64> = minCustomSeconds...maxCustomSeconds
    ) -> UInt64? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var amount: UInt64 = 0
        for scalar in trimmed.unicodeScalars {
            guard scalar.properties.generalCategory == .decimalNumber,
                  let numericValue = scalar.properties.numericValue else {
                return nil
            }
            let (multiplied, overflowMul) = amount.multipliedReportingOverflow(by: 10)
            guard !overflowMul else { return nil }
            let (sum, overflowAdd) = multiplied.addingReportingOverflow(UInt64(numericValue))
            guard !overflowAdd else { return nil }
            amount = sum
        }
        guard amount > 0 else { return nil }
        let (seconds, overflow) = amount.multipliedReportingOverflow(by: unit.secondsPerUnit)
        guard !overflow, range.contains(seconds) else { return nil }
        return seconds
    }

    /// True once the user has typed a non-empty duration that cannot be parsed
    /// within `range`.
    static func isCustomDraftInvalid(
        value: String,
        unit: CustomUnit,
        in range: ClosedRange<UInt64> = minCustomSeconds...maxCustomSeconds
    ) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && customSeconds(value: value, unit: unit, in: range) == nil
    }

    /// Prefills the custom editor from an existing timer using the largest
    /// unit that divides it evenly. An off timer prefills empty.
    static func customDraft(forSeconds seconds: UInt64) -> (value: String, unit: CustomUnit) {
        guard seconds > 0 else { return ("", .minutes) }
        for unit in CustomUnit.allCases.reversed() where seconds.isMultiple(of: unit.secondsPerUnit) {
            return (String(seconds / unit.secondsPerUnit), unit)
        }
        return (String(seconds), .seconds)
    }

    private struct CompactWeekFormatterKey: Hashable, Sendable {
        let locale: Locale
        let calendarIdentifier: Calendar.Identifier
    }

    private static let compactWeekFormatters = BoundedFormatterCache<
        CompactWeekFormatterKey,
        DateComponentsFormatter
    >()

    static func compactLabel(seconds: UInt64, locale: Locale = AppLanguage.currentLocale) -> String {
        let week = CustomUnit.weeks.secondsPerUnit
        if seconds > 0, seconds.isMultiple(of: week) {
            let calendar = Calendar.autoupdatingCurrent
            let locale = locale == .autoupdatingCurrent ? Locale.current : locale
            let key = CompactWeekFormatterKey(
                locale: locale,
                calendarIdentifier: calendar.identifier
            )
            let components = DateComponents(weekOfMonth: Int(seconds / week))
            if let label = compactWeekFormatters.withFormatter(for: key, make: {
                var localizedCalendar = calendar
                localizedCalendar.locale = locale
                let formatter = DateComponentsFormatter()
                formatter.calendar = localizedCalendar
                formatter.unitsStyle = .abbreviated
                formatter.allowedUnits = [.weekOfMonth]
                return formatter
            }, use: { formatter in
                formatter.string(from: components)
            }) {
                return label
            }
        }
        return GroupSystemEventPresentation.retentionDurationText(seconds: seconds, locale: locale, unitsStyle: .abbreviated)
    }

    static func label(seconds: UInt64, locale: Locale = AppLanguage.currentLocale) -> String {
        GroupSystemEventPresentation.retentionSettingLabel(seconds: seconds, locale: locale)
    }
}

/// Pure presentation and accessibility policy for the disappearing-messages
/// controls in Group Info, keeping header and settings surfaces aligned across
/// admin, non-admin, in-flight, left, unrecoverable, and disbanded states.
nonisolated struct GroupRetentionControlPresentation: Equatable, Sendable {
    enum HeaderPresentation: Equatable, Sendable {
        case actionButton(isEnabled: Bool)
        case readOnlyStatus(
            compactDuration: String,
            showsLockBadge: Bool,
            accessibilityValue: String
        )
    }

    let canEdit: Bool
    let header: HeaderPresentation
    let durationLabel: String
    let readOnlyReason: String?
    /// Only on the read-only row, and only while a timer is running.
    let deletionNotice: String?

    static func resolve(
        canEditGroup: Bool,
        isActiveParticipant: Bool = true,
        isGroupDisbandingOrDisbanded: Bool,
        isGroupUnrecoverable: Bool = false,
        membershipActionInFlight: Bool,
        disappearingMessageSecs: UInt64,
        locale: Locale = AppLanguage.currentLocale
    ) -> Self {
        let isActiveRecoverableGroup = isActiveParticipant && !isGroupDisbandingOrDisbanded && !isGroupUnrecoverable
        let canEdit = canEditGroup && isActiveRecoverableGroup
        let durationLabel = GroupRetentionPresentation.label(seconds: disappearingMessageSecs, locale: locale)
        let compactDuration = disappearingMessageSecs == 0
            ? L10n.string("Off")
            : GroupRetentionPresentation.compactLabel(seconds: disappearingMessageSecs, locale: locale)
        let isAdminRestricted = !canEditGroup && isActiveRecoverableGroup
        let readOnlyReason = isAdminRestricted
            ? L10n.string("Only admins can change this.")
            : nil
        let accessibilityValue = if let readOnlyReason {
            "\(durationLabel). \(readOnlyReason)"
        } else {
            durationLabel
        }
        let header: HeaderPresentation = canEdit
            ? .actionButton(isEnabled: !membershipActionInFlight)
            : .readOnlyStatus(
                compactDuration: compactDuration,
                showsLockBadge: isAdminRestricted,
                accessibilityValue: accessibilityValue
            )
        return Self(
            canEdit: canEdit,
            header: header,
            durationLabel: durationLabel,
            readOnlyReason: readOnlyReason,
            deletionNotice: !canEdit && disappearingMessageSecs > 0
                ? GroupRetentionPresentation.deletionNotice
                : nil
        )
    }
}
