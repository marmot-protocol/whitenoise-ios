import Testing
@testable import MarmotKit
@testable import whitenoise_ios

struct NetworkChoiceTests {
    @Test(arguments: ["192.168.1.20:9050", "127.0.0.1:1", "[::1]:9050", "[2001:db8::7]:1080"])
    func numericEndpointsParse(_ endpoint: String) {
        #expect(NetworkChoice.parseEndpoint(endpoint) != nil)
    }

    @Test(arguments: [
        "localhost:9050", "tor.lan:9050", "192.168.1.20", "192.168.1.20:0", "192.168.1.20:65536",
        "192.168.1.20:+9050", "::1:9050", "[::1]9050", "[fe80::1%en0]:9050", "192.168.1:9050",
    ])
    func endpointsMDKRefusesDoNotParse(_ endpoint: String) {
        #expect(NetworkChoice.parseEndpoint(endpoint) == nil)
    }

    @Test func directChoiceIsAlwaysValidAndTurnsTheProxyOff() {
        let choice = NetworkChoice(kind: .direct, endpoint: "not an address")
        #expect(choice.problem == nil)
        #expect(choice.policy.mode == .off)
        #expect(choice.policy.proxyEndpoint.isEmpty)
    }

    @Test func torAlwaysResolvesNamesThroughTheProxy() {
        let tor = NetworkChoice(kind: .tor, endpoint: " 192.168.1.20:9050 ")
        #expect(tor.problem == nil)
        #expect(tor.policy.mode == .required)
        #expect(tor.policy.torEgress)
        #expect(tor.policy.proxyEndpoint == "192.168.1.20:9050")

        let socks5 = NetworkChoice(kind: .socks5, endpoint: "10.0.0.5:1080")
        #expect(!socks5.policy.torEgress)
    }

    @Test func loginNeedsBothPartsWithinMDKsLimit() {
        var choice = NetworkChoice(kind: .tor, endpoint: "192.168.1.20:9050", usesLogin: true, username: "circuit")
        #expect(choice.problem == .incompleteLogin)
        choice.password = String(repeating: "x", count: NetworkChoice.maximumLoginBytes)
        #expect(choice.problem == .loginTooLong)
        choice.password = "a\u{0}b"
        #expect(choice.problem == .loginHasInvalidCharacters)
        choice.password = "secret"
        #expect(choice.problem == nil)

        // Turning the login off sends none, whatever the fields still hold.
        choice.usesLogin = false
        #expect(choice.policy.username.isEmpty && choice.policy.password.isEmpty)
    }

    @Test func savedLoginMustBeEnteredAgainOrTurnedOff() {
        let status = NetworkStatusFfi(mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: true, torEgress: true)
        var choice = NetworkChoice(status: status)
        #expect(choice.kind == .tor)
        #expect(choice.usesLogin)
        #expect(choice.problem == .savedLoginNeedsReentry)

        choice.usesLogin = false
        #expect(choice.problem == nil)
    }

    @Test func prefillsFromWhatMDKReports() {
        #expect(NetworkChoice(status: nil) == .direct)
        #expect(NetworkChoice(status: NetworkStatusFfi(mode: .off, proxyEndpoint: nil, authenticated: false, torEgress: false)) == .direct)

        let socks5 = NetworkChoice(status: NetworkStatusFfi(
            mode: .required, proxyEndpoint: "[::1]:1080", authenticated: false, torEgress: false))
        #expect(socks5.kind == .socks5)
        #expect(socks5.endpoint == "[::1]:1080")
        #expect(socks5.problem == nil)
    }
}
