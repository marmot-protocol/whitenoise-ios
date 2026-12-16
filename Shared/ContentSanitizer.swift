import Foundation
import Darwin

/// Sanitizes untrusted, peer- or relay-controlled strings and URLs at the
/// trust boundary — profile metadata (kind:0), group names/descriptions,
/// message bodies, reactions, relay URLs, and image URLs.
nonisolated enum ContentSanitizer {
    static let maxNameLength = 80
    static let maxGroupNameLength = 100
    static let maxGroupDescriptionLength = 280
    static let maxAboutLength = 1000
    static let maxProfileAddressLength = 254
    static let maxMessageLength = 8000
    static let maxReactionLength = 8
    static let maxImageURLLength = 2048

    private static let whitespacesAndNewlines = CharacterSet.whitespacesAndNewlines
    private static let ipv6Brackets = CharacterSet(charactersIn: "[]")
    private static let scalarBudgetMultiplier = 8
    static let maxMessageScalars = maxMessageLength * scalarBudgetMultiplier

    /// Single-line text: strip control/bidi characters, collapse all
    /// whitespace (including newlines) to single spaces, trim, cap length.
    /// Returns nil when nothing renderable remains.
    static func singleLine(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        if isCleanSingleLineASCII(raw, maxLength: maxLength) {
            return raw
        }
        let collapsed = collapsedSingleLine(raw)
        guard !collapsed.isEmpty else { return nil }
        return boundedPrefix(collapsed, maxGraphemes: maxLength)
    }

    private static func collapsedSingleLine(_ raw: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(min(raw.utf8.count, 256))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            guard keepsTextScalar(scalar) else { continue }
            if isWhitespaceOrNewline(scalar) {
                pendingSpace = !result.isEmpty
                continue
            }
            if pendingSpace {
                result.append(" ")
                pendingSpace = false
            }
            result.append(scalar)
        }
        return String(result)
    }

    /// Compact peer-controlled text used in previews, filenames, and other
    /// one-line chrome. Unlike full message bodies, these surfaces have no
    /// reason to preserve invisible format/blank scalars that can make an
    /// apparently empty or misleading row.
    static func compactSingleLine(_ raw: String?, maxLength: Int) -> String? {
        visibleSingleLine(raw, maxLength: maxLength)
    }

    // Keep format scalars only inside pictographic ZWJ sequences or subdivision flags.
    private static let previewFormatRegex: NSRegularExpression = {
        let pictograph = #"\p{Extended_Pictographic}\uFE0F?\p{Emoji_Modifier}?"#
        let joined = "\(pictograph)(?:\\u200D\(pictograph))+"
        // Unicode subdivision flags in the emoji repertoire are gbeng, gbsct and gbwls.
        let flags = ["gbeng", "gbsct", "gbwls"].map { region in
            let tags = region.utf8.map { UnicodeScalar(0xE0000 + UInt32($0))! }
            return "🏴" + String(String.UnicodeScalarView(tags)) + "\u{E007F}"
        }
        let sequences = ([joined] + flags).joined(separator: "|")
        return try! NSRegularExpression(pattern: "(\(sequences))|\\p{Cf}")
    }()

    static func messagePreviewLine(_ raw: String, maxLength: Int) -> String? {
        if isCleanSingleLineASCII(raw, maxLength: maxLength) {
            return raw
        }
        let collapsed = collapsedSingleLine(raw)
        var remainingScalars = maxLength * scalarBudgetMultiplier
        let prefix = collapsed.prefix(maxLength).prefix { character in
            remainingScalars -= character.unicodeScalars.count
            return remainingScalars >= 0
        }
        guard !prefix.isEmpty else { return nil }
        let line = prefix.endIndex == collapsed.endIndex ? collapsed : String(prefix)
        guard line.unicodeScalars.contains(where: isInvisibleFormat) else { return line }
        let text: String
        if line.unicodeScalars.contains(where: isInvisibleBlank) {
            text = String(String.UnicodeScalarView(line.unicodeScalars.filter { !isInvisibleBlank($0) }))
        } else {
            text = line
        }
        let visible = previewFormatRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1"
        )
        return visible.isEmpty ? nil : boundedPrefix(visible, maxGraphemes: maxLength)
    }

    /// Relay / URL-like single-line display: everything `singleLine` does, plus
    /// removal of the remaining invisible Unicode characters that
    /// `stripUnsafe` deliberately leaves in place for general text — notably
    /// U+200C ZERO WIDTH NON-JOINER, U+200D ZERO WIDTH JOINER, U+2060 WORD
    /// JOINER, and host-spoofing invisible letter/blank scalars.
    ///
    /// A relay/host string can never legitimately contain a zero-width joiner
    /// or word joiner inside a host label, so for this surface they are pure
    /// host-spoofing vectors (Trojan-Source-adjacent, alongside #53 / #298).
    /// This is intentionally stricter than `singleLine`: the shared sanitizer
    /// must keep ZWJ/variation-selector sequences for `reactionEmoji` (#70), so
    /// the stricter policy lives here rather than being folded into the shared
    /// path. Returns nil when nothing renderable remains.
    static func relayDisplayLine(_ raw: String?, maxLength: Int) -> String? {
        guard let line = singleLine(raw, maxLength: maxLength), !line.isEmpty else { return nil }
        guard line.unicodeScalars.contains(where: isInvisibleFormat) else { return line }
        let stripped = line.unicodeScalars.filter { !isInvisibleFormat($0) }
        return stripped.isEmpty ? nil : String(String.UnicodeScalarView(stripped))
    }

    /// True for invisible Unicode characters that have no place in names or a
    /// relay/URL host string. Covers the general `Cf` (format) category, plus
    /// always-invisible letter/blank scalars that are not classified as format.
    /// Whitespace is already collapsed away by `singleLine` before this runs.
    private static func isInvisibleFormat(_ scalar: UnicodeScalar) -> Bool {
        if scalar.value < 0x80 { return false }
        return scalar.properties.generalCategory == .format || isInvisibleBlank(scalar)
    }

    private static func isInvisibleBlank(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800:
            return true
        default:
            return false
        }
    }

    /// Person display name (single line, short cap).
    static func displayName(_ raw: String?) -> String? {
        visibleSingleLine(raw, maxLength: maxNameLength)
    }

    /// Group name (single line, slightly longer cap than a person name).
    static func groupName(_ raw: String?) -> String? {
        visibleSingleLine(raw, maxLength: maxGroupNameLength)
    }

    /// Multi-line free text (e.g. about): strip control/bidi but keep normal
    /// newlines/tabs, clamp runs of blank lines, trim, cap length.
    static func multilineText(_ raw: String?, maxLength: Int = maxAboutLength) -> String? {
        guard let raw else { return nil }
        // Clamp runs of blank lines so an "about" field can't flood the UI with
        // vertical whitespace (#60), matching the message-body policy.
        let cleaned = trimmingOuterWhitespace(clampBlankLineRuns(stripUnsafe(raw)))
        guard !cleaned.isEmpty else { return nil }
        return boundedPrefix(cleaned, maxGraphemes: maxLength)
    }

    /// Normalize line endings (CRLF and lone CR → LF) then clamp runs of 3+
    /// newlines to a single blank line. Normalizing first means `\r\n` and `\r`
    /// sequences can't slip past the `\n{3,}` clamp.
    private static func clampBlankLineRuns(_ s: String) -> String {
        guard needsBlankLineClamping(s) else { return s }

        // Foundation can leave a CR in place before a combining mark.
        // After Foundation normalization, only collapse runs of LF.
        let input: String
        let useFoundation = s.utf8.contains(0x0D) && !s.utf8.allSatisfy { $0 < 0x80 }
        if useFoundation {
            input = s.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            input = s
        }
        var output: [UInt8] = []
        output.reserveCapacity(input.utf8.count)
        var previousWasCR = false
        var consecutiveLF = 0
        for byte in input.utf8 {
            let isCRLF = previousWasCR && byte == 0x0A
            previousWasCR = !useFoundation && byte == 0x0D
            if isCRLF { continue }
            if previousWasCR || byte == 0x0A {
                guard consecutiveLF < 2 else { continue }
                consecutiveLF += 1
                output.append(0x0A)
            } else {
                consecutiveLF = 0
                output.append(byte)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func needsBlankLineClamping(_ s: String) -> Bool {
        var consecutiveLF = 0
        for byte in s.utf8 {
            if byte == 0x0A {
                consecutiveLF += 1
                if consecutiveLF >= 3 { return true }
            } else if byte == 0x0D {
                return true
            } else {
                consecutiveLF = 0
            }
        }
        return false
    }

    /// Message body: multi-line-safe. Strips control/bidi (Trojan-Source
    /// spoofing), preserves newlines for legitimately multi-line messages,
    /// but clamps runs of 3+ blank lines to 2 so a sender can't flood the
    /// timeline with vertical whitespace. Trims outer whitespace and caps
    /// length. Returns "" (not nil) so the bubble renders without optional
    /// handling at the call site.
    static func messageBody(_ raw: String) -> String {
        let trimmed = trimmingOuterWhitespace(clampBlankLineRuns(stripUnsafe(raw)))
        return boundedPrefix(trimmed, maxGraphemes: maxMessageLength)
    }

    /// Strip-only variant for markdown text runs: removes control/bidi/
    /// zero-width characters but does not trim, collapse whitespace, or cap.
    /// Markdown structure owns whitespace, and the markdown builder enforces
    /// the total length budget across all runs of a message.
    static func textRun(_ raw: String) -> String {
        stripUnsafe(raw)
    }

    /// Reaction "emoji" arrive from peers and may not be emoji at all. Strip
    /// spoofing characters (bidi / zero-width / control), trim, and cap length
    /// before display, while preserving legitimate ZWJ and variation-selector
    /// emoji sequences (#70). Non-optional so the reaction chip renders without
    /// optional handling.
    static func reactionEmoji(_ raw: String) -> String {
        let stripped = trimmingOuterWhitespace(stripUnsafe(raw))
        return boundedPrefix(stripped, maxGraphemes: maxReactionLength)
    }

    /// Image URL allowlist: only HTTPS with a public host. Rejects data:,
    /// file:, javascript:, custom schemes, host-less URLs, and local/private
    /// addresses (including legacy IPv4 literal spellings) so `AsyncImage`
    /// never dereferences something dangerous.
    static func imageURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = trimmingOuterWhitespace(raw)
        // Bound the peer-controlled string before any parsing. A hostile relay
        // can publish a multi-megabyte `picture`/`avatarUrl`; cap it first so we
        // reject early instead of percent-decoding and host-parsing arbitrary
        // input (potentially re-parsed per render), matching the length bounds
        // the sibling sanitizers (`singleLine`, `profileAddress`, `reactionEmoji`)
        // apply to the surfaces they guard.
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxImageURLLength,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty,
              !isNonPublicHost(host),
              // Standard HTTPS port only — an explicit port would let a peer
              // steer TLS connections at arbitrary ports on public hosts, the
              // one dimension the host checks don't constrain.
              comps.port == nil || comps.port == 443
        else { return nil }
        return comps.url
    }

    static func profileAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = collapsedSingleLine(raw)
        guard !collapsed.isEmpty, collapsed.utf8.count <= maxProfileAddressLength else { return nil }

        let parts = collapsed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let local = String(parts[0]).lowercased()
        let domain = String(parts[1]).lowercased()
        guard isValidProfileAddressLocalPart(local),
              isValidProfileAddressDomain(domain)
        else { return nil }
        return "\(local)@\(domain)"
    }

    /// Classifies an IP-literal (or literal-shaped) host string as
    /// non-public, in every spelling the string allowlist
    /// already blocks. Exposed for connect-time resolution checks: a DNS name
    /// that is not an IP literal returns `false` here, so callers resolve the
    /// host first and pass each resolved address string through this.
    static func isNonPublicAddressLiteral(_ host: String) -> Bool {
        isNonPublicHost(host)
    }

    /// Configured fake-IP VPNs use this pool for DNS answers. Literal URLs stay blocked.
    static func isNonPublicResolvedAddress(_ address: String) -> Bool {
        if let octets = ipv4Octets(address), octets[0] == 198, (18...19).contains(Int(octets[1])) {
            return false
        }
        return isNonPublicAddressLiteral(address)
    }

    private static func isNonPublicHost(_ host: String) -> Bool {
        let normalized = host
            .trimmingCharacters(in: ipv6Brackets)
            .lowercased()
        let canonical = strippingTrailingRootDots(normalized)

        if canonical.isEmpty || canonical == "localhost" || canonical == "::1" {
            return true
        }

        if let octets = ipv4Octets(canonical) {
            return isNonPublicIPv4(octets)
        }

        if isLegacyIPv4Literal(canonical) {
            return true
        }

        return isNonPublicIPv6(canonical)
    }

    private static func strippingTrailingRootDots(_ host: String) -> String {
        var canonical = host
        while canonical.hasSuffix(".") {
            canonical.removeLast()
        }
        return canonical
    }

    private static func isNonPublicIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }

        if octets[0] == 0 || octets[0] == 10 || octets[0] == 127 {
            return true
        }
        if octets[0] == 169 && octets[1] == 254 {
            return true
        }
        if octets[0] == 172 && (16...31).contains(Int(octets[1])) {
            return true
        }
        if octets[0] == 192 && octets[1] == 168 {
            return true
        }
        // RFC 6598 Carrier-Grade-NAT / shared address space: 100.64.0.0/10.
        // The device gateway, captive portal, and internal services often live
        // here on mobile-carrier and CG-NAT networks.
        if octets[0] == 100 && (64...127).contains(Int(octets[1])) {
            return true
        }
        // RFC 6890 IETF protocol assignments: 192.0.0.0/24.
        if octets[0] == 192 && octets[1] == 0 && octets[2] == 0 {
            return true
        }
        // IANA non-global documentation, benchmarking and deprecated relay blocks.
        // Keep the existing conservative exclusion of all 192.0.0.0/24 above.
        if octets[0] == 192 && ((octets[1] == 0 && octets[2] == 2) ||
            (octets[1] == 88 && octets[2] == 99)) {
            return true
        }
        if octets[0] == 198 && (octets[1] == 18 || octets[1] == 19 ||
            (octets[1] == 51 && octets[2] == 100)) {
            return true
        }
        if octets[0] == 203 && octets[1] == 0 && octets[2] == 113 {
            return true
        }
        // Multicast (224.0.0.0/4) and reserved/future-use (240.0.0.0/4) space,
        // which also covers the 255.255.255.255 limited broadcast address.
        if (224...255).contains(Int(octets[0])) {
            return true
        }
        return false
    }

    private static func ipv4Octets(_ host: String) -> [UInt8]? {
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return nil }

        var octets: [UInt8] = []
        for piece in pieces {
            guard !piece.isEmpty,
                  !hasAmbiguousLeadingZero(piece),
                  piece.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
                  let octet = UInt8(String(piece))
            else { return nil }
            octets.append(octet)
        }
        return octets
    }

    private static func hasAmbiguousLeadingZero(_ value: Substring) -> Bool {
        value.count > 1 && value.first == "0"
    }

    private static func isLegacyIPv4Literal(_ host: String) -> Bool {
        if isIPv4Number(host) {
            return true
        }

        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count > 1 else { return false }
        return pieces.allSatisfy(isIPv4Number)
    }

    private static func isIPv4Number(_ value: Substring) -> Bool {
        isIPv4Number(String(value))
    }

    private static func isIPv4Number(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        if value.hasPrefix("0x") {
            let hex = value.dropFirst(2)
            return !hex.isEmpty && hex.unicodeScalars.allSatisfy(isASCIIHexDigit)
        }
        return value.unicodeScalars.allSatisfy(isASCIIDigit)
    }

    private static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        (48...57).contains(scalar.value)
    }

    private static func isASCIIHexDigit(_ scalar: UnicodeScalar) -> Bool {
        (48...57).contains(scalar.value) ||
            (97...102).contains(scalar.value)
    }

    private static func isValidProfileAddressLocalPart(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            isASCIIDigit(scalar) ||
                (97...122).contains(scalar.value) ||
                scalar == "." ||
                scalar == "_" ||
                scalar == "-" ||
                scalar == "+"
        }
    }

    private static func isValidProfileAddressDomain(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 253,
              value.contains("."),
              !isNonPublicHost(value)
        else { return false }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              let topLevelLabel = labels.last,
              topLevelLabel.unicodeScalars.contains(where: { (97...122).contains($0.value) })
        else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty,
                  label.utf8.count <= 63,
                  label.first != "-",
                  label.last != "-"
            else { return false }
            return label.unicodeScalars.allSatisfy { scalar in
                isASCIIDigit(scalar) ||
                    (97...122).contains(scalar.value) ||
                    scalar == "-"
            }
        }
    }

    private static func isNonPublicIPv6(_ host: String) -> Bool {
        guard host.contains(":") else { return false }

        let address = String(host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)[0])
        guard let bytes = ipv6Bytes(address), bytes.count == 16 else { return false }

        if isNonGlobalIPv6Allocation(bytes) {
            return true
        }

        if bytes.allSatisfy({ $0 == 0 }) {
            return true
        }

        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return true
        }

        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } &&
            bytes[10] == 0xff &&
            bytes[11] == 0xff
        if isIPv4Mapped {
            return isNonPublicIPv4(Array(bytes[12..<16]))
        }

        // SIIT / IPv4-translatable (`::ffff:0:a.b.c.d`, RFC 6052) embeds the
        // IPv4 address in the low 32 bits behind the `::ffff:0:0/96` prefix.
        let isIPv4Translatable = bytes[0..<8].allSatisfy { $0 == 0 } &&
            bytes[8] == 0xff &&
            bytes[9] == 0xff &&
            bytes[10] == 0 &&
            bytes[11] == 0
        if isIPv4Translatable {
            return isNonPublicIPv4(Array(bytes[12..<16]))
        }

        // NAT64 well-known prefix (`64:ff9b::/96`, RFC 6052) also carries the
        // translated IPv4 address in the low 32 bits.
        let isNAT64WellKnown = bytes[0] == 0x00 && bytes[1] == 0x64 &&
            bytes[2] == 0xff && bytes[3] == 0x9b &&
            bytes[4..<12].allSatisfy { $0 == 0 }
        if isNAT64WellKnown {
            return isNonPublicIPv4(Array(bytes[12..<16]))
        }

        // Deprecated IPv4-compatible IPv6 (`::a.b.c.d`) embeds the IPv4
        // address in the low 32 bits without the `::ffff:` marker.
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return isNonPublicIPv4(Array(bytes[12..<16]))
        }

        // Multicast (`ff00::/8`), mirroring the IPv4 multicast/reserved block.
        // Not TCP-connectable, but kept symmetric with the IPv4 side so the
        // allowlist never classifies a multicast group as a public host.
        if bytes[0] == 0xff {
            return true
        }

        // 6to4 (`2002::/16`, RFC 3056) carries the embedded IPv4 in bytes[2..6].
        // `2002:7f00:1::` routes toward 127.0.0.1 on a host with a 6to4
        // pseudo-interface, so re-check the embedded v4 against the private set.
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            return isNonPublicIPv4(Array(bytes[2..<6]))
        }

        // Teredo (`2001:0000::/32`, RFC 4380) embeds the Teredo server IPv4 in
        // bytes[4..8] (plaintext) and the client IPv4 in bytes[12..16] obfuscated
        // by a bitwise-NOT. Route both through the IPv4 check so a Teredo address
        // pointing at an internal v4 is rejected like the other embeddings.
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00 {
            if isNonPublicIPv4(Array(bytes[4..<8])) {
                return true
            }
            let teredoClient = bytes[12..<16].map { $0 ^ 0xff }
            return isNonPublicIPv4(teredoClient)
        }

        return (bytes[0] & 0xfe) == 0xfc || (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80)
    }

    /// IANA special-purpose ranges plus deprecated site-local space (RFC 3879).
    /// IPv4 embeddings and Teredo are checked separately against the IPv4 policy.
    private static func isNonGlobalIPv6Allocation(_ bytes: [UInt8]) -> Bool {
        nonGlobalIPv6Prefixes.contains { $0.matches(bytes) }
            && !globalIPv6Exceptions.contains { $0.matches(bytes) }
    }

    // IANA IPv6 Special-Purpose Address Registry; Teredo retains embedded-IPv4 checks.
    private static let nonGlobalIPv6Prefixes = [
        IPv6Prefix("fec0::", length: 10),
        IPv6Prefix("100::", length: 64),
        IPv6Prefix("100:0:0:1::", length: 64),
        IPv6Prefix("3fff::", length: 20),
        IPv6Prefix("5f00::", length: 16),
        IPv6Prefix("64:ff9b:1::", length: 48),
        IPv6Prefix("2001:db8::", length: 32),
        IPv6Prefix("2001::", length: 23),
    ]

    private static let globalIPv6Exceptions = [
        IPv6Prefix("2001::", length: 32),
        IPv6Prefix("2001:1::1", length: 128),
        IPv6Prefix("2001:1::2", length: 128),
        IPv6Prefix("2001:1::3", length: 128),
        IPv6Prefix("2001:3::", length: 32),
        IPv6Prefix("2001:4:112::", length: 48),
        IPv6Prefix("2001:20::", length: 28),
        IPv6Prefix("2001:30::", length: 28),
    ]

    private struct IPv6Prefix {
        let bytes: [UInt8]
        let length: Int

        init(_ address: String, length: Int) {
            guard let bytes = ipv6Bytes(address), (0...128).contains(length) else {
                preconditionFailure("Invalid static IPv6 prefix")
            }
            self.bytes = bytes
            self.length = length
        }

        func matches(_ address: [UInt8]) -> Bool {
            let wholeBytes = length / 8
            guard address.prefix(wholeBytes).elementsEqual(bytes.prefix(wholeBytes)) else { return false }
            let remainingBits = length % 8
            guard remainingBits > 0 else { return true }
            let mask = UInt8.max << (8 - remainingBits)
            return address[wholeBytes] & mask == bytes[wholeBytes] & mask
        }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        let parsed = host.withCString { cString in
            withUnsafeMutablePointer(to: &address) { pointer in
                inet_pton(AF_INET6, cString, pointer)
            }
        }
        guard parsed == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    /// Remove Unicode control characters and bidirectional formatting /
    /// override codepoints that can be used to spoof how text renders
    /// (Trojan-Source-style), plus zero-width characters and the BOM.
    ///
    /// Newline / tab / carriage-return are preserved (they're benign
    /// whitespace) so callers can collapse or keep them as appropriate — the
    /// dangerous controls are the *other* C0/C1 codepoints.
    private static func stripUnsafe(_ s: String) -> String {
        guard !s.unicodeScalars.allSatisfy(keepsTextScalar) else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter(keepsTextScalar)))
    }

    /// Uses the same filter as textRun, stopping as soon as there is visible text.
    static func hasNonWhitespaceText(_ text: String) -> Bool {
        text.unicodeScalars.contains { keepsTextScalar($0) && !isWhitespaceOrNewline($0) }
    }

    private static func isWhitespaceOrNewline(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value < 0x80 {
            return value == 0x20 || (0x09...0x0D).contains(value)
        }
        return whitespacesAndNewlines.contains(scalar)
    }

    private static func trimmingOuterWhitespace(_ s: String) -> String {
        let scalars = s.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex && isWhitespaceOrNewline(scalars[start]) {
            start = scalars.index(after: start)
        }
        if start == scalars.endIndex {
            return ""
        }
        var end = scalars.endIndex
        while end > start {
            let previous = scalars.index(before: end)
            guard isWhitespaceOrNewline(scalars[previous]) else { break }
            end = previous
        }
        if start == scalars.startIndex && end == scalars.endIndex {
            return s
        }
        return String(scalars[start..<end])
    }

    /// True when `raw` is non-empty printable ASCII within `maxLength` with no
    /// leading/trailing spaces and no consecutive spaces. Such strings are
    /// guaranteed unchanged by `stripUnsafe`, whitespace collapsing,
    /// `isInvisibleFormat` stripping, and `boundedPrefix`.
    private static func isCleanSingleLineASCII(_ raw: String, maxLength: Int) -> Bool {
        let utf8 = raw.utf8
        guard maxLength > 0, !utf8.isEmpty, utf8.count <= maxLength else { return false }
        var previousWasSpace = true
        for byte in utf8 {
            guard byte >= 0x20 && byte <= 0x7E else { return false }
            if byte == 0x20 {
                if previousWasSpace { return false }
                previousWasSpace = true
            } else {
                previousWasSpace = false
            }
        }
        return !previousWasSpace
    }

    private static func keepsTextScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value >= 0x20 && value <= 0x7E { return true }
        if value == 0x0A || value == 0x09 || value == 0x0D { return true }
        // Unicode General Category Cc (Control) is permanently U+0000..U+001F and U+007F..U+009F.
        if value <= 0x1F || (0x7F...0x9F).contains(value) { return false }
        switch value {
        case 0x200E, 0x200F,        // LRM, RLM
             0x202A...0x202E,       // LRE, RLE, PDF, LRO, RLO
             0x2066...0x2069,       // LRI, RLI, FSI, PDI
             0x061C,                // Arabic letter mark
             0x200B, 0xFEFF,        // zero-width space, BOM / ZWNBSP
             0x2028, 0x2029:        // line separator, paragraph separator
            return false
        default:
            return true
        }
    }

    private static func visibleSingleLine(_ raw: String?, maxLength: Int) -> String? {
        guard let visible = relayDisplayLine(raw, maxLength: maxLength) else { return nil }
        // Removing a joiner can split one grapheme into several.
        return boundedPrefix(visible, maxGraphemes: maxLength)
    }

    private static func boundedPrefix(_ value: String, maxGraphemes: Int) -> String {
        if maxGraphemes > 0 && value.utf8.count <= maxGraphemes {
            return value
        }
        let prefix = value.prefix(maxGraphemes)
        let maxScalars = max(maxGraphemes, maxGraphemes * scalarBudgetMultiplier)
        guard prefix.unicodeScalars.count > maxScalars else {
            return prefix.endIndex == value.endIndex ? value : String(prefix)
        }
        return String(String.UnicodeScalarView(prefix.unicodeScalars.prefix(maxScalars)))
    }
}
