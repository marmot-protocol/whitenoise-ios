import Foundation
import Testing
@testable import whitenoise_ios
import MarmotKit

struct IdentityKeyExportPresentationTests {
    @Test func mapsEmptyPassphraseError() {
        let message = IdentityKeyExportPresentation.errorMessage(
            for: MarmotKitError.EmptyPassphrase
        )
        #expect(message == L10n.string("Enter a passphrase."))
    }

    @Test func mapsSecretNotFoundError() {
        let message = IdentityKeyExportPresentation.errorMessage(
            for: MarmotKitError.SecretNotFound(details: "missing")
        )
        #expect(message == L10n.string("This account cannot export a private key."))
    }

    @Test func mapsEncryptionFailedError() {
        let message = IdentityKeyExportPresentation.errorMessage(
            for: MarmotKitError.EncryptionFailed(details: "bad params")
        )
        #expect(message == L10n.formatted("Encrypted export failed: %@", "Bad params"))
    }

    @Test func rejectsPassphrasesShorterThanTwelveCharacters() {
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: "", confirmation: ""))
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: "short", confirmation: "short"))
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: "12345678901", confirmation: "12345678901"))
        #expect(
            IdentityKeyExportPresentation.validationIssue(passphrase: "12345678901", confirmation: "12345678901")
                == .tooShort
        )
        #expect(IdentityKeyExportPresentation.strength(of: "12345678901") == .weak)
    }

    @Test func countsUnicodeGraphemeClustersAndMatchesExactInput() {
        // Eleven emoji + one accented decomposed character = 12 user-perceived characters.
        let unicode = String(repeating: "🔑", count: 11) + "e\u{0301}"
        let shortUnicode = String(repeating: "🔑", count: 11)
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: shortUnicode, confirmation: shortUnicode))
        #expect(IdentityKeyExportPresentation.canExport(passphrase: unicode, confirmation: unicode))
        #expect(IdentityKeyExportPresentation.validationIssue(passphrase: unicode, confirmation: unicode) == nil)
    }

    @Test func rejectsMismatchedConfirmationAndAcceptsMatchingTwelveCharPassphrase() {
        let valid = "CorrectHorse!"
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: valid, confirmation: ""))
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: valid, confirmation: "Different1234"))
        #expect(
            IdentityKeyExportPresentation.validationIssue(passphrase: valid, confirmation: "Different1234")
                == .mismatch
        )
        #expect(IdentityKeyExportPresentation.canExport(passphrase: valid, confirmation: valid))
        #expect(IdentityKeyExportPresentation.validationIssue(passphrase: valid, confirmation: valid) == nil)
    }

    @Test func matchesAndroidPassphraseStrengthScoring() {
        #expect(IdentityKeyExportPresentation.strength(of: "aaaaaaaaaaaa") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "abcdefghijkl") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: String(repeating: " ", count: 12)) == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "Correcthorse7") == .fair)
        #expect(IdentityKeyExportPresentation.strength(of: "correct horse battery staple") == .fair)
        #expect(IdentityKeyExportPresentation.strength(of: "Password1234!!!!") != .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "Aaaaaaaaaaaaaaaaaaa1!") == .fair)
        #expect(IdentityKeyExportPresentation.strength(of: "PasswordPassword123!") == .fair)
        #expect(IdentityKeyExportPresentation.strength(of: "correct Horse 7!") == .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "Tricky-Maple-94!Orbit") == .strong)
        // Caseless Unicode letters (e.g. Kana/CJK) are not counted as symbols, matching Android's !isLetterOrDigit().
        #expect(IdentityKeyExportPresentation.strength(of: "あいうえおかきくけこさしすせそた") == .weak)
    }
}
