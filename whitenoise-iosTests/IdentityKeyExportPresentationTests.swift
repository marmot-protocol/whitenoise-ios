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

    @Test func rejectsWhitespaceOnlyPassphrasesAndPreservesSpacesInMultiWordPassphrases() {
        let spaces = String(repeating: " ", count: 16)
        #expect(!IdentityKeyExportPresentation.canExport(passphrase: spaces, confirmation: spaces))
        #expect(IdentityKeyExportPresentation.validationIssue(passphrase: spaces, confirmation: spaces) == .blank)
        #expect(IdentityKeyExportPresentation.strength(of: spaces) == .weak)

        let multiWord = "correct horse battery staple"
        #expect(IdentityKeyExportPresentation.canExport(passphrase: multiWord, confirmation: multiWord))
        #expect(IdentityKeyExportPresentation.validationIssue(passphrase: multiWord, confirmation: multiWord) == nil)
        #expect(IdentityKeyExportPresentation.strength(of: multiWord) == .strong)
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

    @Test func classifiesRepeatedSequentialCommonFairAndStrongPassphrases() {
        #expect(IdentityKeyExportPresentation.strength(of: "aaaaaaaaaaaa") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "abcdefghijkl") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "password1234") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "whitenoise99") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "Aaaaaaaaaaaaaaaaaaa1!") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "PasswordPassword123!") == .weak)
        #expect(IdentityKeyExportPresentation.strength(of: "Abcdefghijklmnop123!") != .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "Tricky-Maple-aaaa-94!") != .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "tricky-maple") == .fair)
        #expect(IdentityKeyExportPresentation.strength(of: "correct horse battery staple") == .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "Tricky-Maple-94!Orbit") == .strong)
        #expect(IdentityKeyExportPresentation.strength(of: "m7#kQ2!vL9@pX4zR") == .strong)
    }
}
