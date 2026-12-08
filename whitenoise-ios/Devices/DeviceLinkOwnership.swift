import CallKit
import Foundation
import LocalAuthentication

/// The answer to "Did you start this?", asked before any emoji are shown.
nonisolated enum DeviceLinkOwnershipAnswer: Equatable, Sendable {
    case newDeviceIsWithMe
    case didNotStartThis
    case someoneAskedMe
}

/// Decides when the emoji may appear and when the approval may go ahead.
nonisolated enum DeviceLinkOwnershipPolicy {
    /// How long the "with me" answer stays disabled, so a hurried or coached
    /// approval has to wait while the warning is read.
    static let confirmationDelay: Duration = .seconds(10)

    /// Only the "with me" answer, plus device authentication, reveals the emoji.
    static func revealsCode(answer: DeviceLinkOwnershipAnswer?, authenticated: Bool) -> Bool {
        answer == .newDeviceIsWithMe && authenticated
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
            self.isOnCall = self.observer.calls.contains { !$0.hasEnded }
        }
    }
}
