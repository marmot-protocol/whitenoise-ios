import Foundation
import MarmotKit
import os

nonisolated enum AccountSetupCommand: Sendable {
    case run, cancel, retry(OnboardingStepFfi), skip(OnboardingStepFfi)
    case acknowledge(UInt64, recoveryEpoch: String? = nil), approve(UInt64, recoveryEpoch: String? = nil), cancelRepair
    case useDefaults(OnboardingStepFfi), suggestRelayRepair(OnboardingStepFfi)
    case editRelays(OnboardingStepFfi, reads: [String], writes: [String])
    case discovery([String]), saveProfile(UserProfileMetadataFfi, AccountSetupAvatar?)
}

nonisolated struct AccountSetupSubscription: Sendable {
    let snapshot: OnboardingSnapshotFfi
    let next: @Sendable () async throws -> OnboardingSnapshotFfi?
}

// UniFFI 0.29 cannot cancel the Rust subscription's indefinite next() wait.
// Poll finite local reads until the bindings expose a cancellable subscription.
actor AccountSetupSnapshotPoller {
    private var revision: UInt64
    private var ready: Bool
    private let read: @Sendable () async throws -> OnboardingSnapshotFfi?

    init(snapshot: OnboardingSnapshotFfi, read: @escaping @Sendable () async throws -> OnboardingSnapshotFfi?) {
        revision = snapshot.revision
        ready = snapshot.ready && !snapshot.cancellationPending
        self.read = read
    }

    func next() async throws -> OnboardingSnapshotFfi? {
        while !ready {
            try await Task.sleep(for: .milliseconds(250))
            guard let snapshot = try await read() else { return nil }
            try Task.checkCancellation()
            guard snapshot.revision > revision else { continue }
            revision = snapshot.revision
            ready = snapshot.ready && !snapshot.cancellationPending
            return snapshot
        }
        return nil
    }
}

nonisolated protocol AccountSetupClient: Sendable {
    func subscribe() async throws -> AccountSetupSubscription
    func perform(_ command: AccountSetupCommand) async throws -> OnboardingSnapshotFfi?
}

nonisolated struct MarmotAccountSetupClient: AccountSetupClient {
    let client: MarmotClient
    let accountID: String

    func subscribe() async throws -> AccountSetupSubscription {
        guard let snapshot = try await client.onboardingSnapshot(accountID: accountID) else {
            throw MarmotKitError.OnboardingActionUnavailable
        }
        let poller = AccountSetupSnapshotPoller(snapshot: snapshot) { [client, accountID] in
            try await client.onboardingSnapshot(accountID: accountID)
        }
        return AccountSetupSubscription(snapshot: snapshot, next: { try await poller.next() })
    }

    func perform(_ command: AccountSetupCommand) async throws -> OnboardingSnapshotFfi? {
        let marmot = client.marmot
        switch command {
        case .run: return try await marmot.runOnboarding(accountRef: accountID)
        case .cancel:
            try await marmot.cancelOnboarding(accountRef: accountID)
            return nil
        case .retry(let step): return try await marmot.retryOnboardingStep(accountRef: accountID, step: step)
        case .skip(let step): return try await marmot.continueOnboardingWithout(accountRef: accountID, step: step)
        case .acknowledge(let revision, let epoch):
            return try await client.acknowledgeOnboarding(accountID: accountID, revision: revision, recoveryEpoch: epoch)
        case .approve(let revision, let epoch):
            return try await client.approveOnboarding(accountID: accountID, revision: revision, recoveryEpoch: epoch)
        case .cancelRepair: return try await marmot.cancelOnboardingRepair(accountRef: accountID)
        case .useDefaults(let step):
            return try await AccountSetupPublication.publish(step: step, propose: {
                // MDK merges defaults with the checked record and preserves NIP-65 roles.
                try await marmot.proposeOnboardingRecommendedRelays(accountRef: accountID, step: step)
            }, approve: { revision, epoch in
                try await client.approveOnboarding(accountID: accountID, revision: revision, recoveryEpoch: epoch)
            })
        case .suggestRelayRepair(let step):
            return try await client.proposeOnboardingRelayRepair(accountID: accountID, step: step)
        case .editRelays(let step, let reads, let writes):
            return try await marmot.proposeOnboardingRelays(
                accountRef: accountID, step: step, readRelays: reads, writeRelays: writes
            )
        case .discovery(let relays):
            return try await marmot.setOnboardingDiscoveryRelays(accountRef: accountID, discoveryRelays: relays)
        case .saveProfile(var profile, let avatar):
            if let avatar {
                let uploaded = try await client.uploadProfileImage(
                    accountRef: accountID, data: avatar.data, mediaType: avatar.mediaType, blossomServer: nil
                )
                guard let url = ContentSanitizer.imageURL(uploaded) else {
                    throw ProfileImageUploadError.invalidReturnedURL
                }
                profile.picture = url.absoluteString
            }
            try Task.checkCancellation()
            let draft = profile
            return try await AccountSetupPublication.publish(step: .profile, propose: {
                try await marmot.proposeOnboardingProfile(accountRef: accountID, profile: draft)
            }, approve: { revision, epoch in
                try await client.approveOnboarding(accountID: accountID, revision: revision, recoveryEpoch: epoch)
            })
        }
    }
}

