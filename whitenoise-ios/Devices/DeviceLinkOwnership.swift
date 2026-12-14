import CallKit
import Foundation
import LocalAuthentication

/// The answer to "Did you start this?", asked before any emoji are shown.
nonisolated enum DeviceLinkOwnershipAnswer: Equatable, Sendable {
    case newDeviceIsWithMe
    case didNotStartThis
    case someoneAskedMe
}

/// Why the user refused a device-link request at the ownership prompt.
nonisolated enum DeviceLinkRefusalReason: Equatable, Sendable {
    case didNotStartThis
    case someoneAskedMe

    /// Both refusal choices mean the user did not initiate the sign-in on a
    /// device they own, so MDK should reject the sign-in slot and raise the
    /// compromise warning when the prompt carries a verified slot.
    var rejectsSignIn: Bool {
        switch self {
        case .didNotStartThis, .someoneAskedMe:
            true
        }
    }
}

/// Decides when the emoji may appear and when the approval may go ahead.
nonisolated enum DeviceLinkOwnershipPolicy {
    /// Wait before "The New Device Is With Me" enables when no phone call is active.
    static let defaultConfirmationDelay: Duration = .seconds(3)

    /// Longer wait when a phone call is active, since scammers often call while
    /// coaching someone through approving a device link.
    static let onCallConfirmationDelay: Duration = .seconds(10)

    /// How long the "with me" answer stays disabled, so a hurried or coached
    /// approval has to wait while the warning is read.
    static func confirmationDelay(isOnCall: Bool) -> Duration {
        isOnCall ? onCallConfirmationDelay : defaultConfirmationDelay
    }

    /// Only the "with me" answer, plus device authentication, reveals the emoji.
    static func revealsCode(answer: DeviceLinkOwnershipAnswer?, authenticated: Bool) -> Bool {
        answer == .newDeviceIsWithMe && authenticated
    }
}

/// Binds approval-sheet ownership/authentication state and in-flight tasks
/// to one prompt, account, and runtime generation.
nonisolated struct DeviceLinkApprovalScope: Hashable, Sendable {
    let promptID: String
    let accountRef: String?
    let runtimeGeneration: Int
}

/// Scopes the ownership confirmation cooldown to one approval session and
/// active-call state, so a call starting mid-prompt immediately re-locks
/// confirmation and enforces the longer on-call cooldown.
nonisolated struct DeviceLinkConfirmationKey: Hashable, Sendable {
    let scope: DeviceLinkApprovalScope
    let isOnCall: Bool
}

/// Scopes a revealed emoji code to the approval session that displayed it,
/// so a new prompt, profile, runtime, or code restarts the 1-second link delay.
nonisolated struct DeviceLinkApprovalCodeKey: Hashable, Sendable {
    let scope: DeviceLinkApprovalScope
    let codeKey: String
}

