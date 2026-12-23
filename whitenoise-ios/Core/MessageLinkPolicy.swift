import Darwin
import Foundation
import MarmotKit

/// What tapping a link inside a message bubble does.
nonisolated enum MessageLinkAction: Equatable {
    case openProfile(npub: String)
    case openChat(groupIdHex: String)
    case confirmExternal(URL)
    case copyOnly(URL)
    case blocked
}

/// Tap-time decision driven by MDK's single `MarkdownLinkVerdictFfi`.
nonisolated enum MessageLinkVerdictAction: Equatable {
    case openProfile(npub: String)
    case openChat(groupIdHex: String)
    case openExternalDirectly(URL)
    case confirmExternal(
        URL,
        displayHost: MarkdownLinkDisplayHostFfi?,
        reasons: [MarkdownLinkConfirmationReasonFfi]
    )
    case copyOnly(
        URL,
        displayHost: MarkdownLinkDisplayHostFfi?,
        reasons: [MarkdownLinkConfirmationReasonFfi]
    )
    case blocked
}

/// Tap-time gate for message links. The markdown builder already refuses to
/// attach disallowed schemes at render time; this second gate decides routing.
nonisolated enum MessageLinkPolicy {

    private static let externalSchemes: Set<String> = [
        "http", "https", "mailto", "tel",
    ]

    private static let webSocketSchemes: Set<String> = [
        "ws", "wss",
    ]

    static func isWebSocketScheme(_ scheme: String?) -> Bool {
        guard let scheme = scheme?.lowercased() else { return false }
        return webSocketSchemes.contains(scheme)
    }

    static func isValidWebSocketURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard raw.utf8.count <= ContentSanitizer.maxImageURLLength,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              isWebSocketScheme(components.scheme),
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let host = components.host,
              !host.isEmpty,
              let schemeEnd = raw.range(of: "://")?.upperBound
        else { return false }

        let rest = raw[schemeEnd...]
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        let hostPort = rest[..<authorityEnd]
        guard !hostPort.isEmpty, !hostPort.contains("@") else { return false }

        let rawPort: Substring?
        if hostPort.hasPrefix("[") {
            guard let closeBracket = hostPort.firstIndex(of: "]") else { return false }
            let ipv6 = hostPort[hostPort.index(after: hostPort.startIndex)..<closeBracket]
            guard isValidIPv6Literal(ipv6) else { return false }
            let trailing = hostPort[hostPort.index(after: closeBracket)...]
            if trailing.isEmpty {
                rawPort = nil
            } else if trailing.hasPrefix(":") {
                rawPort = trailing.dropFirst()
            } else {
                return false
            }
        } else {
            rawPort = hostPort.firstIndex(of: ":").map { hostPort[hostPort.index(after: $0)...] }
            guard host != ".",
                  !host.hasPrefix("."),
                  !host.contains(".."),
                  host.unicodeScalars.allSatisfy(isValidHostScalar)
            else { return false }
        }

        if let rawPort {
            guard !rawPort.isEmpty,
                  rawPort.count <= 5,
                  rawPort.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
                  let port = Int(rawPort),
                  (1...65535).contains(port),
                  components.port == port
            else { return false }
        } else if components.port != nil {
            return false
        }
        return true
    }

    private static func isValidIPv6Literal(_ literal: Substring) -> Bool {
        guard !literal.isEmpty else { return false }
        var address = in6_addr()
        return String(literal).withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    }

    private static func isValidHostScalar(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        if value < 0x80 {
            return (0x30...0x39).contains(value)
                || (0x41...0x5A).contains(value)
                || (0x61...0x7A).contains(value)
                || value == 0x2D
                || value == 0x2E
        }
        let category = scalar.properties.generalCategory
        return !scalar.properties.isWhitespace && category != .control && category != .format
    }

    static func action(for url: URL) -> MessageLinkAction {
        guard let scheme = url.scheme?.lowercased() else { return .blocked }
        switch scheme {
        case _ where DeepLink.isKnownInteropScheme(scheme), "nostr":
            // All Marmot-ecosystem schemes route in-app — generated links are
            // canonical `marmot://`, so flavor no longer implies another
            // install. DeepLink validates the payload (bech32 checksum for
            // profiles, 32-byte hex for chats); anything that fails stays inert.
            switch DeepLink.parse(string: url.absoluteString) {
            case .profile(let npub):
                return .openProfile(npub: npub)
            case .chat(let groupIdHex):
                return .openChat(groupIdHex: groupIdHex)
            case nil:
                return .blocked
            }
        case _ where externalSchemes.contains(scheme):
            return .confirmExternal(url)
        case _ where webSocketSchemes.contains(scheme):
            return isValidWebSocketURL(url) ? .copyOnly(url) : .blocked
        default:
            return .blocked
        }
    }
}

nonisolated extension MessageLinkPolicy {
    static func action(for url: URL, verdict: MarkdownLinkVerdictFfi) -> MessageLinkVerdictAction {
        switch verdict {
        case .inert:
            return .blocked
        case .inApp(let raw):
            let target = URL(string: raw) ?? url
            switch action(for: target) {
            case .openProfile(let npub): return .openProfile(npub: npub)
            case .openChat(let groupIdHex): return .openChat(groupIdHex: groupIdHex)
            case .confirmExternal, .copyOnly, .blocked: return .blocked
            }
        case .external(let raw, let displayHost, let reasons):
            let target = URL(string: raw) ?? url
            if isWebSocketScheme(target.scheme) {
                guard isValidWebSocketURL(target) else { return .blocked }
                return .copyOnly(target, displayHost: displayHost, reasons: reasons)
            }
            if reasons.isEmpty {
                return .openExternalDirectly(target)
            }
            return .confirmExternal(target, displayHost: displayHost, reasons: reasons)
        }
    }

    static func copyText(for url: URL) -> String? {
        action(for: url) == .blocked ? nil : url.absoluteString
    }
}
