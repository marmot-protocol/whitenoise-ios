import Foundation
import Network
import Synchronization
import Testing
@testable import MarmotKit
@testable import whitenoise_ios

struct HostNetworkRouteTests {
    private func status(
        _ endpoint: String = "192.168.1.20:9050",
        authenticated: Bool = false,
        torEgress: Bool
    ) -> HostNetworkRoute.Status {
        .init(proxied: true, endpoint: endpoint, authenticated: authenticated, torEgress: torEgress)
    }

    private func decide(_ status: HostNetworkRoute.Status?, _ purpose: HostNetworkRoute.Purpose = .peerContent) -> HostNetworkRoute.Decision {
        HostNetworkRoute.decision(for: status, purpose: purpose, token: "0123456789abcdef")
    }

    @Test func offGoesDirect() {
        #expect(decide(.init(proxied: false, endpoint: nil, authenticated: false, torEgress: false)) == .direct)
    }

    @Test func nothingInstalledYetRefuses() {
        #expect(decide(nil) == .refuse(.noRouteYet))
    }

    @Test(arguments: [false, true])
    func torGetsMadeUpLoginsOfItsOwnPerPurpose(userHasLogin: Bool) throws {
        let peer = try #require(try HostNetworkRoute.proxy(for: decide(status(authenticated: userHasLogin, torEgress: true))))
        let donations = try #require(try HostNetworkRoute.proxy(for: decide(status(torEgress: true), .donations)))

        #expect(peer.host == "192.168.1.20" && peer.port == 9050 && peer.resolvesNames)
        #expect(peer.username == "wn-peer-0123456789ab" && peer.password == "0123456789abcdef")
        // Separate circuits for donations and content from chats.
        #expect(donations.username != peer.username)
    }

    @Test func anotherProxyWithoutALoginIsUsedWithLocalLookups() {
        #expect(decide(status("[fd00::20]:1080", torEgress: false))
            == .proxy(.init(host: "fd00::20", port: 1080, username: nil, password: nil, resolvesNames: false)))
    }

    @Test func anotherProxyWithALoginRefusesRatherThanKeepASecondCopy() {
        #expect(decide(status(authenticated: true, torEgress: false)) == .refuse(.unavailableWithThisProxy))
    }

    @Test func aRefusedRouteThrowsAndNeverConfiguresDirect() {
        let configuration = URLSessionConfiguration.ephemeral

        #expect(throws: HostNetworkRoute.RouteError.unavailableWithThisProxy) {
            try HostNetworkRoute.apply(.refuse(.unavailableWithThisProxy), to: configuration)
        }
        #expect(configuration.proxyConfigurations.isEmpty)
    }

    @Test func aProxiedRouteConfiguresTheSessionWithoutFailover() throws {
        let configuration = URLSessionConfiguration.ephemeral
        let proxy = HostNetworkRoute.Proxy(host: "192.168.1.20", port: 9050, username: nil, password: nil, resolvesNames: true)

        try HostNetworkRoute.apply(.proxy(proxy), to: configuration)

        let applied = try #require(configuration.proxyConfigurations.first)
        #expect(configuration.proxyConfigurations.count == 1)
        #expect(!applied.allowFailover)
    }
}

struct PinnedHTTPSFetcherRouteTests {
    private let tor = HostNetworkRoute.Proxy(host: "192.168.1.20", port: 9050, username: "a", password: "b", resolvesNames: true)
    private let socks = HostNetworkRoute.Proxy(host: "192.168.1.30", port: 1080, username: nil, password: nil, resolvesNames: false)

    private struct Seen: Sendable, Equatable {
        let endpoint: PinnedHTTPSFetcher.Endpoint
        let proxy: HostNetworkRoute.Proxy?
    }

    /// What the fetcher looked up and where it connected.
    private final class Probe: Sendable {
        let lookups = Mutex(0)
        let seen = Mutex<[Seen]>([])
    }

