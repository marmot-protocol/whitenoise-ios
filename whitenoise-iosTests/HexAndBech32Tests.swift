import Foundation
import Testing
@testable import whitenoise_ios

/// #77 — hex validation/normalization is consolidated into one strict-ASCII
/// `Hex` utility shared across DeepLink, NostrProfileReference, and
/// MessageSemantics.
struct HexValidationTests {
    private let valid64 = String(repeating: "a", count: 64)

    @Test func isHexAcceptsAsciiHexOfAnyLength() {
        #expect(Hex.isHex("0"))
        #expect(Hex.isHex("deadBEEF00"))
        #expect(Hex.isHex(valid64))
    }

    @Test func isHexRejectsEmptyAndNonAsciiHexDigits() {
        #expect(!Hex.isHex(""))
        #expect(!Hex.isHex("xyz"))
        #expect(!Hex.isHex("dead beef"))
        // Character.isHexDigit accepts these; the strict ASCII check must not, so
        // peer-controlled content cannot masquerade as a valid identifier.
        #expect(!Hex.isHex("１２３４"))      // fullwidth digits U+FF11…
        #expect(!Hex.isHex("dead𝟨eef"))     // U+1D7E8 MATHEMATICAL SANS-SERIF DIGIT SIX
    }

    @Test func is32BytesRequiresExactly64AsciiHexChars() {
        #expect(Hex.is32Bytes(valid64))
        #expect(Hex.is32Bytes(valid64.uppercased()))
        #expect(!Hex.is32Bytes(String(repeating: "a", count: 63)))
        #expect(!Hex.is32Bytes(String(repeating: "a", count: 65)))
        #expect(!Hex.is32Bytes(String(repeating: "g", count: 64)))
    }

    @Test func normalizedGroupIdHexAcceptsOpaqueEngineLengths() {
        // 16-byte (current engine) and 32-byte ids both normalize.
        #expect(Hex.normalizedGroupIdHex(String(repeating: "AB", count: 16)) == String(repeating: "ab", count: 16))
        #expect(Hex.normalizedGroupIdHex(String(repeating: "ab", count: 32)) == String(repeating: "ab", count: 32))
        #expect(Hex.normalizedGroupIdHex("  AB12  ") == "ab12")
        // Odd length, non-hex, blank, and oversized inputs are rejected.
        #expect(Hex.normalizedGroupIdHex("abc") == nil)
        #expect(Hex.normalizedGroupIdHex("zz") == nil)
        #expect(Hex.normalizedGroupIdHex("") == nil)
        #expect(Hex.normalizedGroupIdHex(String(repeating: "ab", count: 65)) == nil)
        #expect(Hex.normalizedGroupIdHex(nil) == nil)
    }

    @Test func normalized32BytesTrimsValidatesAndLowercases() {
        #expect(Hex.normalized32Bytes("  \(valid64.uppercased())  ") == valid64)
        #expect(Hex.normalized32Bytes(nil) == nil)
        #expect(Hex.normalized32Bytes("") == nil)
        #expect(Hex.normalized32Bytes(String(repeating: "a", count: 63)) == nil)
    }
}

/// #33 — Bech32 charset lookup is now an O(1) dictionary; decoding must remain
/// byte-for-byte identical for known references.
struct Bech32CharsetLookupTests {

    private let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
    private let nprofile = "nprofile1qqsrhuxx8l9ex335q7he0f09aej04zpazpl0ne2cgukyawd24mayt8gpp4mhxue69uhhytnc9e3k7mgpz4mhxue69uhkg6nzv9ejuumpv34kytnrdaksjlyr9p"
    private let nprofileHex = "3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d"

    @Test func memberRefAcceptsChecksumValidNpub() {
        #expect(NostrProfileReference.memberRef(fromReference: npub) == npub)
    }

    @Test func memberRefRejectsNpubWithBadChecksum() {
        #expect(NostrProfileReference.memberRef(fromReference: "npub1" + String(repeating: "q", count: 58)) == nil)
    }

    @Test func memberRefNormalizesUppercaseNpubToLowercase() {
        // BIP-173 permits all-uppercase bech32 and bech32Decode accepts it, so
        // an uppercase npub must normalize to the canonical lowercase form to
        // match the hex/nprofile branches and de-dup correctly downstream (#232).
        #expect(NostrProfileReference.memberRef(fromReference: npub.uppercased()) == npub)
    }

    @Test func decodesKnownNprofileToPubkeyHex() {
        #expect(NostrProfileReference.memberRef(fromReference: nprofile) == nprofileHex)
    }

    @Test func rejectsReferenceWithCharacterOutsideCharset() {
        // 'b' is not part of the bech32 charset, so a data part containing it
        // must fail the lookup and decode to nil rather than misindex.
        #expect(NostrProfileReference.memberRef(fromReference: "nprofile1bbbbbb") == nil)
    }

