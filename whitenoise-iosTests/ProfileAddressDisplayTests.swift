import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

struct ProfileAddressDisplayTests {
    @Test func formatsRootNip05AddressAsBareDomainForDisplay() {
        #expect(ProfileAddressDisplay.text(for: "_@example.com") == "example.com")
        #expect(ProfileAddressDisplay.text(for: "_@sub.example.org") == "sub.example.org")
        #expect(ProfileAddressDisplay.text(for: "alice@example.com") == "alice@example.com")
        #expect(ProfileAddressDisplay.text(for: "_x@example.com") == "_x@example.com")
        #expect(ProfileAddressDisplay.text(for: "_@") == "_@")
    }

    @MainActor
    @Test func voiceOverSpeaksRootNip05AddressAsBareDomain() async throws {
        let host = UIHostingController(
            rootView: ProfileIdentityValues(
                npub: nil,
                nostrAddress: "_@example.com",
                isAddressVerified: true
            )
        )
        try await withHostedWindow(host) { window in
            var element: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                element = accessibilityElement(labeled: "example.com", in: window)
                return element != nil
            }
            let addressElement = try #require(element)
            #expect(addressElement.accessibilityLabel == "example.com")
            #expect(addressElement.accessibilityValue == L10n.string("Verified address"))
            #expect(accessibilityElement(labeled: "_@example.com", in: window) == nil)
        }
    }

    @MainActor
    @Test func voiceOverKeepsNamedNip05AddressUnchanged() async throws {
        let host = UIHostingController(
            rootView: ProfileIdentityValues(
                npub: nil,
                nostrAddress: "alice@example.com",
                isAddressVerified: false
            )
        )
        try await withHostedWindow(host) { window in
            var element: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                element = accessibilityElement(labeled: "alice@example.com", in: window)
                return element != nil
            }
            let addressElement = try #require(element)
            #expect(addressElement.accessibilityLabel == "alice@example.com")
            #expect(addressElement.accessibilityValue == L10n.string("Not verified"))
        }
    }
}