nonisolated enum AccountSetupFailure: Equatable, Sendable {
    case settingsChanged, operation, updatesStopped, loadChecks, closeSignIn, refreshAccounts, discovery
    /// Every relay refused a setup publish (the KeyPackage) for size. Setup keeps
    /// its actions; changing relays is the remedy, and a retry fails the same way.
    case tooLarge

    /// The failure for a setup operation that threw `error`.
    static func operation(_ error: Error) -> AccountSetupFailure {
        guard let error = error as? MarmotKitError else { return .operation }
        switch error {
        case .OnboardingActionUnavailable: return .settingsChanged
        case .EventTooLarge: return .tooLarge
        default: return .operation
        }
    }

    var message: String {
        switch self {
        case .tooLarge: UserFacingError.eventTooLargeMessage(.other)
        case .settingsChanged: L10n.string("Setup changed. Try again to review the latest options.")
        case .operation: L10n.string("Couldn’t finish this step. Try again.")
        case .updatesStopped: L10n.string("Setup updates stopped. Try again to continue.")
        case .loadChecks: L10n.string("Couldn’t load sign-in checks. Please try again.")
        case .closeSignIn: L10n.string("Couldn’t close sign-in. Try again when the current update has finished.")
        case .refreshAccounts: L10n.string("Couldn’t refresh your accounts. Try again.")
        case .discovery: L10n.string("Couldn’t find your settings. Try another relay.")
        }
    }
}

