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
        guard url.absoluteString.utf8.count <= ContentSanitizer.maxImageURLLength,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              isWebSocketScheme(components.scheme),
              let host = components.host,
              !host.isEmpty
        else { return false }
        if !host.contains(":") {
            if host == "." || host.hasPrefix(".") || host.contains("..") {
                return false
            }
        }
        if let port = components.port, !(1...65535).contains(port) {
            return false
        }
        return true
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
            if case .copyOnly(let target) = action(for: url) {
                return .copyOnly(target, displayHost: nil, reasons: [])
            }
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