    @Test func rejectsOverlongBech32ReferencesBeforeDecode() {
        let overlongNpub = "npub1" + String(repeating: "q", count: 4_096)
        let overlongNprofile = "nprofile1" + String(repeating: "q", count: 4_096)

        #expect(NostrProfileReference.memberRef(fromReference: overlongNpub) == nil)
        #expect(NostrProfileReference.pubkeyHex(fromBech32: overlongNpub) == nil)
        #expect(NostrProfileReference.memberRef(from: "nostr:\(overlongNprofile)") == nil)
        #expect(DeepLink.parse(string: overlongNpub) == nil)
        #expect(DeepLink.parse(string: "\(DeepLink.scheme)://profile/\(overlongNprofile)") == nil)
    }

    @Test func rejectsOverlongRawInputsBeforeURLFallback() {
        let overlongRaw = String(repeating: "x", count: 4_097)
        let overlongURL = "\(DeepLink.scheme)://profile/" + String(repeating: "q", count: 4_097)

        #expect(NostrProfileReference.memberRef(from: overlongRaw) == nil)
        #expect(NostrProfileReference.memberRef(from: overlongURL) == nil)
        #expect(DeepLink.parse(string: overlongURL) == nil)
    }

    @Test func referenceLimitAllowsRelayHeavyNprofilePayloads() {
        #expect(NostrProfileReference.isWithinReferenceLimit(String(repeating: "q", count: 4_096)))
        #expect(!NostrProfileReference.isWithinReferenceLimit(String(repeating: "q", count: 4_097)))
    }

    @Test func bech32RejectsMixedCaseAndRoundTripsEncodedReferences() throws {
        // BIP-0173 forbids mixed case across HRP and data.
        let mixedHrp = "NPUB1" + String(npub.dropFirst("npub1".count))
        let mixedData = "npub1" + String(npub.dropFirst("npub1".count)).uppercased()
        #expect(NostrProfileReference.pubkeyHex(fromBech32: mixedHrp) == nil)
        #expect(NostrProfileReference.pubkeyHex(fromBech32: mixedData) == nil)
        #expect(NostrProfileReference.memberRef(fromReference: mixedHrp) == nil)
        #expect(NostrProfileReference.memberRef(fromReference: mixedData) == nil)

        // All-uppercase decodes to identical lowercase hex.
        let lowerHex = try #require(NostrProfileReference.pubkeyHex(fromBech32: npub))
        let upperHex = try #require(NostrProfileReference.pubkeyHex(fromBech32: npub.uppercased()))
        #expect(lowerHex == upperHex)
        #expect(lowerHex.count == 64)

        let key = String(repeating: "b0", count: 32)
        let uppercase = try #require(NostrProfileReference.npub(fromAccountIdHex: key)).uppercased()
        let equivalent = uppercase.replacingOccurrences(of: "K", with: "\u{212A}")
        #expect(NostrProfileReference.pubkeyHex(fromBech32: equivalent) == key)

        // Round-trip UTF-8 bech32 encoder -> decoder for both npub and nprofile.
        let encodedNpub = try #require(NostrProfileReference.npub(fromAccountIdHex: nprofileHex))
        #expect(NostrProfileReference.pubkeyHex(fromBech32: encodedNpub) == nprofileHex)

        let encodedNprofile = try #require(NostrProfileReference.nprofile(
            fromAccountIdHex: nprofileHex,
            relayHints: ["wss://relay.eu.whitenoise.chat"]
        ))
        #expect(NostrProfileReference.pubkeyHex(fromBech32: encodedNprofile) == nprofileHex)
    }
}

struct ProfileReferenceResolutionTests {

    @Test func rejectsOverlongProfileReferenceBeforeResolution() {
        let overlongReference = "npub1" + String(repeating: "q", count: 300)

        #expect(ProfileReferenceResolution.referenceForResolution(overlongReference) == nil)
    }

    @Test func trimsProfileReferenceBeforeResolution() {
        let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"

        #expect(ProfileReferenceResolution.referenceForResolution("  \(npub)\n") == npub)
    }

    @Test func resolvesValidatedNpubToHexWithoutAReadyMarmotRuntime() throws {
        let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
        let expected = try #require(NostrProfileReference.pubkeyHex(fromBech32: npub))

        #expect(ProfileReferenceResolution.accountIdHex(npub) == expected)
        #expect(ProfileReferenceResolution.accountIdHex(expected.uppercased()) == expected)
        #expect(ProfileReferenceResolution.accountIdHex("npub1invalid") == nil)
    }

    @Test func searchedPeerShowsStartConversationForAnotherLocalAccountButNotTheActiveAccount() {
        let activeAccount = String(repeating: "11", count: 32)
        let otherLocalAccount = String(repeating: "22", count: 32)

        #expect(ProfilePrimaryActionPresentation.canMessage(
            resolvedAccountIdHex: otherLocalAccount,
            activeAccountIdHex: activeAccount
        ))
        #expect(!ProfilePrimaryActionPresentation.canMessage(
            resolvedAccountIdHex: nil,
            activeAccountIdHex: activeAccount
        ))
        #expect(!ProfilePrimaryActionPresentation.canMessage(
            resolvedAccountIdHex: activeAccount.uppercased(),
            activeAccountIdHex: activeAccount
        ))
        #expect(!ProfilePrimaryActionPresentation.canMessage(
            resolvedAccountIdHex: otherLocalAccount,
            activeAccountIdHex: nil
        ))
    }
}
