import Foundation
import MarmotKit

/// What tapping a link inside a message bubble does.
nonisolated enum MessageLinkAction: Equatable {
    case openProfile(npub: String)
    case openChat(groupIdHex: String)
    case confirmExternal(URL)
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
    case blocked
}

/// Tap-time gate for message links. The markdown builder already refuses to
/// attach disallowed schemes at render time; this second gate decides routing.
nonisolated enum MessageLinkPolicy {

    private static let externalSchemes: Set<String> = [
        "http", "https", "mailto", "tel",
    ]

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
            case .confirmExternal, .blocked: return .blocked
            }
        case .external(let raw, let displayHost, let reasons):
            let target = URL(string: raw) ?? url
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
