import Foundation
import MarmotKit
import Network

/// The network route the user picks on the proxy screen.
///
/// The login stays in memory only: MDK stores and seals it, and never gives it
/// back. `NetworkPolicyFfi` prints its password, so never log a choice or the
/// policy it makes.
nonisolated struct NetworkChoice: Equatable, Sendable {
    enum Kind: Hashable, Sendable {
        /// Connect directly.
        case direct
        /// A Tor SOCKS port the user runs, such as a Tor daemon on another
        /// device in the same network. Names always resolve through Tor.
        case tor
        /// Any other SOCKS5 proxy. Names resolve with this network's DNS
        /// before the proxy is asked; choose `.tor` when the proxy is Tor.
        case socks5
    }

    /// What MDK would refuse, worded by the proxy screen before saving.
    enum Problem: Hashable, Sendable {
        case missingAddress
        case invalidAddress
        case incompleteLogin
        case loginTooLong
        case loginHasInvalidCharacters
        /// The saved policy has a login; saving without one would drop it.
        case savedLoginNeedsReentry
    }

    /// MDK's limit for username and password together, in UTF-8 bytes.
    static let maximumLoginBytes = 234

    var kind: Kind
    var endpoint: String
    var usesLogin: Bool
    var username: String
    var password: String
    /// The saved policy has a login that MDK never returns.
    let savedLoginNeedsReentry: Bool

    init(
        kind: Kind,
        endpoint: String = "",
        usesLogin: Bool = false,
        username: String = "",
        password: String = "",
        savedLoginNeedsReentry: Bool = false
    ) {
        self.kind = kind
        self.endpoint = endpoint
        self.usesLogin = usesLogin
        self.username = username
        self.password = password
        self.savedLoginNeedsReentry = savedLoginNeedsReentry
    }

    static let direct = NetworkChoice(kind: .direct)

    /// The choice a saved or live policy stands for, with the login fields
    /// empty because MDK never returns them.
    init(status: NetworkStatusFfi?) {
        guard let status, status.mode == .required else {
            self.init(kind: .direct)
            return
        }
        self.init(
            kind: status.torEgress ? .tor : .socks5,
            endpoint: status.proxyEndpoint ?? "",
            usesLogin: status.authenticated,
            savedLoginNeedsReentry: status.authenticated
        )
    }

    /// Whether names resolve through Tor rather than this network's DNS.
    var torEgress: Bool { kind == .tor }

    var policy: NetworkPolicyFfi {
        guard kind != .direct else {
            return NetworkPolicyFfi(mode: .off, proxyEndpoint: "", username: "", password: "", torEgress: false)
        }
        return NetworkPolicyFfi(
            mode: .required,
            proxyEndpoint: endpoint.trimmingCharacters(in: .whitespaces),
            username: usesLogin ? username : "",
            password: usesLogin ? password : "",
            torEgress: torEgress
        )
    }

    var problem: Problem? {
        guard kind != .direct else { return nil }
        let address = endpoint.trimmingCharacters(in: .whitespaces)
        if address.isEmpty { return .missingAddress }
        if Self.parseEndpoint(address) == nil { return .invalidAddress }
        guard usesLogin else { return nil }
        if username.isEmpty, password.isEmpty {
            return savedLoginNeedsReentry ? .savedLoginNeedsReentry : .incompleteLogin
        }
        if username.isEmpty || password.isEmpty { return .incompleteLogin }
        if username.utf8.contains(0) || password.utf8.contains(0) { return .loginHasInvalidCharacters }
        if username.utf8.count + password.utf8.count > Self.maximumLoginBytes { return .loginTooLong }
        return nil
    }

    /// Whether saving `other` instead would change the policy MDK stores:
    /// the login counts only while it is used, and addresses compare as
    /// parsed values, as MDK compares them.
    func hasSameEffect(as other: NetworkChoice) -> Bool {
        guard kind == other.kind else { return false }
        guard kind != .direct else { return true }
        guard Self.sameEndpoint(endpoint, other.endpoint), usesLogin == other.usesLogin else { return false }
        return !usesLogin || (username == other.username && password == other.password)
    }

    /// Two endpoint texts name the same address and port. Text that doesn't
    /// parse compares as typed.
    static func sameEndpoint(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.trimmingCharacters(in: .whitespaces)
        let right = rhs.trimmingCharacters(in: .whitespaces)
        guard let a = parsedAddress(left), let b = parsedAddress(right) else { return left == right }
        return a == b
    }

    /// The proxy is on this device or this network, where iOS asks for Local
    /// Network access before White Noise can reach it.
    var isLocalNetworkAddress: Bool {
        guard let (host, _) = Self.parseEndpoint(endpoint.trimmingCharacters(in: .whitespaces)) else { return false }
        if let v4 = IPv4Address(host) {
            let b = [UInt8](v4.rawValue)
            return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        }
        if let v6 = IPv6Address(host) {
            let b = [UInt8](v6.rawValue)
            return v6 == .loopback || (b[0] & 0xFE) == 0xFC || (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)
        }
        return false
    }

    private static func parsedAddress(_ endpoint: String) -> (Data, UInt16)? {
        guard let (host, port) = parseEndpoint(endpoint) else { return nil }
        if let v4 = IPv4Address(host) { return (v4.rawValue, port) }
        if let v6 = IPv6Address(host) { return (v6.rawValue, port) }
        return nil
    }

    /// A numeric `IPv4:port` or `[IPv6]:port` with a nonzero port, as MDK
    /// requires. Hostnames and IPv6 zones are refused.
    static func parseEndpoint(_ endpoint: String) -> (host: String, port: UInt16)? {
        let host: Substring
        let portText: Substring
        if endpoint.hasPrefix("[") {
            guard let close = endpoint.firstIndex(of: "]"),
                  endpoint[endpoint.index(after: close)...].hasPrefix(":")
            else { return nil }
            host = endpoint[endpoint.index(after: endpoint.startIndex)..<close]
            portText = endpoint[endpoint.index(close, offsetBy: 2)...]
            guard !host.contains("%"), IPv6Address(String(host)) != nil else { return nil }
        } else {
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            host = parts[0]
            portText = parts[1]
            // Four decimal parts, as Rust's parser reads them; inet_aton forms
            // such as 192.168.1 are refused there.
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4, octets.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  IPv4Address(String(host)) != nil
            else { return nil }
        }
        guard !portText.isEmpty, portText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = UInt16(portText), port != 0
        else { return nil }
        return (String(host), port)
    }
}
