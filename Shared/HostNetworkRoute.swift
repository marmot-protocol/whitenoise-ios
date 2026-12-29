import Foundation
import MarmotKit
import Network
import Synchronization

/// How the app's own requests (link previews, NIP-05, remote images, GIF and
/// image search, donations) go out under the proxy setting MarmotKit routes
/// by in this process. MarmotKit's own traffic never comes through here.
///
/// - Off: direct.
/// - Tor: through the same SOCKS port, with made-up logins of their own so
///   Tor gives them circuits apart from MarmotKit's and per purpose. Tor
///   accepts any login. Names resolve through Tor.
/// - Another SOCKS5 proxy without a login: through it, to addresses this
///   network's DNS looked up and the app checked, as MarmotKit does.
/// - Another SOCKS5 proxy with a login: refused. MDK seals that login and
///   never returns it, and White Noise keeps no second copy.
/// - Nothing installed yet: refused, since no route has been chosen.
nonisolated enum HostNetworkRoute {
    struct Proxy: Sendable, Equatable {
        let host: String
        let port: UInt16
        let username: String?
        let password: String?
        /// Tor: the proxy resolves names, so none are looked up locally.
        let resolvesNames: Bool
    }

    enum Decision: Sendable, Equatable {
        case direct
        case proxy(Proxy)
        case refuse(RouteError)
    }

    /// Why a request didn't go out.
    enum RouteError: Error, Equatable, Sendable {
        /// The proxy in use has a login the app can't use for its own requests.
        case unavailableWithThisProxy
        /// No route is chosen in this process yet.
        case noRouteYet
    }

    /// Each purpose gets its own Tor circuit, so a donation and a peer's link
    /// preview can't be tied together by exit address.
    enum Purpose: String, Sendable {
        /// Avatars, link previews, NIP-05, GIFs and images from chats.
        case peerContent = "peer"
        /// The donation service and its Stripe pages.
        case donations = "donate"
    }

    /// The policy MDK routes by, as far as the app's requests need it.
    struct Status: Sendable, Equatable {
        let proxied: Bool
        let endpoint: String?
        let authenticated: Bool
        let torEgress: Bool
    }

    /// The decision for the policy MDK routes by now.
    static func current(for purpose: Purpose = .peerContent) -> Decision {
        decision(for: liveStatus(), purpose: purpose)
    }

    /// Whether names resolve through Tor in this process. Only then would a
    /// local DNS lookup reveal something MDK itself doesn't: a non-Tor proxy
    /// gets addresses this network's DNS already looked up.
    static func resolvesNamesThroughTor() -> Bool {
        guard let status = liveStatus() else { return false }
        return status.proxied && status.torEgress
    }

    /// Cached once a policy is installed: it never changes for the life of
    /// the process. `nil` is never cached.
    private static func liveStatus() -> Status? {
        if let cached = cached.withLock({ $0 }) { return cached }
        guard let ffi = try? networkStatus() else { return nil }
        let status = Status(
            proxied: ffi.mode == .required,
            endpoint: ffi.proxyEndpoint,
            authenticated: ffi.authenticated,
            torEgress: ffi.torEgress
        )
        cached.withLock { $0 = status }
        return status
    }

    private static let cached = Mutex<Status?>(nil)

    static func decision(for status: Status?, purpose: Purpose, token: String = processToken) -> Decision {
        guard let status else { return .refuse(.noRouteYet) }
        guard status.proxied else { return .direct }
        guard let endpoint = status.endpoint, let (host, port) = parseEndpoint(endpoint) else {
            return .refuse(.unavailableWithThisProxy)
        }
        if status.torEgress {
            return .proxy(Proxy(
                host: host, port: port,
                username: "wn-\(purpose.rawValue)-\(token.prefix(12))", password: token,
                resolvesNames: true
            ))
        }
        guard !status.authenticated else { return .refuse(.unavailableWithThisProxy) }
        return .proxy(Proxy(host: host, port: port, username: nil, password: nil, resolvesNames: false))
    }

    /// Throws when the decision is to refuse, else returns the proxy or `nil`.
    static func proxy(for decision: Decision) throws -> Proxy? {
        switch decision {
        case .direct: return nil
        case .proxy(let proxy): return proxy
        case .refuse(let reason): throw reason
        }
    }

    /// `ip:port` or `[ipv6]:port`, as MDK reports the endpoint.
    static func parseEndpoint(_ endpoint: String) -> (String, UInt16)? {
        let host: Substring
        let portText: Substring
        if endpoint.hasPrefix("[") {
            guard let close = endpoint.firstIndex(of: "]"),
                  endpoint[endpoint.index(after: close)...].hasPrefix(":")
            else { return nil }
            host = endpoint[endpoint.index(after: endpoint.startIndex)..<close]
            portText = endpoint[endpoint.index(close, offsetBy: 2)...]
            guard IPv6Address(String(host)) != nil else { return nil }
        } else {
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, IPv4Address(String(parts[0])) != nil else { return nil }
            host = parts[0]
            portText = parts[1]
        }
        guard let port = UInt16(portText), port != 0 else { return nil }
        return (String(host), port)
    }

    /// One random token per process: the app's own requests get new circuits
    /// each launch.
    static let processToken: String = {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return status == errSecSuccess
            ? bytes.map { String(format: "%02x", $0) }.joined()
            : UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }()
}

extension HostNetworkRoute.Proxy {
    /// A SOCKS5 hop that never falls back to a direct connection. With a
    /// hostname target the proxy resolves the name.
    var configuration: ProxyConfiguration {
        var configuration = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
        )
        configuration.allowFailover = false
        if let username, let password {
            configuration.applyCredential(username: username, password: password)
        }
        return configuration
    }
}

extension HostNetworkRoute {
    /// Routes a URLSession the same way; throws instead of letting a refused
    /// request go out directly.
    static func apply(_ decision: Decision, to configuration: URLSessionConfiguration) throws {
        if let proxy = try proxy(for: decision) {
            configuration.proxyConfigurations = [proxy.configuration]
        }
    }
}

extension NWParameters {
    /// Sends this connection through `proxy` as a SOCKS5 tunnel to the
    /// connection's endpoint. No failover to direct.
    func setSOCKSProxy(_ proxy: HostNetworkRoute.Proxy) {
        let privacy = NWParameters.PrivacyContext(description: "White Noise proxy")
        privacy.proxyConfigurations = [proxy.configuration]
        setPrivacyContext(privacy)
    }
}
