import Testing
import Foundation
import MarmotKit
@testable import whitenoise_ios

/// Tap-time routing for links inside message bubbles: in-app destinations
/// stay in-app, the external allowlist asks for confirmation, and everything
/// else is inert.
struct MessageLinkPolicyTests {

    /// Checksum-valid npub from the NIP-19 test vectors.
    private let validNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
    private let groupIdHex = String(repeating: "ab", count: 32)

    private func action(_ raw: String) -> MessageLinkAction? {
        URL(string: raw).map(MessageLinkPolicy.action(for:))
    }

    @Test func marmotDeepLinksRouteInApp() {
        #expect(action("\(DeepLink.scheme)://profile/\(validNpub)") == .openProfile(npub: validNpub))
        #expect(action("\(DeepLink.scheme)://chat/\(groupIdHex)") == .openChat(groupIdHex: groupIdHex))
    }

    @Test func legacyWhiteNoiseDeepLinksRouteInApp() {
        #expect(action("\(DeepLink.legacyScheme)://profile/\(validNpub)") == .openProfile(npub: validNpub))
        #expect(action("\(DeepLink.legacyScheme)://chat/\(groupIdHex)") == .openChat(groupIdHex: groupIdHex))
    }

    @Test func marmotChatRejectsNonGroupIdPayloads() {
        #expect(action("\(DeepLink.scheme)://chat/abc") == .blocked)
        #expect(action("\(DeepLink.scheme)://unknown/route") == .blocked)
    }

    @Test func nostrProfileUrisRouteToProfile() {
        #expect(action("nostr:\(validNpub)") == .openProfile(npub: validNpub))
    }

    @Test func nostrNpubRejectsBadChecksumLikeQrScans() {
        let shapeOnly = "npub1" + String(repeating: "q", count: 58)
        #expect(action("nostr:\(shapeOnly)") == .blocked)
    }

    @Test func nostrUrisOfOtherKindsStayBlocked() {
        #expect(action("nostr:note1" + String(repeating: "q", count: 58)) == .blocked)
        #expect(action("nostr:nevent1" + String(repeating: "q", count: 58)) == .blocked)
    }

    @Test func externalSchemesAskForConfirmation() {
        for raw in [
            "https://example.com/a?b=c",
            "http://example.com",
            "mailto:a@b.com",
            "tel:+15551234567",
        ] {
            let url = URL(string: raw)!
            #expect(MessageLinkPolicy.action(for: url) == .confirmExternal(url), "url: \(raw)")
        }
    }

    @Test func otherFlavorAppSchemesRouteInApp() {
        // Generated links are canonical `marmot://` in every flavor, so a
        // scheme from another flavor is the same ecosystem, not another app.
        let otherMarmotScheme = DeepLink.scheme == "marmot-staging" ? "marmot" : "marmot-staging"
        let otherLegacyScheme = DeepLink.legacyScheme == "whitenoise-staging" ? "whitenoise" : "whitenoise-staging"
        for raw in [
            "\(otherMarmotScheme)://profile/\(validNpub)",
            "\(otherLegacyScheme)://profile/\(validNpub)",
        ] {
            #expect(action(raw) == .openProfile(npub: validNpub), "url: \(raw)")
        }
    }