    private func fetch(
        _ urlText: String,
        route: HostNetworkRoute.Decision,
        answers: [String] = ["93.184.216.34"],
        probe: Probe
    ) async throws -> Data {
        try await PinnedHTTPSFetcher.fetch(
            URLRequest(url: try #require(URL(string: urlText))),
            maximumResponseBytes: 1024,
            resolver: { _ in probe.lookups.withLock { $0 += 1 }; return answers },
            route: { route },
            attempt: { _, url, endpoint, _, _, proxy in
                probe.seen.withLock { $0.append(Seen(endpoint: endpoint, proxy: proxy)) }
                return PinnedHTTPSFetcher.PinnedResponse(
                    data: Data([1]),
                    response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            }
        ).0
    }

    @Test func throughTorTheHostnameGoesToTorWithoutALocalLookup() async throws {
        let probe = Probe()

        _ = try await fetch("https://cdn.example/avatar.png", route: .proxy(tor), probe: probe)

        #expect(probe.lookups.withLock { $0 } == 0)
        #expect(probe.seen.withLock { $0 } == [Seen(
            endpoint: .init(address: "cdn.example", tlsServerName: "cdn.example", port: 443), proxy: tor
        )])
    }

    @Test func throughAnotherProxyTheCheckedAddressGoesThroughTheProxy() async throws {
        let probe = Probe()

        _ = try await fetch("https://cdn.example/avatar.png", route: .proxy(socks), probe: probe)

        #expect(probe.lookups.withLock { $0 } == 1)
        #expect(probe.seen.withLock { $0 } == [Seen(
            endpoint: .init(address: "93.184.216.34", tlsServerName: "cdn.example", port: 443), proxy: socks
        )])
    }

    @Test func throughAnotherProxyAPrivateAnswerIsRefused() async throws {
        let probe = Probe()

        await #expect(throws: (any Error).self) {
            _ = try await fetch("https://nas.example/x.png", route: .proxy(socks), answers: ["192.168.1.1"], probe: probe)
        }
        #expect(probe.seen.withLock { $0.isEmpty })
    }

    @Test(arguments: ["https://cdn.example:8443/a.png", "https://10.0.0.1/a.png"])
    func throughTorTheUsualURLRulesStillApply(urlText: String) async throws {
        let probe = Probe()

        await #expect(throws: (any Error).self) {
            _ = try await fetch(urlText, route: .proxy(tor), probe: probe)
        }
        #expect(probe.seen.withLock { $0.isEmpty })
    }

    @Test func directConnectionsCarryNoProxy() async throws {
        let probe = Probe()

        _ = try await fetch("https://cdn.example/avatar.png", route: .direct, probe: probe)

        #expect(probe.seen.withLock { $0.map(\.proxy) } == [nil])
    }

    @Test func aRefusedRouteSendsNothing() async throws {
        let probe = Probe()

        await #expect(throws: HostNetworkRoute.RouteError.unavailableWithThisProxy) {
            _ = try await fetch("https://cdn.example/a.png", route: .refuse(.unavailableWithThisProxy), probe: probe)
        }
        #expect(probe.lookups.withLock { $0 } == 0)
        #expect(probe.seen.withLock { $0.isEmpty })
    }

    @Test(arguments: [HostNetworkRoute.Decision.direct, .proxy(HostNetworkRoute.Proxy(
        host: "192.168.1.30", port: 1080, username: nil, password: nil, resolvesNames: false
    ))])
    func anOnionNameIsOnlyEverAskedOfTor(route: HostNetworkRoute.Decision) async throws {
        let probe = Probe()

        await #expect(throws: PinnedHTTPSFetcher.FetchError.invalidRequest) {
            _ = try await fetch("https://exampleonionaddress.onion/a.png", route: route, probe: probe)
        }
        #expect(probe.lookups.withLock { $0 } == 0)
        #expect(probe.seen.withLock { $0.isEmpty })
    }

    @Test func eachRedirectAsksForTheRouteAgain() async throws {
        let asked = Mutex(0)
        let first = Mutex(true)

        _ = try await PinnedHTTPSFetcher.fetch(
            URLRequest(url: try #require(URL(string: "https://cdn.example/start.png"))),
            maximumResponseBytes: 1024,
            resolver: { _ in ["93.184.216.34"] },
            route: { asked.withLock { $0 += 1 }; return .direct },
            attempt: { _, url, _, _, _, _ in
                let redirect = first.withLock { value in defer { value = false }; return value }
                return PinnedHTTPSFetcher.PinnedResponse(
                    data: Data(),
                    response: HTTPURLResponse(
                        url: url, statusCode: redirect ? 302 : 200, httpVersion: "HTTP/1.1",
                        headerFields: redirect ? ["Location": "https://cdn.example/next.png"] : nil
                    )!
                )
            }
        )

        #expect(asked.withLock { $0 } == 2)
    }
}