@MainActor @Observable
final class AccountSetupModel {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var snapshot: OnboardingSnapshotFfi
    private(set) var isBusy = false
    private(set) var isConnected = false
    private(set) var hasConnectionFailure = false
    private(set) var cancelled = false
    private(set) var hasShownProfileForm = false
    var failure: AccountSetupFailure?
    var errorMessage: String? { failure?.message }
    @ObservationIgnored private var client: (any AccountSetupClient)?
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var lastAutomaticRevision: UInt64?
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise.ios",
        category: "account-setup"
    )

    init(snapshot: OnboardingSnapshotFfi) { self.snapshot = snapshot }

    var accountID: String { snapshot.accountIdHex }
    var isDurablyReady: Bool { snapshot.ready && !snapshot.cancellationPending }
    var canFinish: Bool {
        !isBusy && !cancelled && isDurablyReady && isConnected && failure == nil
    }
    var offeredActions: Set<OnboardingActionFfi> { Set(snapshot.steps.flatMap(\.actions)) }
    var currentStep: OnboardingStepStateFfi? {
        snapshot.steps.first { $0.status != .passed && $0.status != .skipped }
    }
    var isResumingProfilePublication: Bool {
        guard snapshot.proposal?.step == .profile,
              let actions = snapshot.steps.first(where: { $0.step == .profile })?.actions else { return false }
        return !actions.contains(.approveRepair) && !actions.contains(.cancelRepair)
    }

    var onProductReady: (() -> Void)?
    /// Acknowledges the single-device step automatically: the user links
    /// devices after setup instead. Sign-in turns it on.
    var acknowledgesSingleDevice = false

    func profileFormDidAppear() { hasShownProfileForm = true }

    func apply(_ next: OnboardingSnapshotFfi) {
        guard next.accountIdHex == accountID, next.recoveryEpoch == snapshot.recoveryEpoch,
              next.revision >= snapshot.revision else { return }
        let becameReady = !isDurablyReady && next.ready && !next.cancellationPending
        snapshot = next
        if becameReady { onProductReady?() }
    }

    func connect(_ client: any AccountSetupClient) async {
        suspend()
        let id = session
        await drain()
        guard session == id, !Task.isCancelled else { return }
        self.client = client
        lastAutomaticRevision = nil
        observer = Task { [weak self] in
            do {
                let subscription = try await client.subscribe()
                guard let self, self.session == id, !Task.isCancelled else { return }
                self.apply(subscription.snapshot)
                self.isConnected = true
                self.failure = nil
                self.send(self.snapshot.cancellationPending ? .cancel : .run)
                while let update = try await subscription.next() {
                    guard self.session == id, !Task.isCancelled else { return }
                    self.apply(update)
                    self.advanceOptionalSteps()
                }
                guard self.session == id, !Task.isCancelled, !self.cancelled,
                      !self.snapshot.ready || self.snapshot.cancellationPending else { return }
                self.isConnected = false
                self.hasConnectionFailure = true
                self.failure = .updatesStopped
            } catch {
                guard let self, self.session == id, !Task.isCancelled else { return }
                self.isConnected = false
                self.hasConnectionFailure = true
                self.failure = .loadChecks
            }
        }
    }

    @discardableResult
    func send(_ command: AccountSetupCommand) -> Task<Void, Never>? {
        guard !isBusy, let client, isConnected else { return nil }
        let id = session
        isBusy = true
        failure = nil
        operation = Task { [weak self] in
            do {
                let result = try await client.perform(command)
                guard let self, self.session == id, !Task.isCancelled else { return }
                if let result { self.apply(result) } else { self.cancelled = true }
            } catch {
                guard let self, self.session == id, !Task.isCancelled else { return }
                Self.log.error("Setup \(AccountSetupLogLabel.caseName(command), privacy: .public) failed: \(AccountSetupLogLabel.caseName(error), privacy: .public)")
                self.failure = AccountSetupFailure.operation(error)
            }
            guard let self, self.session == id else { return }
            self.isBusy = false
            self.operation = nil
            self.advanceOptionalSteps()
        }
        return operation
    }

    func saveProfile(_ profile: UserProfileMetadataFfi, avatar: AccountSetupAvatar?) async -> Bool {
        let id = session
        guard let task = send(isResumingProfilePublication ? .retry(.profile) : .saveProfile(profile, avatar)) else { return false }
        await task.value
        return session == id && failure == nil && snapshot.steps.first { $0.step == .profile }?.status == .passed
    }

    private func advanceOptionalSteps() {
        guard !isBusy, isConnected, failure == nil,
              let command = AccountSetupPolicy.automaticAction(
                  snapshot, acknowledgesSingleDevice: acknowledgesSingleDevice
              ) else { return }
        guard lastAutomaticRevision != snapshot.revision else {
            failure = .operation
            return
        }
        lastAutomaticRevision = snapshot.revision
        send(command)
    }

    func suspend() {
        session = UUID()
        isConnected = false
        hasConnectionFailure = false
        isBusy = false
        client = nil
        observer?.cancel()
        operation?.cancel()
    }

    func drain() async {
        let id = session
        let previousObserver = observer
        let previousOperation = operation
        await previousObserver?.value
        await previousOperation?.value
        guard session == id else { return }
        observer = nil
        operation = nil
    }
}