/// Tracks the ownership-check, device-owner unlock, and delay gates for one
/// approval scope. Any change in prompt, account, or runtime immediately
/// invalidates prior answers, authentication, and delay completions.
nonisolated struct DeviceLinkApprovalGateState: Equatable, Sendable {
    private(set) var scope: DeviceLinkApprovalScope?
    private(set) var ownershipAnswer: DeviceLinkOwnershipAnswer?
    private(set) var authenticated = false
    private(set) var confirmationUnlockedKey: DeviceLinkConfirmationKey?
    private(set) var linkReadyKey: DeviceLinkApprovalCodeKey?

    func ownershipAnswer(for currentScope: DeviceLinkApprovalScope) -> DeviceLinkOwnershipAnswer? {
        scope == currentScope ? ownershipAnswer : nil
    }

    func isAuthenticated(for currentScope: DeviceLinkApprovalScope) -> Bool {
        scope == currentScope && authenticated
    }

    func revealsCode(for currentScope: DeviceLinkApprovalScope) -> Bool {
        DeviceLinkOwnershipPolicy.revealsCode(
            answer: ownershipAnswer(for: currentScope),
            authenticated: isAuthenticated(for: currentScope)
        )
    }

    func isConfirmationUnlocked(for key: DeviceLinkConfirmationKey) -> Bool {
        confirmationUnlockedKey == key
    }

    func isLinkReady(for key: DeviceLinkApprovalCodeKey) -> Bool {
        linkReadyKey == key
    }

    mutating func reset(to nextScope: DeviceLinkApprovalScope) {
        guard scope != nextScope else { return }
        scope = nextScope
        ownershipAnswer = nil
        authenticated = false
        confirmationUnlockedKey = nil
        linkReadyKey = nil
    }

    mutating func clearConfirmationUnlock() {
        confirmationUnlockedKey = nil
    }

    /// Clears any prior confirmation unlock when call state changes mid-prompt,
    /// so a call starting during or after the 3-second countdown immediately
    /// re-locks confirmation for the 10-second on-call cooldown.
    mutating func handleCallStateChange(isOnCall: Bool, for currentScope: DeviceLinkApprovalScope) {
        if scope != currentScope {
            reset(to: currentScope)
            return
        }
        if confirmationUnlockedKey?.isOnCall != isOnCall {
            confirmationUnlockedKey = nil
        }
    }

    mutating func unlockConfirmation(
        capturedKey: DeviceLinkConfirmationKey,
        currentKey: DeviceLinkConfirmationKey
    ) {
        guard capturedKey == currentKey else { return }
        if scope != currentKey.scope {
            reset(to: currentKey.scope)
        }
        confirmationUnlockedKey = currentKey
    }

    mutating func setOwnershipAnswer(
        _ answer: DeviceLinkOwnershipAnswer,
        for currentScope: DeviceLinkApprovalScope
    ) {
        if scope != currentScope {
            reset(to: currentScope)
        }
        ownershipAnswer = answer
        if answer != .newDeviceIsWithMe {
            authenticated = false
            linkReadyKey = nil
        }
    }

    /// Applies an authentication outcome only if the approval scope still
    /// matches and the user is still confirming ownership in that scope.
    /// Returns `true` when device owner authentication is unavailable and an
    /// error message should be shown.
    @discardableResult
    mutating func applyAuthenticationResult(
        _ result: DeviceOwnerAuthenticationResult,
        capturedScope: DeviceLinkApprovalScope,
        currentScope: DeviceLinkApprovalScope
    ) -> Bool {
        guard capturedScope == currentScope,
              scope == currentScope,
              ownershipAnswer == .newDeviceIsWithMe else {
            return false
        }
        switch result {
        case .succeeded:
            authenticated = true
            return false
        case .failed:
            return false
        case .unavailable:
            return true
        }
    }

    mutating func clearLinkReady() {
        linkReadyKey = nil
    }

    mutating func markLinkReady(
        capturedKey: DeviceLinkApprovalCodeKey,
        currentKey: DeviceLinkApprovalCodeKey
    ) {
        guard capturedKey == currentKey,
              revealsCode(for: currentKey.scope) else {
            return
        }
        linkReadyKey = currentKey
    }
}

nonisolated enum DeviceOwnerAuthenticationResult: Equatable, Sendable {
    case succeeded
    case failed
    /// No passcode, Face ID or Touch ID is set up, so the link cannot be approved.
    case unavailable
}

nonisolated enum DeviceOwnerAuthentication {
    static func authenticate(reason: String) async -> DeviceOwnerAuthenticationResult {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return .unavailable }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .succeeded : .failed
        } catch {
            return .failed
        }
    }
}

/// Reports whether a phone call is in progress, since scammers often call
/// while they ask the user to approve a link.
@MainActor
@Observable
final class DeviceLinkCallMonitor: NSObject, CXCallObserverDelegate {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var isOnCall: Bool
    private let observer = CXCallObserver()

    override init() {
        isOnCall = observer.calls.contains { !$0.hasEnded }
        super.init()
        observer.setDelegate(self, queue: nil)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        Task { @MainActor in
            let active = self.observer.calls.contains { !$0.hasEnded }
            if self.isOnCall != active {
                self.isOnCall = active
            }
        }
    }
}
