import Foundation

/// Authoritative identity registry for official White Noise Nostr accounts.
///
/// Trust is anchored strictly to canonical 32-byte Nostr public keys — never
/// profile names, display names, avatars, local nicknames, or NIP-05 metadata.
nonisolated enum OfficialAccount: Equatable, Hashable, Sendable {
    case whiteNoise
    case whiteNoiseSupport

    /// Canonical public key for the White Noise account (pinned by whitenoise-web).
    static let whiteNoiseHex = "75d737c3472471029c44876b330d2284288a42779b591a2ed4daa1c6c07efaf7"
    static let whiteNoiseNpub = "npub1whtn0s68y3cs98zysa4nxrfzss5g5snhndv35tk5m2sudsr7ltms48r3ec"

    /// Canonical public key for the White Noise Support account.
    static let whiteNoiseSupportHex = "1136006d965b8ffb0e8d0e842750d68a6cd06093957f14bcefb47bb228f0cc35"
    static let whiteNoiseSupportNpub = "npub1zymqqmvktw8lkr5dp6zzw5xk3fkdqcynj4l3f080k3amy28ses6setzznv"

    private static let accountsByCanonicalHex: [String: OfficialAccount] = [
        whiteNoiseHex: .whiteNoise,
        whiteNoiseSupportHex: .whiteNoiseSupport,
    ]

    /// Resolves an official account strictly from a canonical 64-character hex
    /// public key or checksum-validated Bech32 `npub` / `nprofile` / `nostr:` /
    /// profile deep-link reference.
    static func match(_ publicKeyOrReference: String?) -> OfficialAccount? {
        guard let hex = canonicalPublicKeyHex(publicKeyOrReference) else { return nil }
        return accountsByCanonicalHex[hex]
    }

    static func isOfficial(_ publicKeyOrReference: String?) -> Bool {
        match(publicKeyOrReference) != nil
    }

    /// Direct-conversation badge check: returns `true` only for a direct message
    /// (never a named or multi-member group) whose peer matches an official key.
    static func isOfficialDirectChat(
        isDirectMessage: Bool?,
        peerPublicKeyOrReference: String?
    ) -> Bool {
        guard isDirectMessage == true else { return false }
        return isOfficial(peerPublicKeyOrReference)
    }

    /// Delegates parsing, normalization, and the 4096-byte reference limit to
    /// `ProfileReferenceResolution.accountIdHex`.
    static func canonicalPublicKeyHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return ProfileReferenceResolution.accountIdHex(raw)?.lowercased()
    }
}
