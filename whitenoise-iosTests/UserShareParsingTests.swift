import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct UserShareParsingTests {
    private let validHex = String(repeating: "ab", count: 32)
    private let secondHex = String(repeating: "cd", count: 32)

    @Test func formatAndParseRoundTripsWithOptionalNameAndCanonicalNpub() throws {
        let npub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: validHex))

        let withName = try #require(SharedUserText.value(name: "Alice", npub: npub))
        #expect(withName == "Alice\nnostr:\(npub)")
        let parsedWithName = try #require(SharedUser.parse(withName))
        #expect(parsedWithName.accountIdHex == validHex)
        #expect(parsedWithName.npub == npub)
        #expect(parsedWithName.name == "Alice")

        // Blank, nil, identical-to-npub, and raw-hex names omit the name line.
        for omitted in [nil, "", "   ", npub, validHex] {
            let formatted = try #require(SharedUserText.value(name: omitted, npub: npub))
            #expect(formatted == "nostr:\(npub)")
            let parsed = try #require(SharedUser.parse(formatted))
            #expect(parsed.accountIdHex == validHex)
            #expect(parsed.npub == npub)
            #expect(parsed.name == nil)
        }
    }

    @Test func parseAcceptsBareNpubUppercasePrefixAndSanitizesName() throws {
        let npub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: validHex))

        let bare = try #require(SharedUser.parse("  \(npub.uppercased())  "))
        #expect(bare.accountIdHex == validHex)
        #expect(bare.npub == npub)
        #expect(bare.name == nil)

        let withBidi = try #require(SharedUser.parse("Bob\u{202E}Test\nNOSTR:\(npub.uppercased())"))
        #expect(withBidi.accountIdHex == validHex)
        #expect(withBidi.npub == npub)
        #expect(withBidi.name == "BobTest")
        #expect(withBidi.name?.contains("\u{202E}") == false)

        // Name line containing raw 32-byte hex is dropped rather than rendered as hex.
        let hexName = try #require(SharedUser.parse("\(secondHex)\nnostr:\(npub)"))
        #expect(hexName.name == nil)
    }

    @Test func parseRejectsProseMultiLineInvalidBech32AndMultipleNpubs() throws {
        let npub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: validHex))
        let secondNpub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: secondHex))

        // Prose mentioning an npub stays plain text.
        #expect(SharedUser.parse("Check out nostr:\(npub)!") == nil)
        #expect(SharedUser.parse("Alice\nSay hi to nostr:\(npub)") == nil)

        // More than two non-empty lines is rejected.
        #expect(SharedUser.parse("Alice\nnostr:\(npub)\nextra line") == nil)

        // Two npubs in one message is rejected.
        #expect(SharedUser.parse("nostr:\(npub)\nnostr:\(secondNpub)") == nil)

        // Invalid bech32 and empty strings are rejected.
        #expect(SharedUser.parse("") == nil)
        #expect(SharedUser.parse("Alice\nnostr:npub1notvalidbech32") == nil)
        #expect(SharedUserText.value(name: "Alice", npub: "npub1notvalidbech32") == nil)

        // Control-character-only name line is rejected.
        #expect(SharedUser.parse("\u{202E}\u{200B}\nnostr:\(npub)") == nil)
    }

    @Test func outgoingNameUsesOnlyPublicProfileMetadataNeverPrivateNickname() throws {
        let npub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: validHex))

        // Public profile name takes precedence when present.
        let publicOnly = SharedUserText.outgoingName(
            publicProfileName: "Public Alice",
            searchProfile: nil
        )
        #expect(publicOnly == "Public Alice")

        // When no public profile name exists (e.g. only a device-local nickname was set),
        // fallback uses searchProfile metadata or omits the name entirely.
        let searchProfile = UserProfileMetadataFfi(
            name: "search-alice",
            displayName: "Alice From Search",
            about: nil,
            picture: nil,
            banner: nil,
            nip05: nil,
            lud16: nil
        )
        #expect(SharedUserText.outgoingName(publicProfileName: nil, searchProfile: searchProfile) == "Alice From Search")
        #expect(SharedUserText.outgoingName(publicProfileName: nil, searchProfile: nil) == nil)
        #expect(SharedUserText.value(name: nil, npub: npub) == "nostr:\(npub)")
    }
}
