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
        case blank
        case tooShort
        case mismatch

        var message: String {
            switch self {
            case .blank:
                return L10n.string("Enter a passphrase.")
            case .tooShort:
                return L10n.string("Use at least 12 characters.")
            case .mismatch:
                return L10n.string("Passwords don’t match.")
            }
        }
    }

    static func canExport(passphrase: String, confirmation: String) -> Bool {
        !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && passphrase.count >= minimumPassphraseLength
            && passphrase == confirmation
    }

    static func validationIssue(passphrase: String, confirmation: String) -> ValidationIssue? {
        if !passphrase.isEmpty, passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .blank
        }
        if !passphrase.isEmpty, passphrase.count < minimumPassphraseLength {
            return .tooShort
        }
        if !confirmation.isEmpty, passphrase != confirmation {
            return .mismatch
        }
        return nil
    }

    /// Heuristic passphrase strength guidance based on length, character-class
    /// diversity, and simple weakness penalties (repeated runs, sequential
    /// runs, common patterns). Approximate user guidance only, not a guarantee
    /// of cryptographic security.
    static func strength(of passphrase: String) -> PassphraseStrength {
        let count = passphrase.count
        guard count >= minimumPassphraseLength,
              !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .weak }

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
            } else {
                hasSymbol = true
            }
        }
        let classCount = [hasLower, hasUpper, hasDigit, hasSymbol].count(where: { $0 })

        let lowered = passphrase.lowercased()
        let hasRepeated = hasRepeatedRun(passphrase)
        let hasSequential = hasSequentialRun(passphrase)
        let hasCommon = containsCommonPattern(lowered)

        // Low-diversity or common-pattern-dominated strings never qualify above weak.
        if Set(lowered).count <= 4 { return .weak }
        if hasCommon, residualLengthAfterRemovingCommonPatterns(lowered) < 8 {
            return .weak
        }

        var score = classCount + (count >= 20 ? 3 : count >= 16 ? 2 : 1)
        if hasRepeated { score -= 2 }
        if hasSequential { score -= 2 }
        if hasCommon { score -= 2 }

        let rawStrength: PassphraseStrength = if score <= 2 {
            .weak
        } else if score <= 4 {
            .fair
        } else {
            .strong
        }

        // Prevent length/class padding from rating recognized weak patterns as strong.
        if hasRepeated || hasSequential || hasCommon {
            return rawStrength == .strong ? .fair : rawStrength
        }
        return rawStrength
    }

    private static func hasRepeatedRun(_ value: String) -> Bool {
        var previous: Character?
        var run = 0
        for char in value {
            if char == previous {
                run += 1
                if run >= 4 { return true }
            } else {
                previous = char
                run = 1
            }
        }
        return false
    }

    private static func hasSequentialRun(_ value: String) -> Bool {
        let scalars = value.lowercased().unicodeScalars.map(\.value)
        guard scalars.count >= 4 else { return false }
        var asc = 1
        var desc = 1
        for idx in 1..<scalars.count {
            let prev = scalars[idx - 1]
            let curr = scalars[idx]
            let isAlnum = (prev >= 48 && prev <= 57) || (prev >= 97 && prev <= 122)
            let currAlnum = (curr >= 48 && curr <= 57) || (curr >= 97 && curr <= 122)
            if isAlnum && currAlnum && curr == prev &+ 1 {
                asc += 1
                desc = 1
                if asc >= 4 { return true }
            } else if isAlnum && currAlnum && prev == curr &+ 1 {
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
        "password", "passphrase", "123456", "qwerty",
        "letmein", "welcome", "admin", "whitenoise", "nostr",
    ]

    private static func containsCommonPattern(_ lowered: String) -> Bool {
        commonPatterns.contains { lowered.contains($0) }
    }

    private static func residualLengthAfterRemovingCommonPatterns(_ lowered: String) -> Int {
        var remaining = lowered
        for pattern in commonPatterns {
            remaining = remaining.replacingOccurrences(of: pattern, with: "")
        }
        return remaining.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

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
