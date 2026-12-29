import Foundation
import Synchronization
import MarmotKit
import Testing
@testable import whitenoise_ios

/// The DNS-resolution SSRF gate: a public-looking host that resolves to a
/// private/loopback/link-local address must be refused. Uses an injected
/// resolver so no real DNS is involved.
struct HostResolutionGuardTests {

    @Test(arguments: ["198.51.100.1", "fec0::1", "2001:db8::1", "64:ff9b:1::1"])
    func rejectsSingleAndMixedSpecialUseDNSAnswers(address: String) {
        for answers in [[address], ["93.184.216.34", address]] {
            let resolver: HostResolutionGuard.Resolver = { _ in answers }
            #expect(throws: HostResolutionGuard.GuardError.resolvesToPrivateAddress) {
                try HostResolutionGuard.resolvedPublicAddresses("cdn.example", resolver: resolver)
            }
        }
    }

    @Test(arguments: ["198.18.0.0", "198.18.0.1", "198.19.255.255"])
    func fakeIPDNSAnswersRemainUsable(address: String) throws {
        let resolver: HostResolutionGuard.Resolver = { _ in [address] }
        #expect(!HostResolutionGuard.resolvesToPrivateAddress("cdn.example", resolver: resolver))
        #expect(try HostResolutionGuard.resolvedPublicAddresses("cdn.example", resolver: resolver) == [address])
        #expect(ContentSanitizer.isNonPublicAddressLiteral(address))
        #expect(!ContentSanitizer.isNonPublicResolvedAddress(address))
    }

    @Test func fakeIPAnswerDoesNotExcuseAnotherPrivateAnswer() {
        let resolver: HostResolutionGuard.Resolver = { _ in ["198.18.0.1", "10.0.0.1"] }
        #expect(throws: HostResolutionGuard.GuardError.resolvesToPrivateAddress) {
            try HostResolutionGuard.resolvedPublicAddresses("cdn.example", resolver: resolver)
        }
    }

    @Test func publicResolvedAddressIsAllowed() throws {
        let resolver: HostResolutionGuard.Resolver = { _ in ["93.184.216.34"] }
        #expect(!HostResolutionGuard.resolvesToPrivateAddress("example.com", resolver: resolver))
        #expect(
            try HostResolutionGuard.resolvedPublicAddresses("example.com", resolver: resolver)
                == ["93.184.216.34"]
        )
    }

    @Test func loopbackResolvedAddressIsBlocked() {
        let resolver: HostResolutionGuard.Resolver = { _ in ["127.0.0.1"] }
        #expect(HostResolutionGuard.resolvesToPrivateAddress("127-0-0-1.nip.io", resolver: resolver))
    }

    @Test func privateResolvedAddressIsBlocked() {
        let resolver: HostResolutionGuard.Resolver = { _ in ["10.0.0.5"] }
        #expect(HostResolutionGuard.resolvesToPrivateAddress("10-0-0-5.sslip.io", resolver: resolver))
    }

    @Test func linkLocalMetadataAddressIsBlocked() {
        let resolver: HostResolutionGuard.Resolver = { _ in ["169.254.169.254"] }
        #expect(HostResolutionGuard.resolvesToPrivateAddress("metadata.example", resolver: resolver))
    }

    @Test func ipv6LoopbackResolvedAddressIsBlocked() {
        let resolver: HostResolutionGuard.Resolver = { _ in ["::1"] }
        #expect(HostResolutionGuard.resolvesToPrivateAddress("evil.example", resolver: resolver))
    }

    @Test func anyPrivateAddressInMixedResolutionIsBlocked() {
        // Round-robin DNS that mixes a public and a private answer must fail
        // closed on the private one.
        let resolver: HostResolutionGuard.Resolver = { _ in ["93.184.216.34", "192.168.1.10"] }
        #expect(HostResolutionGuard.resolvesToPrivateAddress("rebind.example", resolver: resolver))
        #expect(throws: HostResolutionGuard.GuardError.resolvesToPrivateAddress) {
            try HostResolutionGuard.resolvedPublicAddresses("rebind.example", resolver: resolver)
        }
    }

    @Test func unresolvableHostFailsClosedForPinnedFetch() {
        let resolver: HostResolutionGuard.Resolver = { _ in [] }
        #expect(throws: HostResolutionGuard.GuardError.resolutionFailed) {
            try HostResolutionGuard.resolvedPublicAddresses("nxdomain.example", resolver: resolver)
        }
    }

    @Test func throughTorMediaHostsAreNotLookedUpLocally() {
        let locators = [
            MediaLocatorFfi(kind: EncryptedMediaLocatorValidation.blossomKind, value: "https://media.example/blob"),
        ]
        let unsafe = [
            MediaLocatorFfi(kind: EncryptedMediaLocatorValidation.blossomKind, value: "http://media.example/blob"),
        ]
        let lookups = Mutex(0)

        #expect(EncryptedMediaLocatorValidation.isSafeToDownload(locators, namesResolveThroughTor: true) { _ in
            lookups.withLock { $0 += 1 }
            return []
        })
        // The static checks still apply.
        #expect(!EncryptedMediaLocatorValidation.isSafeToDownload(unsafe, namesResolveThroughTor: true) { _ in [] })
        #expect(lookups.withLock { $0 } == 0)

        #expect(!EncryptedMediaLocatorValidation.isSafeToDownload(locators, namesResolveThroughTor: false) { _ in
            lookups.withLock { $0 += 1 }
            return ["10.0.0.5"]
        })
        #expect(lookups.withLock { $0 } == 1)
    }

    @Test func mediaLocatorResolutionFailsClosedOnPrivateOrMissingDns() {
        let locators = [
            MediaLocatorFfi(kind: EncryptedMediaLocatorValidation.blossomKind, value: "https://media.example/blob"),
        ]
        #expect(EncryptedMediaLocatorValidation.resolvesOnlyToPublicAddresses(locators) { _ in
            ["93.184.216.34"]
        })
        #expect(!EncryptedMediaLocatorValidation.resolvesOnlyToPublicAddresses(locators) { _ in
            ["10.0.0.5"]
        })
        #expect(!EncryptedMediaLocatorValidation.resolvesOnlyToPublicAddresses(locators) { _ in
            []
        })
    }
}
