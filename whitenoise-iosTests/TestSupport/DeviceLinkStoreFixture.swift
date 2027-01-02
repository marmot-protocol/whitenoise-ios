import Foundation
import MarmotKit
@testable import whitenoise_ios

func deviceLinkSnapshot(
    prompts: [DeviceLinkPromptFfi] = [],
    newDevice: NewDeviceLinkStateFfi? = nil,
    chatProgress: [LinkChatProgressFfi] = []
) -> DeviceLinkSnapshotFfi {
    DeviceLinkSnapshotFfi(
        newDevice: newDevice,
        prompts: prompts,
        moves: [],
        deviceGroupStalled: false,
        chatProgress: chatProgress
    )
}

/// Only the MDK boundary is replaced. The real store still captures the runtime,
/// acquires mutation leases, rejects stale reads and owns all presentation state.
@MainActor
final class DeviceLinkStoreFixture {
    let primary = accountSummary("primary", byte: "a1")
    let secondary = accountSummary("secondary", byte: "a2")
    let appState: AppState
    var snapshots: [String: DeviceLinkSnapshotFfi] = [:]
    var roster: [LinkedDeviceFfi] = []
    var closed: [ChatClosedToLinkedDevicesFfi] = []
    var leftover: UInt32 = 0
    var fresh = false
    var signIns: [UnrecognizedSignInFfi] = []
    var signInsByAccount: [String: [UnrecognizedSignInFfi]] = [:]
    var warnings: [CompromiseWarningItemFfi] = []
    var warningsByAccount: [String: [CompromiseWarningItemFfi]] = [:]
    var overdue = false
    var imports: [ChatHistoryImportFfi] = []
    private let isolatedSuiteName: String
    let isolatedDefaults: UserDefaults

    nonisolated deinit {
        UserDefaults(suiteName: isolatedSuiteName)?.removePersistentDomain(forName: isolatedSuiteName)
    }
    var snapshotRead: ((String) async throws -> DeviceLinkSnapshotFfi)?
    var rosterRead: (() async throws -> [LinkedDeviceFfi])?
    var signInsRead: (() async throws -> [UnrecognizedSignInFfi])?
    var signInsReadByAccount: ((String) async throws -> [UnrecognizedSignInFfi])?
    var compromiseReadByAccount: ((String) async throws -> [CompromiseWarningItemFfi])?
    var start: ((Marmot, String) async throws -> DeviceLinkSnapshotFfi)?
    var cancelLink: ((Marmot, String) async throws -> DeviceLinkSnapshotFfi)?
    var reportMismatch: ((Marmot, String) async throws -> DeviceLinkSnapshotFfi)?
    var rotate: ((Marmot, String) async throws -> Void)?
    var approval: ((String, String, String, Bool, Bool) async throws -> DeviceLinkSnapshotFfi)?
    var decline: ((String, String) async throws -> DeviceLinkSnapshotFfi)?
    var reportPromptMismatch: ((String, String) async throws -> DeviceLinkSnapshotFfi)?
    var answerSignIn: ((String, String, SignInResponseFfi) async throws -> Void)?
    var dismissCompromise: ((String) async throws -> Void)?
    var rename: ((String, String, String) async throws -> Void)?
    var switchAccount: ((AppState, String) async -> Void)?

    init(client: MarmotClient, state: AppState? = nil) {
        isolatedSuiteName = "DeviceLinkStoreFixture.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: isolatedSuiteName) else {
            preconditionFailure("Cannot open test defaults suite \(isolatedSuiteName)")
        }
        isolatedDefaults = defaults
        appState = state ?? AppState.test(client: client)
        appState.setPhase(.ready)
        appState.setAppSceneActive(true)
        appState.accountStore.accounts = [primary, secondary]
        appState.activeAccountRef = primary.label
    }

    func makeStore(defaults: UserDefaults? = nil) -> DeviceLinkStore {
        let storeDefaults = defaults ?? isolatedDefaults
        var calls = DeviceLinkCalls()
        calls.linkedDevices = { _, _ in
            if let read = self.rosterRead { return try await read() }
            return self.roster
        }
        calls.chatsClosed = { _, _ in self.closed }
        calls.leftoverChats = { _, _ in self.leftover }
        calls.startedFresh = { _, _ in self.fresh }
        calls.signIns = { _, account in
            if let read = self.signInsReadByAccount { return try await read(account) }
            if let read = self.signInsRead { return try await read() }
            if let scoped = self.signInsByAccount[account] { return scoped }
            return account == self.appState.activeAccountRef ? self.signIns : []
        }
        calls.compromiseWarning = { _, account in
            if let read = self.compromiseReadByAccount { return try await read(account) }
            if let scoped = self.warningsByAccount[account] { return scoped }
            return account == self.appState.activeAccountRef ? self.warnings : []
        }
        calls.keyPackageOverdue = { _, _ in self.overdue }
        calls.historyImports = { _, _ in self.imports }
        calls.startLink = { marmot, account in
            if let start = self.start { return try await start(marmot, account) }
            preconditionFailure("Unexpected startDeviceLink")
        }
        calls.cancelLink = { marmot, account in
            if let cancelLink = self.cancelLink { return try await cancelLink(marmot, account) }
            preconditionFailure("Unexpected cancelDeviceLink")
        }
        calls.reportMismatch = { marmot, account in
            if let reportMismatch = self.reportMismatch { return try await reportMismatch(marmot, account) }
            preconditionFailure("Unexpected reportDeviceLinkMismatch")
        }
        calls.rotateKeyPackage = { marmot, account in
            guard let rotate = self.rotate else { preconditionFailure("Unexpected rotateKeyPackage") }
            try await rotate(marmot, account)
        }
        calls.link = { _, account, prompt, label, chats, history in
            guard let approval = self.approval else { preconditionFailure("Unexpected linkDevice") }
            return try await approval(account, prompt, label, chats, history)
        }
        calls.decline = { _, account, prompt in
            guard let decline = self.decline else { preconditionFailure("Unexpected declineDeviceLink") }
            return try await decline(account, prompt)
        }
        calls.reportPromptMismatch = { _, account, prompt in
            guard let reportPromptMismatch = self.reportPromptMismatch else {
                preconditionFailure("Unexpected reportDeviceLinkPromptMismatch")
            }
            return try await reportPromptMismatch(account, prompt)
        }
        calls.answerSignIn = { _, account, slot, response in
            guard let answerSignIn = self.answerSignIn else { preconditionFailure("Unexpected answerSignIn") }
            try await answerSignIn(account, slot, response)
        }
        calls.dismissCompromiseWarning = { _, account in
            if let dismissCompromise = self.dismissCompromise {
                try await dismissCompromise(account)
            }
        }
        calls.rename = { _, account, slot, label in
            guard let rename = self.rename else { preconditionFailure("Unexpected renameLinkedDevice") }
            try await rename(account, slot, label)
        }
        calls.activateAccount = { state, account in
            if let switchAccount = self.switchAccount { await switchAccount(state, account) }
            else { state.activeAccountRef = account }
        }
        return DeviceLinkStore(calls: calls, defaults: storeDefaults) { _, account in
            try await self.readSnapshot(account)
        }
    }

    private func readSnapshot(_ account: String) async throws -> DeviceLinkSnapshotFfi {
        if let read = snapshotRead { return try await read(account) }
        return snapshots[account] ?? deviceLinkSnapshot()
    }
}
