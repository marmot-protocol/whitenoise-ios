import Foundation
import MarmotKit

nonisolated enum IdentityKeyExportPresentation {
    static let minimumPassphraseLength = 12

    enum PassphraseStrength: Int, Equatable, Sendable {
        case weak = 1
        case fair = 2
        case strong = 3

        var label: String {
            switch self {
            case .weak: L10n.string("Weak")
            case .fair: L10n.string("Fair")
            case .strong: L10n.string("Strong")
            }
        }
    }

    enum ValidationIssue: Equatable, Sendable {
        case tooShort
        case mismatch

        var message: String {
            switch self {
            case .tooShort:
                return L10n.string("Use at least 12 characters.")
            case .mismatch:
                return L10n.string("Passwords don’t match.")
            }
        }
    }

    static func canExport(passphrase: String, confirmation: String) -> Bool {
        !passphrase.isEmpty
            && passphrase == confirmation
            && validationIssue(passphrase: passphrase, confirmation: confirmation) == nil
    }

    static func validationIssue(passphrase: String, confirmation: String) -> ValidationIssue? {
        if !passphrase.isEmpty, passphrase.count < minimumPassphraseLength {
            return .tooShort
        }
        if !confirmation.isEmpty, passphrase != confirmation {
            return .mismatch
        }
        return nil
    }

    /// Heuristic passphrase strength guidance matching Android's
    /// `EncryptedBackupFormatter`. Approximate user guidance only, not a
    /// guarantee of cryptographic security.
    static func strength(of passphrase: String) -> PassphraseStrength {
        let count = passphrase.count
        guard count >= minimumPassphraseLength else { return .weak }

        var hasLower = false
        var hasUpper = false
        var hasDigit = false
        var hasSymbol = false
        for scalar in passphrase.unicodeScalars {
            if CharacterSet.lowercaseLetters.contains(scalar) {
                hasLower = true
            } else if CharacterSet.uppercaseLetters.contains(scalar) {
                hasUpper = true
            } else if CharacterSet.decimalDigits.contains(scalar) {
                hasDigit = true
            } else if !CharacterSet.alphanumerics.contains(scalar) {
                hasSymbol = true
            }
        }
        let classCount = [hasLower, hasUpper, hasDigit, hasSymbol].count(where: { $0 })
        let uniqueCount = Set(passphrase).count

        let lowered = passphrase.lowercased()
        let weaknessCount = [
            hasRepeatedRun(passphrase),
            hasSequentialRun(passphrase),
            commonPatterns.contains { lowered.contains($0) },
        ].count(where: { $0 })

        let score = classCount + (count >= 16 ? 1 : 0) + (uniqueCount >= 10 ? 1 : 0) - weaknessCount
        if score >= 5, weaknessCount == 0 {
            return .strong
        }
        if score >= 3 {
            return .fair
        }
        return .weak
    }

    private static func hasRepeatedRun(_ value: String) -> Bool {
        var previous: Character?
        var run = 0
        for char in value {
            if char == previous {
                run += 1
                if run >= 3 { return true }
            } else {
                previous = char
                run = 1
            }
        }
        return false
    }

    private static func hasSequentialRun(_ value: String) -> Bool {
        let scalars = value.unicodeScalars.map(\.value)
        guard scalars.count >= 4 else { return false }
        var asc = 1
        var desc = 1
        for idx in 1..<scalars.count {
            let prev = scalars[idx - 1]
            let curr = scalars[idx]
            if curr == prev &+ 1 {
                asc += 1
                desc = 1
                if asc >= 4 { return true }
            } else if prev == curr &+ 1 {
                desc += 1
                asc = 1
                if desc >= 4 { return true }
            } else {
                asc = 1
                desc = 1
            }
        }
        return false
    }

    private static let commonPatterns = [
        "password", "passwd", "qwerty", "azerty", "letmein",
        "welcome", "admin", "iloveyou", "monkey", "dragon",
    ]

    static func errorMessage(for error: Error) -> String {
        guard let error = error as? MarmotKitError else {
            return UserFacingError.message(for: error)
        }
        switch error {
        case .EmptyPassphrase:
            return L10n.string("Enter a passphrase.")
        case .SecretNotFound:
            return L10n.string("This account cannot export a private key.")
        case .KeystoreUnavailable:
            return L10n.string("The account keystore is unavailable right now.")
        case .EncryptionFailed:
            return L10n.formatted("Encrypted export failed: %@", UserFacingError.message(for: error))
        default:
            return UserFacingError.message(for: error)
        }
    }
}