    @Test func externalConfirmationBoundsLongPeerURLs() {
        withAppLanguage(.english) {
            let run = String(repeating: "a", count: 260)
            let url = URL(string: "https://example.com/\(run)?token=\(run)")!
            let text = MessageExternalLinkConfirmation.displayText(for: url)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)

            #expect(lines.count == 2)
            #expect(lines[0] == "This link opens example.com:")
            #expect(lines[1].count == 180)
            #expect(lines[1].contains("…"))
            #expect(!text.contains(run))
        }
    }

    @Test func externalConfirmationFlagsPunycodeHosts() {
        withAppLanguage(.english) {
            let url = URL(string: "https://xn--bcher-kva.example/path")!
            let text = MessageExternalLinkConfirmation.displayText(for: url)

            #expect(text.contains("b\u{00FC}cher.example (IDN/punycode: xn--bcher-kva.example)"))
            #expect(text.contains("https://xn--bcher-kva.example/path"))
        }
    }

    /// Regression for #427: a crafted `xn--` host punycode-decodes to a label
    /// carrying a bidi override (`xn--paypal-dm0c` → `pay\u{202E}pal`). The
    /// decoder output must be re-sanitized after decode so U+202E (and any
    /// other bidi/control/invisible-format scalar) never reaches the
    /// confirmation alert text and visually reorders the displayed host.
    @Test func externalConfirmationStripsBidiFromPunycodeDecodedHost() {
        withAppLanguage(.english) {
            let url = URL(string: "https://xn--paypal-dm0c.example/path")!
            let text = MessageExternalLinkConfirmation.displayText(for: url)

            #expect(!text.unicodeScalars.contains { $0.value == 0x202E })
            #expect(text.contains("paypal.example (IDN/punycode: xn--paypal-dm0c.example)"))
        }
    }

    /// Regression for #254: a crafted `xn--` label can drive the punycode
    /// decoder's `i` accumulator to exactly `Int.max`, which previously made
    /// the unguarded `n += i / outputCount` add trap. The decoder must bail to
    /// the raw host instead of crashing the link-confirmation text builder.
    @Test func externalConfirmationSurvivesPunycodeOverflowLabel() {
        withAppLanguage(.english) {
            let url = URL(string: "https://xn--hz767205604493046e.example/path")!
            let text = MessageExternalLinkConfirmation.displayText(for: url)

            // No trap: the malformed label is shown raw, not decoded.
            #expect(text.contains("xn--hz767205604493046e.example"))
            #expect(text.contains("https://xn--hz767205604493046e.example/path"))
        }
    }

    /// Regression for #296: a peer-controlled autolink host can carry a
    /// multi-thousand-character `xn--` label, and the punycode decoder grows
    /// its output with O(n) `Array.insert(_:at:)` calls (O(L²) overall) on the
    /// MainActor at tap time. The confirmation builder must cap the host before
    /// decode and bound the decoder's own output, so an over-long host is shown
    /// elided/raw without paying the quadratic cost or stalling the main thread.
    @Test func externalConfirmationBoundsOverlongPunycodeHost() {
        withAppLanguage(.english) {
            // ~7900-char single `xn--` label, within `maxMessageLength` (8000)
            // so it survives outbound capping but is far beyond what is shown.
            let hugeLabel = "xn--" + String(repeating: "a", count: 7900)
            let url = URL(string: "https://\(hugeLabel).example/path")!

            // Must return quickly; if the O(L²) decode ran on the full label
            // this would stall. Wall-clock isn't asserted here (it's a unit
            // test), but the input cap guarantees the decoder never sees it.
            let text = MessageExternalLinkConfirmation.displayText(for: url)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)

            #expect(lines.count == 2)
            // Host line is elided to the display cap (no decode, no IDN suffix).
            let hostLine = String(lines[0])
            #expect(hostLine.hasPrefix("This link opens "))
            #expect(hostLine.hasSuffix(":"))
            #expect(hostLine.contains("…"))
            #expect(!hostLine.contains("IDN/punycode"))
            // The full label never appears verbatim in the host display.
            #expect(!hostLine.contains(hugeLabel))
        }
    }

    @Test func externalConfirmationHandlesHostlessExternalURLs() {
        withAppLanguage(.english) {
            let url = URL(string: "mailto:a@b.com")!

            #expect(MessageExternalLinkConfirmation.displayText(for: url) == "This link opens:\nmailto:a@b.com")
        }
    }

    @Test func dangerousAndUnknownSchemesAreBlocked() {
        for raw in [
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,x",
            "ftp://h/x",
            "ssh://h",
        ] {
            #expect(action(raw) == .blocked, "url: \(raw)")
        }
    }

    @Test func verdictPolicyOpensCleanExternalDirectlyAndConfirmsFlaggedLinks() throws {
        let cleanURL = try #require(URL(string: "https://example.com"))
        let host = MarkdownLinkDisplayHostFfi(ascii: "example.com", unicode: "example.com")

        #expect(
            MessageLinkPolicy.action(
                for: cleanURL,
                verdict: .external(url: "https://example.com", displayHost: host, confirmationReasons: [])
            ) == .openExternalDirectly(cleanURL)
        )
        #expect(
            MessageLinkPolicy.action(
                for: cleanURL,
                verdict: .external(url: "https://example.com", displayHost: host, confirmationReasons: [.labelNotUrl])
            ) == .confirmExternal(cleanURL, displayHost: host, reasons: [.labelNotUrl])
        )
        #expect(MessageLinkPolicy.action(for: cleanURL, verdict: .inert) == .blocked)
    }

    @Test func webSocketSchemesRouteToCopyOnlyWithoutExternalOpen() throws {
        for raw in [
            "wss://relay.example.com",
            "wss://relay.example.com:8443/inbox?v=1",
            "wss://relay.example.com/inbox%23path",
            "ws://localhost:8080/ws",
            "ws://127.0.0.1:7777",
            "ws://[::1]:8080",
            "wss://[2001:db8::1]/ws",
            "WSS://RELAY.EXAMPLE.COM/Path",
            "wss://xn--bcher-kva.example/relay",
        ] {
            let url = try #require(URL(string: raw))
            #expect(MessageLinkPolicy.action(for: url) == .copyOnly(url), "url: \(raw)")
            let host = MarkdownLinkDisplayHostFfi(ascii: "relay.example.com", unicode: "relay.example.com")
            #expect(
                MessageLinkPolicy.action(
                    for: url,
                    verdict: .external(url: raw, displayHost: host, confirmationReasons: [])
                ) == .copyOnly(url, displayHost: host, reasons: []),
                "external verdict must never auto-open \(raw)"
            )
            #expect(
                MessageLinkPolicy.action(for: url, verdict: .inApp(url: raw)) == .blocked,
                "inApp verdict must stay blocked for \(raw)"
            )
            #expect(
                MessageLinkPolicy.action(for: url, verdict: .inert) == .blocked,
                "inert verdict stays blocked for \(raw)"
            )
        }
    }

    @Test func malformedWebSocketURLsStayBlocked() {
        for raw in [
            "ws://",
            "wss://",
            "wss:///path",
            "wss:relay.example.com",
            "wss://:443",
            "wss://.",
            "wss://.example.com",
            "wss://relay..example.com",
            "wss://[:::]",
            "wss://[::1]junk",
            "wss://[::1]:9999999999999999999999999999999/ws",
            "wss://relay%2Fexample.com",
            "wss://relay%20example.com",
            "wss://relay.example:9999999999999999999999999999999",
            "wss://relay.example:/path",
            "wss://relay.example.com:0",
            "wss://relay.example.com:65536",
            "wss://user:password@relay.example.com",
            "wss://user@relay.example.com",
            "wss://relay.example.com/inbox#fragment",
            "wss://relay.example.com/inbox#",
            "wss://relay.example.com/" + String(repeating: "x", count: ContentSanitizer.maxImageURLLength),
        ] {
            if let url = URL(string: raw) {
                #expect(MessageLinkPolicy.action(for: url) == .blocked, "url: \(raw)")
                #expect(
                    MessageLinkPolicy.action(
                        for: url,
                        verdict: .external(url: raw, displayHost: nil, confirmationReasons: [])
                    ) == .blocked,
                    "external: \(raw)"
                )
            }
        }
    }

    @Test func copyOnlyLinkDisplayTextBoundsSanitizesAndFlagsPunycode() throws {
        try withAppLanguage(.english) {
            let relay = try #require(URL(string: "wss://relay.example.com/inbox"))
            #expect(
                MessageExternalLinkConfirmation.displayText(for: relay, allowsExternalOpen: false)
                    == "This link points to relay.example.com:\nwss://relay.example.com/inbox"
            )

            let punycode = try #require(URL(string: "wss://xn--bcher-kva.example/relay"))
            let text = MessageExternalLinkConfirmation.displayText(for: punycode, allowsExternalOpen: false)
            #expect(text.contains("b\u{00FC}cher.example (IDN/punycode: xn--bcher-kva.example)"))
            #expect(text.contains("wss://xn--bcher-kva.example/relay"))
            #expect(!text.contains("opens"))
        }
    }
}