nonisolated enum AccountSetupInput {
    static func relays(_ text: String) -> [String]? {
        guard text.utf8.count <= 16_384 else { return nil }
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count <= 16, !tokens.isEmpty else { return nil }
        var result: [String] = []
        for token in tokens {
            guard let relay = RelayURL.normalized(token) else { return nil }
            if !result.contains(relay) { result.append(relay) }
        }
        return result
    }

    // MDK caps an explicit selection at 16 unique addresses across both roles.
    static func exceedsSelectionLimit(reads: [String], writes: [String]) -> Bool {
        Set(reads + writes).count > 16
    }

    static func proposalRelays(_ relays: [String]) -> [String]? {
        guard relays.count <= 16 else { return nil }
        var result: [String] = []
        for raw in relays {
            guard !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .format
                || $0.properties.generalCategory == .control }),
                  let normalized = RelayURL.normalized(raw) else { return nil }
            if !result.contains(normalized) { result.append(normalized) }
        }
        return result
    }

}

nonisolated enum AccountSetupOptions {
    /// MDK adds its built-in public indexers to these discovery relays, so
    /// identities never published to our messaging relays are still found.
    static func importOptions(runtimeRelays: [String]) -> OnboardingOptionsFfi {
        OnboardingOptionsFfi(
            defaultRelays: AppContainerConfig.accountRelays(runtimeRelays: runtimeRelays),
            discoveryRelays: runtimeRelays,
            inboxRelays: runtimeRelays
        )
    }
}

nonisolated struct AccountSetupAvatar: Sendable {
    let data: Data
    let mediaType: String
}

nonisolated enum AccountSetupPublication {
    static func publish(
        step: OnboardingStepFfi,
        propose: () async throws -> OnboardingSnapshotFfi,
        approve: (UInt64, String?) async throws -> OnboardingSnapshotFfi
    ) async throws -> OnboardingSnapshotFfi {
        let proposed = try await propose()
        try Task.checkCancellation()
        guard let proposal = proposed.proposal, proposal.step == step,
              proposal.revision == proposed.revision,
              proposed.steps.first(where: { $0.step == step })?.actions.contains(.approveRepair) == true
        else { throw MarmotKitError.OnboardingActionUnavailable }
        // Built on an inconclusive check: the user reviews it and confirms the risk first.
        if proposal.inconclusive { return proposed }
        return try await approve(proposed.revision, proposed.recoveryEpoch)
    }
}

nonisolated enum AccountSetupPolicy {
    /// With `acknowledgesSingleDevice` (sign-in turns it on), the user links
    /// devices after setup, so the "Chats on this device" step is
    /// acknowledged without a screen. MDK still requires that acknowledgement,
    /// bound to the snapshot's revision, before it publishes the KeyPackage.
    static func automaticAction(
        _ snapshot: OnboardingSnapshotFfi,
        acknowledgesSingleDevice: Bool = false
    ) -> AccountSetupCommand? {
        guard !snapshot.cancellationPending else { return nil }
        if let proposal = snapshot.proposal {
            guard proposal.step == .follows,
                  snapshot.steps.first(where: { $0.step == .follows })?.actions.contains(.cancelRepair) == true
            else { return nil }
            return .cancelRepair
        }
        guard let step = snapshot.steps.first(where: { $0.status != .passed && $0.status != .skipped }) else {
            return nil
        }
        if step.step == .follows, step.actions.contains(.continueWithout) { return .skip(.follows) }
        if acknowledgesSingleDevice, step.step == .singleDevice, step.actions.contains(.continueAnyway) {
            return .acknowledge(snapshot.revision, recoveryEpoch: snapshot.recoveryEpoch)
        }
        return nil
    }
}

nonisolated enum AccountSetupLogLabel {
    static func caseName(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .enum, let label = mirror.children.first?.label { return label }
        if mirror.displayStyle == .enum, !(value is CustomStringConvertible) { return String(describing: value) }
        return String(describing: type(of: value))
    }
}
