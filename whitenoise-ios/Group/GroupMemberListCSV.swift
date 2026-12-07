import Foundation
import MarmotKit

/// One member's row: the npub, the kind 0 `name` and `display_name`, and whether they are a group admin.
nonisolated struct GroupMemberListEntry: Equatable, Sendable {
    var npub: String
    var name: String?
    var displayName: String?
    var admin: Bool
}

/// A roster member to export: the account id, its npub and whether it is a group admin.
nonisolated struct GroupMemberListMember: Equatable, Sendable {
    var memberIdHex: String
    var npub: String
    var admin: Bool
}

/// The member list a developer copies from a chat, as CSV shared by every White Noise client: the header
/// line, then one `\n`-terminated row per member with `true` or `false` in the admin column. A missing name
/// is an empty field. Names come from other people, so control and bidirectional formatting characters are
/// removed, runs of whitespace collapse to one space, and a name a spreadsheet would read as a formula gets a
/// leading apostrophe. Fields containing a comma or quote are quoted as in RFC 4180.
nonisolated enum GroupMemberListCSV {
    static let header = "npub,name,display_name,admin"

    static func csv(entries: [GroupMemberListEntry]) -> String {
        var output = header + "\n"
        for entry in entries {
            output += csvField(entry.npub) + ","
            output += csvField(nameField(entry.name)) + ","
            output += csvField(nameField(entry.displayName)) + ","
            output += (entry.admin ? "true" : "false") + "\n"
        }
        return output
    }

    /// Builds the CSV for `members` off the main actor: one row per distinct member (first occurrence wins,
    /// ids compared case-insensitively), name and display name read from the stored kind 0 profile through
    /// `loadProfile`. A member without a stored profile gets empty names; a failed read or cancellation throws,
    /// so a partial list is never returned. Private nicknames are not part of the kind 0 profile and are never
    /// included.
    @concurrent
    static func csv(
        members: [GroupMemberListMember],
        loadProfile: @Sendable (String) async throws -> UserProfileMetadataFfi?
    ) async throws -> String {
        var seen = Set<String>()
        var entries: [GroupMemberListEntry] = []
        for member in members where seen.insert(member.memberIdHex.lowercased()).inserted {
            try Task.checkCancellation()
            let profile = try await loadProfile(member.memberIdHex)
            entries.append(
                GroupMemberListEntry(
                    npub: member.npub,
                    name: profile?.name,
                    displayName: profile?.displayName,
                    admin: member.admin
                )
            )
        }
        return csv(entries: entries)
    }

    /// The number of rows `csv(members:loadProfile:)` writes for `members`.
    static func distinctCount(of members: [GroupMemberListMember]) -> Int {
        Set(members.map { $0.memberIdHex.lowercased() }).count
    }

    private static let formulaPrefixes: Set<Unicode.Scalar> = ["=", "+", "-", "@"]

    private static func nameField(_ value: String?) -> String {
        let plain = value.map(plainLine) ?? ""
        if let first = plain.unicodeScalars.first, formulaPrefixes.contains(first) {
            return "'" + plain
        }
        return plain
    }

    private static func csvField(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" }) else { return value }
        // Scalar by scalar: Swift compares characters, so "," or a quote followed by a combining mark
        // would otherwise go unquoted or undoubled.
        var quoted = String.UnicodeScalarView()
        quoted.append("\"")
        for scalar in value.unicodeScalars {
            if scalar == "\"" { quoted.append("\"") }
            quoted.append(scalar)
        }
        quoted.append("\"")
        return String(quoted)
    }

    /// Control and whitespace scalars become spaces, bidirectional formatting scalars are dropped, then runs of
    /// spaces collapse to one and the ends are trimmed. Works on scalars (not grapheme clusters) so `\r\n`
    /// and combining sequences are handled the same way as on Android.
    private static func plainLine(_ value: String) -> String {
        var scalars = String.UnicodeScalarView()
        var previousWasSpace = true
        for scalar in value.unicodeScalars {
            if isBidiFormatting(scalar) { continue }
            if isISOControl(scalar) || isWhitespace(scalar) {
                if !previousWasSpace { scalars.append(" ") }
                previousWasSpace = true
            } else {
                scalars.append(scalar)
                previousWasSpace = false
            }
        }
        if previousWasSpace, !scalars.isEmpty { scalars.removeLast() }
        return String(scalars)
    }

    /// Kotlin `Char.isISOControl`: U+0000-U+001F and U+007F-U+009F.
    private static func isISOControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
    }

    /// Kotlin `Char.isWhitespace`: Unicode space, line and paragraph separators (Zs, Zl, Zp) and the ASCII
    /// controls U+0009-U+000D and U+001C-U+001F (already covered by `isISOControl`).
    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    private static func isBidiFormatting(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}
