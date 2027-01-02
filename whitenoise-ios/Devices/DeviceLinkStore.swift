import Foundation
import MarmotKit

/// The active account's linked devices, link requests, sign-ins and compromise
/// warning, mirrored from MDK for presentation. MDK owns every decision; this
/// re-reads on MDK's events and routes the user's choices back.
@MainActor @Observable
final class DeviceLinkStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    enum Sheet: Identifiable, Hashable {
        /// Approve a request from a new device, on a device already signed in.
        case approve(promptID: String)
        /// Ask a device already signed in to link this one.
        case linkThisDevice
        /// On a device already signed in: how to add a new one, waiting for its request.
        case addDevice

        var id: String {
            switch self {
            case .approve(let promptID): "approve:\(promptID)"
            case .linkThisDevice: "linkThisDevice"
            case .addDevice: "addDevice"
            }
        }
    }

    struct UnlinkedNotice: Identifiable, Equatable {
        let id = UUID()
        let accountIdHex: String
    }

    struct CompromiseWarningModal: Identifiable, Equatable {
        let accountIdHex: String
        let runtimeGeneration: Int
        let items: [CompromiseWarningItemFfi]
        let itemKeys: [String]

        var id: String { "\(accountIdHex):\(runtimeGeneration):\(itemKeys.joined(separator: "|"))" }
    }

    private struct SecurityNotificationKey: Hashable {
        let accountIdHex: String
        let kind: DeviceSecurityNotificationKind
    }

    private struct Scope: Equatable {
        let accountRef: String
        let accountIdHex: String
        let runtimeGeneration: Int
    }

    private enum Part: CaseIterable {
        case snapshot, devices, signIns, compromise, keyPackage, historyImports
    }

    private(set) var isAvailable = false
    private(set) var snapshot: DeviceLinkSnapshotFfi?
    private(set) var devices: [LinkedDeviceFfi] = []
    private(set) var devicesLoadError: String?
    private(set) var closedLinkedDeviceChats: [ChatClosedToLinkedDevicesFfi] = []
    var chatsClosedToLinkedDevices: UInt32 { UInt32(clamping: closedLinkedDeviceChats.count) }
    private(set) var leftoverChats: UInt32 = 0
    private(set) var signIns: [UnrecognizedSignInFfi] = []
    private(set) var signInsLoadError: String?
    private(set) var compromiseWarning: [CompromiseWarningItemFfi] = []
    private(set) var startedFresh = false
    private(set) var keyPackageRefreshOverdue = false
    /// Incremented whenever MDK reports a linked-device or key-package change
    /// that can alter `deviceSecurityStatus` for the active account.
    private(set) var deviceSecurityRefreshToken = 0

    func notifyDeviceSecurityMayHaveChanged() {
        deviceSecurityRefreshToken &+= 1
    }
    /// Chats whose history from another device is arriving or arrived, by group id.
    private(set) var historyImports: [String: ChatHistoryImportStateFfi] = [:]
    typealias DeviceLinkSnapshotReader = @Sendable (
        _ client: MarmotClient,
        _ accountRef: String
    ) async throws -> DeviceLinkSnapshotFfi

    /// Requests waiting for this device's other signed-in profiles, by account id.
    private(set) var otherProfilePrompts: [String: [DeviceLinkPromptFfi]] = [:]
    private var dismissedOtherProfilePromptIDs: Set<String> = []
    /// A request to present once its profile becomes active.
    @ObservationIgnored private var promptAfterSwitch: OtherProfileLinkRequest?

    /// The device sheet MainView presents.
    private(set) var sheet: Sheet?
    /// Shown above the sheet on MainView after the user refuses an approval prompt,
    /// so tearing down the approval sheet when MDK drops the prompt never swallows it.
    private(set) var showsLinkStoppedAlert = false
    private var pendingLinkStoppedAlert = false
    private var refusingPromptIDs: Set<String> = []
    /// Prompts confirmed stopped without an immediate replacement snapshot
    /// (e.g., `answerSignIn(.reject)` cleared the prompt so `decline` returned
    /// `unknown_prompt`); reconciled once a current snapshot stops listing them.
    private var stoppedPromptIDs: Set<String> = []
    private(set) var unlinkedNotice: UnlinkedNotice?
    /// Further unlinked profiles, raised one at a time after the visible notice.
    @ObservationIgnored private var queuedUnlinkedAccountIDs: [String] = []
    /// Unlinked profiles already raised in this launch.
    @ObservationIgnored private var remindedUnlinkedAccountIDs: Set<String> = []
    /// The account that finished setup on this device in this launch, which
    /// makes it the new device of a link.
    private(set) var setupFinishedAccountIdHex: String?
    private var newDeviceOfferDismissed = false
    /// Set when the user chose to link from the offer; the flow starts at once.
    @ObservationIgnored private var startsLinkOnPresent = false
    /// The name the user gave this device while approving its first link,
    /// applied once its device group exists (there is no roster to rename in
    /// before the link commits).
    @ObservationIgnored private var pendingOwnLabel: String?
    @ObservationIgnored private var applyingOwnLabel = false

    /// Per-account rolling repeated-request trackers keyed by `accountIdHex`
    /// so switching profiles neither leaks nor wipes another account's window.
    private var repeatedRequestsByAccount: [String: DeviceLinkRepeatedRequestTracker] = [:]
    /// Reused synthetic refusal ID for the active new-device linking attempt so
    /// retrying "They Don’t Match" after `no_link_in_progress` cannot count the
    /// same attempt twice.
    @ObservationIgnored private var newDeviceMismatchRefusalID: String?
    @ObservationIgnored private var erasureGeneration: UInt64 = 0
    private var scope: Scope?
    @ObservationIgnored private var tickets: [Part: UUID] = [:]
    private var postLinkNoticeDismissalRevision = 0
    private var compromiseModalDismissalRevision = 0
    /// The latest read of each other profile's requests; an older read that
    /// finishes later is dropped.
    @ObservationIgnored private var otherProfileTickets: [String: UUID] = [:]
    @ObservationIgnored private var otherProfileSignInTickets: [String: UUID] = [:]
    @ObservationIgnored private var otherProfileCompromiseTickets: [String: UUID] = [:]
    /// Monotonic revision per `(accountIdHex, kind)` bumped on every sync start,
    /// account clear, runtime/scope clear, and app-data erasure so superseded
    /// async notification operations can neither schedule stale alerts nor
    /// rewrite `DeviceSecurityAlertLedger`.
    @ObservationIgnored private var securityNotificationRevisions: [SecurityNotificationKey: UInt64] = [:]
    /// Serializes security-notification delivery and ledger writes per
    /// `(accountIdHex, kind)` so overlapping refreshes run in revision order.
    @ObservationIgnored private var securityNotificationOperations: [SecurityNotificationKey: Task<Void, Never>] = [:]
    @ObservationIgnored private let calls: DeviceLinkCalls
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let readDeviceLinkSnapshot: DeviceLinkSnapshotReader

    init(
        calls: DeviceLinkCalls = DeviceLinkCalls(),
        defaults: UserDefaults = .standard,
        readDeviceLinkSnapshot: @escaping DeviceLinkSnapshotReader = { client, accountRef in
            try await client.marmot.deviceLinkSnapshot(accountRef: accountRef)
        }
    ) {
        self.calls = calls
        self.defaults = defaults
        self.readDeviceLinkSnapshot = readDeviceLinkSnapshot
    }

    // MARK: - Derived

    var hasDeviceGroup: Bool { !devices.isEmpty }
    var otherDevices: [LinkedDeviceFfi] { devices.filter { !$0.isThisDevice } }
    var thisDevice: LinkedDeviceFfi? { devices.first { $0.isThisDevice } }
    var reviewableSignIns: [UnrecognizedSignInFfi] { UnrecognizedSignInPresentation.reviewable(signIns) }
    var signInAlertTier: SignInAlertTier {
        isAvailable ? SignInAlertTier.classify(signIns: signIns, compromiseWarning: compromiseWarning) : .passive
    }
    /// Non-nil when the active account has at least one compromise warning
    /// item not yet shown in the one-time guidance modal on this device.
    var pendingCompromiseModal: CompromiseWarningModal? {
        _ = compromiseModalDismissalRevision
        guard isAvailable,
              sheet == nil,
              !compromiseWarning.isEmpty,
              let scope else { return nil }
        let presented = DeviceSecurityAlertLedger.record(for: scope.accountIdHex, defaults: defaults)
            .presentedWarningKeys
        let itemKeys = compromiseWarning.map(CompromiseWarningPresentation.itemKey).sorted()
        let hasUnseen = itemKeys.contains { !presented.contains($0) }
        guard hasUnseen else { return nil }
        return CompromiseWarningModal(
            accountIdHex: scope.accountIdHex,
            runtimeGeneration: scope.runtimeGeneration,
            items: compromiseWarning,
            itemKeys: itemKeys
        )
    }

    func pendingCompromiseModal(for appState: AppState) -> CompromiseWarningModal? {
        guard !appState.blocksAccountWork,
              let activeAccount = appState.activeAccount,
              !appState.isAccountExiting(accountIdHex: activeAccount.accountIdHex, accountRef: activeAccount.label),
              let modal = pendingCompromiseModal,
              modal.accountIdHex == activeAccount.accountIdHex,
              modal.runtimeGeneration == appState.runtimeGeneration else {
            return nil
        }
        return modal
    }

    func markCompromiseModalSeen(accountIdHex: String, itemKeys: [String]) {
        guard !accountIdHex.isEmpty, !itemKeys.isEmpty else { return }
        var record = DeviceSecurityAlertLedger.record(for: accountIdHex, defaults: defaults)
        record.presentedWarningKeys.formUnion(itemKeys)
        DeviceSecurityAlertLedger.save(record, for: accountIdHex, defaults: defaults)
        compromiseModalDismissalRevision &+= 1
    }
    var newDeviceStep: NewDeviceLinkStep { NewDeviceLinkStep(snapshot?.newDevice) }
    var pendingPrompts: [DeviceLinkPromptFfi] {
        DeviceLinkPromptPolicy.pending(snapshot?.prompts ?? [])
            .filter { !isSuppressed(promptID: $0.promptId) }
    }
    var deviceGroupStalled: Bool { snapshot?.deviceGroupStalled ?? false }
    var moves: [DeviceGroupMoveViewFfi] { snapshot?.moves ?? [] }
    var chatProgress: [LinkChatProgressFfi] { snapshot?.chatProgress ?? [] }
    var warnsAboutPendingLinkBeforeMove: Bool {
        DeviceGroupMovePresentation.warnsAboutPendingLink(hasDeviceGroup: hasDeviceGroup, prompts: snapshot?.prompts ?? [])
    }

    var presentedPromptID: String? {
        if case .approve(let promptID) = sheet { promptID } else { nil }
    }

    func prompt(_ promptID: String) -> DeviceLinkPromptFfi? {
        snapshot?.prompts.first { $0.promptId == promptID }
    }

    func device(_ slotIdHex: String) -> LinkedDeviceFfi? {
        devices.first { $0.slotIdHex == slotIdHex }
    }

    var newDeviceClosedChatsCount: UInt32 {
        LinkedDevicePresentation.newDeviceClosedChats(in: chatProgress)
    }

    /// Closed-chat count and source for the post-link info sheet: prefers the
    /// approving device's reported closed count when present on a new device.
    var infoSheetClosedChats: (count: UInt32, isFromOtherDevice: Bool) {
        let remoteClosed = newDeviceClosedChatsCount
        if remoteClosed > 0 {
            return (remoteClosed, true)
        }
        return (chatsClosedToLinkedDevices, false)
    }

    func attentionBanner(using appState: AppState, hasVisibleChats: Bool) -> DeviceAttentionBanner? {
        guard isAvailable else { return nil }
        _ = postLinkNoticeDismissalRevision
        let syncProgress = LinkedDevicePresentation.activeChatProgress(in: chatProgress)
        let showsPostLinkNotice: Bool
        if hasVisibleChats,
           hasDeviceGroup,
           newDeviceStep == .linked,
           let accountIdHex = scope?.accountIdHex,
           let slotIdHex = thisDevice?.slotIdHex {
            showsPostLinkNotice = !PostLinkChatsNoticeDismissal.isDismissed(
                accountIdHex: accountIdHex,
                slotIdHex: slotIdHex,
                defaults: defaults
            )
        } else {
            showsPostLinkNotice = false
        }
        let waitingPromptIDs = pendingPrompts
            .filter { DeviceLinkPromptPresentation.canDecline($0.state) }
            .map(\.promptId)
        return DeviceAttentionBanner.select(
            compromiseWarningCount: compromiseWarning.count,
            pendingPromptIDs: pendingPrompts.map(\.promptId),
            presentedPromptID: presentedPromptID,
            hasRepeatedLinkRequests: currentRepeatedRequestTracker().hasRepeatedRequests(
                waitingPromptIDs: waitingPromptIDs
            ),
            newDeviceStep: newDeviceStep,
            newDeviceFlowVisible: sheet == .linkThisDevice,
            otherProfileRequest: otherProfileRequest(using: appState),
            reviewableSignInCount: reviewableSignIns.count,
            chatSyncProgress: syncProgress,
            showsPostLinkChatsNotice: showsPostLinkNotice,
            postLinkClosedChats: newDeviceClosedChatsCount
        )
    }

    func dismissPostLinkChatsNotice() {
        guard let accountIdHex = scope?.accountIdHex,
              let slotIdHex = thisDevice?.slotIdHex else { return }
        PostLinkChatsNoticeDismissal.dismiss(
            accountIdHex: accountIdHex,
            slotIdHex: slotIdHex,
            defaults: defaults
        )
        postLinkNoticeDismissalRevision &+= 1
    }

    /// The first request for another signed-in profile, which comparing needs
    /// that profile active for.
    func otherProfileRequest(using appState: AppState) -> OtherProfileLinkRequest? {
        guard isAvailable else { return nil }
        let accounts = appState.accounts
            .filter { !$0.signedOut && $0.accountIdHex != scope?.accountIdHex }
            .map { (accountIdHex: $0.accountIdHex, accountRef: $0.label) }
        return OtherProfileLinkRequest.first(
            accounts: accounts, prompts: otherProfilePrompts, dismissedPromptIDs: dismissedOtherProfilePromptIDs
        )
    }

    /// Every request waiting for another profile, put away or not, for the Devices screen.
    func otherProfileRequests(using appState: AppState) -> [OtherProfileLinkRequest] {
        guard isAvailable else { return [] }
        return appState.accounts
            .filter { !$0.signedOut && $0.accountIdHex != scope?.accountIdHex }
            .flatMap { account in
                DeviceLinkPromptPolicy.pending(otherProfilePrompts[account.accountIdHex] ?? []).map {
                    OtherProfileLinkRequest(accountIdHex: account.accountIdHex, accountRef: account.label, promptID: $0.promptId)
                }
            }
    }

    func dismissOtherProfileRequest(_ request: OtherProfileLinkRequest) {
        dismissedOtherProfilePromptIDs.insert(request.promptID)
    }

    /// Review: switch to that profile, then present its request there.
    func reviewOtherProfileRequest(_ request: OtherProfileLinkRequest, using appState: AppState) async {
        dismissedOtherProfilePromptIDs.insert(request.promptID)
        promptAfterSwitch = request
        await calls.activateAccount(appState, request.accountRef)
        guard appState.activeAccount?.accountIdHex == request.accountIdHex else {
            // The switch didn't happen; keep offering the request.
            if promptAfterSwitch == request { promptAfterSwitch = nil }
            dismissedOtherProfilePromptIDs.remove(request.promptID)
            return
        }
        await refresh(using: appState)
    }

    var offersNewDeviceLink: Bool {
        isAvailable && sheet == nil && NewDeviceLinkOffer.shouldOffer(
            finishedSetupThisLaunch: setupFinishedAccountIdHex != nil
                && setupFinishedAccountIdHex == scope?.accountIdHex,
            dismissed: newDeviceOfferDismissed,
            signIns: signIns,
            hasDeviceGroup: hasDeviceGroup,
            startedFresh: startedFresh,
            newDeviceState: snapshot?.newDevice
        )
    }

    func noteSetupFinished(accountIdHex: String) {
        setupFinishedAccountIdHex = accountIdHex
        newDeviceOfferDismissed = false
    }

    func dismissNewDeviceOffer() {
        newDeviceOfferDismissed = true
    }

    /// "Link This iPhone" on the offer: open the flow and start the link.
    func linkFromNewDeviceOffer() {
        newDeviceOfferDismissed = true
        startsLinkOnPresent = true
        present(.linkThisDevice)
    }

    /// Whether the flow just opened should start the link itself, once.
    func consumeStartsLinkOnPresent() -> Bool {
        defer { startsLinkOnPresent = false }
        return startsLinkOnPresent
    }

    // MARK: - Sheets

    private func isSuppressed(promptID: String) -> Bool {
        refusingPromptIDs.contains(promptID) || stoppedPromptIDs.contains(promptID)
    }

    func present(_ sheet: Sheet) {
        if case .approve(let promptID) = sheet, isSuppressed(promptID: promptID) {
            return
        }
        self.sheet = sheet
    }

    /// The user closed the sheet. A request put away this way stays listed on
    /// the Devices screen and the Chats banner.
    func sheetDismissed(promptID: String? = nil) {
        guard promptID == nil || presentedPromptID == promptID else { return }
        sheet = nil
    }

    func presentPendingLinkStoppedAlert() {
        guard pendingLinkStoppedAlert else { return }
        pendingLinkStoppedAlert = false
        showsLinkStoppedAlert = true
    }

    func dismissLinkStoppedAlert() {
        pendingLinkStoppedAlert = false
        showsLinkStoppedAlert = false
    }

    private func updatePromptPresentation() {
        // Incoming requests surface in the Chats banner and Devices screen instead
        // of opening sheets on their own; close an already-opened sheet once MDK
        // stops listing its request, without advancing to another one.
        guard let presentedPromptID else { return }
        if refusingPromptIDs.contains(presentedPromptID) { return }
        if !(snapshot?.prompts ?? []).contains(where: { $0.promptId == presentedPromptID }) {
            sheet = nil
        }
    }

    // MARK: - Reads

    func refresh(using appState: AppState) async {
        guard prepareScope(using: appState) else { return }
        await withTaskGroup(of: Void.self) { group in
            for part in Part.allCases {
                group.addTask { await self.refresh(part, using: appState) }
            }
            group.addTask { await self.refreshOtherProfiles(using: appState) }
            group.addTask { await self.refreshOtherProfileSecurityAlerts(using: appState) }
        }
    }

    /// Reads link requests for the other signed-in profiles; it never answers one.
    private func refreshOtherProfiles(only accountIdHex: String? = nil, using appState: AppState) async {
        guard isAvailable, let client = try? appState.currentMarmotClient() else { return }
        let scope = self.scope
        let others = appState.accounts.filter {
            !$0.signedOut && $0.accountIdHex != scope?.accountIdHex
                && (accountIdHex == nil || $0.accountIdHex == accountIdHex)
        }
        if accountIdHex == nil {
            let filtered = otherProfilePrompts.filter { id, _ in others.contains { $0.accountIdHex == id } }
            if otherProfilePrompts != filtered {
                otherProfilePrompts = filtered
            }
        }
        let tickets = Dictionary(uniqueKeysWithValues: others.map { ($0.accountIdHex, UUID()) })
        otherProfileTickets.merge(tickets) { _, new in new }
        for account in others {
            guard let snapshot = try? await readDeviceLinkSnapshot(client, account.label) else { continue }
            // A switch or a new runtime started a newer read.
            guard self.scope == scope, matches(appState) else { return }
            // A newer read of this profile owns its requests.
            guard otherProfileTickets[account.accountIdHex] == tickets[account.accountIdHex] else { continue }
            if otherProfilePrompts[account.accountIdHex] != snapshot.prompts {
                otherProfilePrompts[account.accountIdHex] = snapshot.prompts
            }
            recordPrompts(snapshot.prompts, for: account.accountIdHex)
        }
    }

    /// Re-reads what each MDK event says changed. `DeviceUnlinked` can name any
    /// signed-in account; the rest refresh only the active one.
    func observe(_ event: MarmotEventFfi, using appState: AppState) {
        let part: Part
        let accountID: String
        switch event {
        case .deviceLinkChanged(let id, _): (part, accountID) = (.snapshot, id)
        case .linkedDevicesChanged(let id, _): (part, accountID) = (.devices, id)
        case .unrecognizedSignInsChanged(let id, _): (part, accountID) = (.signIns, id)
        case .compromiseWarningChanged(let id, _): (part, accountID) = (.compromise, id)
        case .keyPackageRefreshOverdueChanged(let id, _): (part, accountID) = (.keyPackage, id)
        case .chatHistoryImportsChanged(let id, _): (part, accountID) = (.historyImports, id)
        case .deviceUnlinked(let id, _):
            clearAccountAlertState(accountIdHex: id, notifications: appState.notifications)
            remindedUnlinkedAccountIDs.insert(id)
            raiseUnlinkedNotice(id)
            // The alert's Remove or Later routes away from it.
            Task { try? await appState.refreshAccounts() }
            return
        default:
            return
        }
        guard appState.activeAccount?.accountIdHex == accountID else {
            switch part {
            case .snapshot:
                Task { await self.refreshOtherProfiles(only: accountID, using: appState) }
            case .signIns:
                Task { await self.refreshOtherProfileSignIns(accountIdHex: accountID, using: appState) }
            case .compromise:
                Task { await self.refreshOtherProfileCompromise(accountIdHex: accountID, using: appState) }
            default:
                break
            }
            return
        }
        if part == .devices || part == .keyPackage {
            deviceSecurityRefreshToken += 1
        }
        Task {
            guard self.prepareScope(using: appState) else { return }
            await self.refresh(part, using: appState)
        }
    }

    /// Binds reads to the active account and runtime. While the runtime is
    /// suspended for background, everything stays as it was. A new runtime for
    /// the same account keeps the open sheet: the user may have switched apps
    /// mid-link, and the sheet then shows how MDK resumed it.
    private func prepareScope(using appState: AppState) -> Bool {
        guard appState.canUseLiveRuntime,
              let accountRef = appState.activeAccountRef,
              let accountIdHex = appState.activeAccount?.accountIdHex,
              (try? appState.currentMarmotClient()) != nil else {
            return false
        }
        let next = Scope(accountRef: accountRef, accountIdHex: accountIdHex,
                         runtimeGeneration: appState.runtimeGeneration)
        if scope != next {
            clear(keepingPresentation: scope?.accountRef == accountRef)
            scope = next
        }
        if !isAvailable {
            isAvailable = true
        }
        return isAvailable
    }

    private func refresh(_ part: Part, using appState: AppState) async {
        guard let scope, let client = try? appState.currentMarmotClient() else { return }
        let ticket = UUID()
        tickets[part] = ticket
        let marmot = client.marmot
        let account = scope.accountRef
        func current() -> Bool { tickets[part] == ticket && self.scope == scope && matches(appState) }
        do {
            switch part {
            case .snapshot:
                let next = try await readDeviceLinkSnapshot(client, account)
                guard current() else { return }
                apply(next)
            case .devices:
                let next = try await calls.linkedDevices(marmot, account)
                async let closed = calls.chatsClosed(marmot, account)
                async let leftover = calls.leftoverChats(marmot, account)
                async let fresh = calls.startedFresh(marmot, account)
                let counts = (try? await closed, try? await leftover, try? await fresh)
                guard current() else { return }
                if devices != next { devices = next }
                if devicesLoadError != nil { devicesLoadError = nil }
                let nextClosed = counts.0 ?? []
                if closedLinkedDeviceChats != nextClosed { closedLinkedDeviceChats = nextClosed }
                let nextLeftover = counts.1 ?? 0
                if leftoverChats != nextLeftover { leftoverChats = nextLeftover }
                let nextStartedFresh = counts.2 ?? false
                if startedFresh != nextStartedFresh { startedFresh = nextStartedFresh }
                await applyPendingOwnLabel(using: appState)
            case .signIns:
                let next = try await calls.signIns(marmot, account)
                guard current() else { return }
                if signIns != next { signIns = next }
                if signInsLoadError != nil { signInsLoadError = nil }
                await syncSignInNotifications(
                    accountIdHex: scope.accountIdHex,
                    accountRef: scope.accountRef,
                    signIns: next,
                    runtimeGeneration: scope.runtimeGeneration,
                    using: appState
                )
            case .compromise:
                let next = try await calls.compromiseWarning(marmot, account)
                guard current() else { return }
                if compromiseWarning != next { compromiseWarning = next }
                await syncCompromiseNotifications(
                    accountIdHex: scope.accountIdHex,
                    accountRef: scope.accountRef,
                    compromiseWarning: next,
                    runtimeGeneration: scope.runtimeGeneration,
                    using: appState
                )
            case .keyPackage:
                let next = try await calls.keyPackageOverdue(marmot, account)
                guard current() else { return }
                if keyPackageRefreshOverdue != next { keyPackageRefreshOverdue = next }
            case .historyImports:
                let next = try await calls.historyImports(marmot, account)
                guard current() else { return }
                let nextImports = Dictionary(next.map { ($0.groupIdHex, $0.state) }, uniquingKeysWith: { _, last in last })
                if historyImports != nextImports { historyImports = nextImports }
            }
        } catch {
            guard current() else { return }
            if DeviceGroupRefusal(error: error)?.isUnsupported == true {
                if isAvailable { isAvailable = false }
            } else if part == .devices {
                let message = UserFacingError.message(for: error)
                if devicesLoadError != message { devicesLoadError = message }
            } else if part == .signIns {
                let message = UserFacingError.message(for: error)
                if signInsLoadError != message { signInsLoadError = message }
            }
        }
    }

    private func currentRepeatedRequestTracker() -> DeviceLinkRepeatedRequestTracker {
        guard let accountIdHex = scope?.accountIdHex else { return DeviceLinkRepeatedRequestTracker() }
        return repeatedRequestsByAccount[accountIdHex] ?? DeviceLinkRepeatedRequestTracker()
    }

    private func updateRepeatedRequestTracker(
        for accountIdHex: String,
        _ body: (inout DeviceLinkRepeatedRequestTracker) -> Void
    ) {
        var tracker = repeatedRequestsByAccount[accountIdHex] ?? DeviceLinkRepeatedRequestTracker()
        body(&tracker)
        repeatedRequestsByAccount[accountIdHex] = tracker
    }

    private func recordPrompts(_ prompts: [DeviceLinkPromptFfi], for accountIdHex: String) {
        let refusedIDs = prompts.compactMap { prompt -> String? in
            if case .ended(let reason) = prompt.state,
               DeviceLinkRepeatedRequestTracker.isRefusal(reason) {
                return prompt.promptId
            }
            return nil
        }
        let approvedIDs = prompts.compactMap { prompt -> String? in
            switch prompt.state {
            case .linking, .linked, .addedElsewhere:
                return prompt.promptId
            default:
                return nil
            }
        }
        guard !refusedIDs.isEmpty || !approvedIDs.isEmpty else { return }
        updateRepeatedRequestTracker(for: accountIdHex) { tracker in
            if !refusedIDs.isEmpty {
                tracker.recordRefused(promptIDs: refusedIDs)
            }
            for promptID in approvedIDs {
                tracker.recordApproved(promptID: promptID)
            }
        }
    }

    private func apply(_ next: DeviceLinkSnapshotFfi) {
        if snapshot != next {
            snapshot = next
        }
        switch NewDeviceLinkStep(next.newDevice) {
        case .waitingForAnswer, .linked:
            newDeviceMismatchRefusalID = nil
        case .intro, .comparing, .waitingForOtherDevice, .joining, .ended:
            break
        }
        if !stoppedPromptIDs.isEmpty {
            let pendingIDs = Set(DeviceLinkPromptPolicy.pending(next.prompts).map(\.promptId))
            stoppedPromptIDs.formIntersection(pendingIDs)
        }
        if let accountIdHex = scope?.accountIdHex {
            recordPrompts(next.prompts, for: accountIdHex)
        }
        if let request = promptAfterSwitch, request.accountIdHex == scope?.accountIdHex {
            promptAfterSwitch = nil
            if next.prompts.contains(where: { $0.promptId == request.promptID }) {
                present(.approve(promptID: request.promptID))
            }
        }
        updatePromptPresentation()
    }

    func clear(keepingPresentation: Bool = false, invalidatingAllNotifications: Bool = true) {
        if !keepingPresentation {
            if sheet != nil { sheet = nil }
            pendingLinkStoppedAlert = false
            showsLinkStoppedAlert = false
            refusingPromptIDs.removeAll()
            stoppedPromptIDs.removeAll()
            startsLinkOnPresent = false
            pendingOwnLabel = nil
            newDeviceMismatchRefusalID = nil
            // A new runtime for the same account keeps the roster until it's
            // read again, so an open device doesn't look removed.
            if !devices.isEmpty { devices = [] }
        }
        if snapshot != nil { snapshot = nil }
        if devicesLoadError != nil { devicesLoadError = nil }
        if !closedLinkedDeviceChats.isEmpty { closedLinkedDeviceChats = [] }
        if leftoverChats != 0 { leftoverChats = 0 }
        if !signIns.isEmpty { signIns = [] }
        if signInsLoadError != nil { signInsLoadError = nil }
        if !compromiseWarning.isEmpty { compromiseWarning = [] }
        if startedFresh { startedFresh = false }
        if keyPackageRefreshOverdue { keyPackageRefreshOverdue = false }
        if !historyImports.isEmpty { historyImports = [:] }
        if isAvailable { isAvailable = false }
        if scope != nil { scope = nil }
        tickets = [:]
        if invalidatingAllNotifications {
            otherProfileTickets = [:]
            otherProfileSignInTickets = [:]
            otherProfileCompromiseTickets = [:]
            invalidateAllSecurityNotifications()
        }
    }

    func clearAccountAlertState(accountIdHex: String, notifications: AppNotifications?) {
        guard !accountIdHex.isEmpty else { return }
        invalidateSecurityNotifications(for: accountIdHex)
        DeviceSecurityAlertLedger.clear(accountIdHex: accountIdHex, defaults: defaults)
        notifications?.withdrawDeviceSecurityNotifications(accountIdHex: accountIdHex)
        otherProfileSignInTickets.removeValue(forKey: accountIdHex)
        otherProfileCompromiseTickets.removeValue(forKey: accountIdHex)
        if accountIdHex == scope?.accountIdHex {
            clear(invalidatingAllNotifications: false)
        }
        compromiseModalDismissalRevision &+= 1
    }

    /// Full reset for app-data erasure, clearing cross-profile prompts, unlinked
    /// reminders, and setup-launch offers in addition to active-account state.
    func resetForErasure() {
        invalidateAllSecurityNotifications()
        erasureGeneration &+= 1
        repeatedRequestsByAccount = [:]
        DeviceSecurityAlertLedger.clearAll(defaults: defaults)
        compromiseModalDismissalRevision &+= 1
        clear()
        otherProfilePrompts = [:]
        dismissedOtherProfilePromptIDs = []
        promptAfterSwitch = nil
        unlinkedNotice = nil
        queuedUnlinkedAccountIDs = []
        remindedUnlinkedAccountIDs = []
        setupFinishedAccountIdHex = nil
        newDeviceOfferDismissed = false
    }

    /// After an await: the store still mirrors `scope`, and the app is still on
    /// that profile and runtime (the store learns of a switch only on its next read).
    private func stillIn(_ scope: Scope, using appState: AppState) -> Bool {
        self.scope == scope && matches(appState)
    }

    /// True while the same profile remains selected, even across background
    /// suspension or a runtime rebuild for that profile.
    private func sameAccount(_ scope: Scope, using appState: AppState) -> Bool {
        appState.activeAccountRef == scope.accountRef
            && appState.activeAccount?.accountIdHex == scope.accountIdHex
    }

    private func matches(_ appState: AppState) -> Bool {
        appState.canUseLiveRuntime && appState.activeAccountRef == scope?.accountRef
            && appState.runtimeGeneration == scope?.runtimeGeneration
    }

    // MARK: - Actions

    /// The account and runtime a user action acts on, captured once when it
    /// starts. Every step of the action runs against this scope, never the
    /// profile that is active by the time a later step runs.
    private func actionScope(using appState: AppState) throws -> Scope {
        guard let scope, matches(appState) else { throw ForegroundRuntimeMutationError.runtimeUnavailable }
        return scope
    }

    /// Runs one step of a user action against `scope`'s live runtime, or
    /// refuses if the user switched profiles or the runtime was replaced.
    private func mutate<Result>(
        in scope: Scope,
        using appState: AppState,
        _ body: (Marmot, String) async throws -> Result
    ) async throws -> Result {
        guard stillIn(scope, using: appState) else { throw ForegroundRuntimeMutationError.runtimeUnavailable }
        let lease = try appState.runtimeLifecycle.beginForegroundRuntimeMutation()
        defer { appState.runtimeLifecycle.endForegroundRuntimeMutation(lease) }
        return try await body(lease.client.marmot, scope.accountRef)
    }

    /// A one-step user action against the active account.
    private func mutate<Result>(
        using appState: AppState,
        _ body: (Marmot, String) async throws -> Result
    ) async throws -> Result {
        try await mutate(in: actionScope(using: appState), using: appState, body)
    }

    private func mutateSnapshot(
        using appState: AppState,
        _ body: (Marmot, String) async throws -> DeviceLinkSnapshotFfi
    ) async throws {
        let scope = try actionScope(using: appState)
        let next = try await mutate(in: scope, using: appState, body)
        guard stillIn(scope, using: appState) else { return }
        apply(next)
    }

    /// New device: ask a device already signed in to link this one. The request
    /// names this device's published KeyPackage; if there is none it publishes
    /// one first, since the user asked to link.
    func startLink(using appState: AppState) async throws {
        newDeviceMismatchRefusalID = nil
        // One lease and one account for the whole retry, so the KeyPackage is
        // never published for a profile the user switched to meanwhile.
        try await mutateSnapshot(using: appState) { marmot, account in
            do {
                return try await self.calls.startLink(marmot, account)
            } catch where DeviceGroupRefusal(error: error)?.reason == "key_package_not_published" {
                try await self.calls.rotateKeyPackage(marmot, account)
                return try await self.calls.startLink(marmot, account)
            }
        }
    }

    func confirmMatch(using appState: AppState) async throws {
        try await mutateSnapshot(using: appState) { marmot, account in
            try await marmot.confirmDeviceLinkMatch(accountRef: account)
        }
    }

    func cancelLink(using appState: AppState) async throws {
        try await mutateSnapshot(using: appState) { marmot, account in
            try await self.calls.cancelLink(marmot, account)
        }
    }

    /// New device: user reported that the emoji didn't match.
    /// Reports the mismatch via MDK so both devices show `codesDiffer` and records
    /// an explicit refusal for this profile so a subsequent request within the rolling
    /// window escalates to the repeated-request warning, while ordinary cancellations
    /// via `cancelLink` remain benign retries.
    func reportNewDeviceEmojiMismatch(using appState: AppState) async throws {
        let scope = try actionScope(using: appState)
        let erasureGeneration = self.erasureGeneration
        let refusalID = newDeviceMismatchRefusalID ?? "new-device-mismatch:\(UUID().uuidString)"
        newDeviceMismatchRefusalID = refusalID
        func recordMismatchRefusal() {
            guard self.erasureGeneration == erasureGeneration, !appState.blocksAccountWork else { return }
            updateRepeatedRequestTracker(for: scope.accountIdHex) { tracker in
                tracker.recordRefused(promptID: refusalID)
            }
        }
        let next: DeviceLinkSnapshotFfi
        do {
            next = try await mutate(in: scope, using: appState) { marmot, account in
                try await self.calls.reportMismatch(marmot, account)
            }
        } catch where DeviceGroupRefusal(error: error)?.reason == "no_link_in_progress" {
            recordMismatchRefusal()
            throw error
        }
        recordMismatchRefusal()
        guard stillIn(scope, using: appState) else { return }
        apply(next)
    }

    /// Existing device: Link device. MDK's commit is the approval.
    /// `thisDeviceLabel` names this device too, when it has no name yet.
    func link(
        promptID: String, label: String, addToAllChats: Bool, bringHistory: Bool,
        thisDeviceLabel: String? = nil, using appState: AppState
    ) async throws {
        guard !isSuppressed(promptID: promptID) else { return }
        let scope = try actionScope(using: appState)
        let previousOwnLabel = pendingOwnLabel
        if let thisDeviceLabel { pendingOwnLabel = thisDeviceLabel }
        do {
            try await mutateSnapshot(using: appState) { marmot, account in
                try await self.calls.link(marmot, account, promptID, label, addToAllChats, bringHistory)
            }
        } catch {
            // Only this profile's name, and only if this call wrote it.
            if self.scope == scope, pendingOwnLabel == thisDeviceLabel { pendingOwnLabel = previousOwnLabel }
            throw error
        }
    }

    /// Names this device once the roster lists it, while it still has no
    /// name. A busy device group keeps the name for the next roster change.
    private func applyPendingOwnLabel(using appState: AppState) async {
        guard let label = pendingOwnLabel, !applyingOwnLabel, let me = thisDevice else { return }
        guard me.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pendingOwnLabel = nil
            return
        }
        guard let scope = try? actionScope(using: appState) else { return }
        applyingOwnLabel = true
        defer { applyingOwnLabel = false }
        // Only the name this call applied, for this profile, is finished.
        func finish() { if self.scope == scope, pendingOwnLabel == label { pendingOwnLabel = nil } }
        do {
            try await mutate(in: scope, using: appState) { marmot, account in
                try await self.calls.rename(marmot, account, me.slotIdHex, label)
            }
            finish()
        } catch where DeviceGroupRefusal(error: error)?.reason == "device_group_busy" {
            // Tried again on the next roster change.
        } catch {
            finish()
        }
    }

    /// Existing device: Not now.
    func decline(promptID: String, using appState: AppState) async throws {
        guard !isSuppressed(promptID: promptID) else { return }
        let scope = try actionScope(using: appState)
        let erasureGeneration = self.erasureGeneration
        let next = try await mutate(in: scope, using: appState) { marmot, account in
            try await self.calls.decline(marmot, account, promptID)
        }
        if self.erasureGeneration == erasureGeneration, !appState.blocksAccountWork {
            updateRepeatedRequestTracker(for: scope.accountIdHex) { tracker in
                tracker.recordRefused(promptID: promptID)
            }
        }
        guard stillIn(scope, using: appState) else { return }
        apply(next)
    }

    /// Existing device: records an explicit emoji-mismatch refusal immediately
    /// when the user selects "They Don’t Match", before the informational alert
    /// is acknowledged, so a snapshot update omitting the prompt before "OK"
    /// cannot lose the refusal.
    func recordEmojiMismatchRefusal(promptID: String, using appState: AppState) {
        guard !isSuppressed(promptID: promptID) else { return }
        if let scope = try? actionScope(using: appState), !appState.blocksAccountWork {
            updateRepeatedRequestTracker(for: scope.accountIdHex) { tracker in
                tracker.recordRefused(promptID: promptID)
            }
        }
    }

    /// Existing device: user reported that the emoji didn't match.
    /// Records the refusal idempotently even if the prompt ended before reporting,
    /// while telling MDK so both devices show `codesDiffer`.
    func reportEmojiMismatch(promptID: String, using appState: AppState) async {
        guard !isSuppressed(promptID: promptID) else { return }
        recordEmojiMismatchRefusal(promptID: promptID, using: appState)
        guard let scope = try? actionScope(using: appState) else { return }
        guard let next = try? await mutate(in: scope, using: appState, { marmot, account in
            try await self.calls.reportPromptMismatch(marmot, account, promptID)
        }) else { return }
        guard stillIn(scope, using: appState) else { return }
        apply(next)
    }

    /// Sign-in refusal reasons from `answerSignIn(..., .reject)` that should
    /// still proceed to `declineDeviceLink`: a live pairing prompt's slot may
    /// not yet be cataloged in `unrecognized_sign_ins`, or may already have
    /// been answered on a prior attempt or another device.
    private static let ignorableSignInRejectionRefusals: Set<String> = [
        "sign_in_unknown",
        "sign_in_answered",
        "sign_in_answered_elsewhere",
    ]

    /// Existing device: user said they did not start the link or someone asked
    /// them to. Rejects the prompt's sign-in slot in MDK when available so the
    /// compromise warning is recorded, declines the prompt, dismisses the
    /// sheet, queues the "Link Stopped" alert above the sheet so dismissal
    /// cannot swallow it, and refreshes sign-in and compromise state for the
    /// Devices screen.
    func refuseLink(
        promptID: String,
        reason: DeviceLinkRefusalReason,
        using appState: AppState
    ) async throws {
        guard !isSuppressed(promptID: promptID) else { return }
        let scope = try actionScope(using: appState)
        let erasureGeneration = self.erasureGeneration
        let promptSlotID = prompt(promptID)?.slotIdHex.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        refusingPromptIDs.insert(promptID)
        defer {
            refusingPromptIDs.remove(promptID)
        }
        do {
            let next: DeviceLinkSnapshotFfi? = try await mutate(in: scope, using: appState) { marmot, account in
                var rejectedSignIn = false
                if let promptSlotID {
                    do {
                        try await self.calls.answerSignIn(marmot, account, promptSlotID, .reject)
                        rejectedSignIn = true
                    } catch where Self.ignorableSignInRejectionRefusals.contains(
                        DeviceGroupRefusal(error: error)?.reason ?? ""
                    ) {
                        // Continue to decline so live prompts or retries still stop the link.
                    }
                }
                do {
                    return try await self.calls.decline(marmot, account, promptID)
                } catch where rejectedSignIn && DeviceGroupRefusal(error: error)?.reason == "unknown_prompt" {
                    // Rejecting the sign-in may already have cleared the pairing prompt in MDK.
                    return nil
                }
            }
            // Discard completion feedback if the user switched accounts or erased data.
            if self.erasureGeneration == erasureGeneration, !appState.blocksAccountWork {
                updateRepeatedRequestTracker(for: scope.accountIdHex) { tracker in
                    tracker.recordRefused(promptID: promptID)
                }
            }
            guard sameAccount(scope, using: appState) else { return }
            let wasPresentingSheet = (sheet != nil)
            pendingLinkStoppedAlert = true
            // Keep the stale-snapshot guard: only apply the returned snapshot and
            // refresh if the runtime generation and live runtime still match.
            let isCurrentRuntime = stillIn(scope, using: appState)
            if !isCurrentRuntime || next == nil {
                stoppedPromptIDs.insert(promptID)
            }
            refusingPromptIDs.remove(promptID)
            if isCurrentRuntime, let next {
                apply(next)
            }
            sheetDismissed(promptID: promptID)
            if !wasPresentingSheet {
                presentPendingLinkStoppedAlert()
            }
            if isCurrentRuntime {
                // Pulls the updated snapshot, sign-in, and compromise state so the Devices screen shows it.
                await refresh(using: appState)
            }
        } catch {
            refusingPromptIDs.remove(promptID)
            updatePromptPresentation()
            throw error
        }
    }

    func rename(slotIdHex: String, label: String, using appState: AppState) async throws {
        try await mutate(using: appState) { marmot, account in
            try await self.calls.rename(marmot, account, slotIdHex, label)
        }
        await refresh(.devices, using: appState)
    }

    /// `nil` keeps the roster's current value, so one toggle never restores
    /// another from a stale screen.
    func updateSettings(
        slotIdHex: String,
        addToAllChats: Bool? = nil,
        bringHistory: Bool? = nil,
        keepWhileInactive: Bool? = nil,
        using appState: AppState
    ) async throws {
        try await mutate(using: appState) { marmot, account in
            try await marmot.updateLinkedDeviceSettings(
                accountRef: account, slotIdHex: slotIdHex, addToAllChats: addToAllChats,
                bringHistory: bringHistory, keepWhileInactive: keepWhileInactive
            )
        }
        await refresh(.devices, using: appState)
    }

    func remove(slotIdHex: String, using appState: AppState) async throws {
        try await mutate(using: appState) { marmot, account in
            try await marmot.removeLinkedDevice(accountRef: account, slotIdHex: slotIdHex)
        }
        await refresh(.devices, using: appState)
    }

    func answerSignIn(slotIdHex: String, response: SignInResponseFfi, using appState: AppState) async throws {
        try await mutate(using: appState) { marmot, account in
            try await self.calls.answerSignIn(marmot, account, slotIdHex, response)
        }
        await refresh(.signIns, using: appState)
        await refresh(.compromise, using: appState)
    }

    func checkSignIns(using appState: AppState) async throws {
        let scope = try actionScope(using: appState)
        let next = try await mutate(in: scope, using: appState) { marmot, account in
            try await marmot.checkSignIns(accountRef: account)
        }
        guard stillIn(scope, using: appState) else { return }
        signIns = next
        signInsLoadError = nil
        await syncSignInNotifications(
            accountIdHex: scope.accountIdHex,
            accountRef: scope.accountRef,
            signIns: next,
            runtimeGeneration: scope.runtimeGeneration,
            using: appState
        )
    }

    func startFresh(using appState: AppState) async throws {
        try await mutate(using: appState) { marmot, account in
            try await marmot.startFresh(accountRef: account)
        }
        await refresh(.devices, using: appState)
        await refresh(.signIns, using: appState)
    }

    func dismissCompromiseWarning(
        expectedAccountIdHex: String? = nil,
        expectedRuntimeGeneration: Int? = nil,
        itemKeys: [String]? = nil,
        using appState: AppState
    ) async throws {
        let capturedScope = try actionScope(using: appState)
        if let expectedAccountIdHex, capturedScope.accountIdHex != expectedAccountIdHex {
            return
        }
        if let expectedRuntimeGeneration, capturedScope.runtimeGeneration != expectedRuntimeGeneration {
            return
        }
        let capturedItemKeys = itemKeys ?? compromiseWarning.map(CompromiseWarningPresentation.itemKey)
        try await mutate(in: capturedScope, using: appState) { marmot, account in
            try await self.calls.dismissCompromiseWarning(marmot, account)
        }
        if isEligibleForSecurityNotifications(
            accountIdHex: capturedScope.accountIdHex,
            accountRef: capturedScope.accountRef,
            runtimeGeneration: capturedScope.runtimeGeneration,
            using: appState
        ) {
            markCompromiseModalSeen(
                accountIdHex: capturedScope.accountIdHex,
                itemKeys: capturedItemKeys
            )
        }
        guard stillIn(capturedScope, using: appState) else { return }
        await refresh(.compromise, using: appState)
    }

    // MARK: - Sign-in & Compromise Notifications

    /// Re-runs security notification sync after a failed sign-out or wipe
    /// clears the account-exit guard, so any sign-in or compromise alert
    /// observed during the aborted exit posts promptly without waiting for
    /// another MDK event. Handles both the still-active profile and a profile
    /// that became non-active (e.g. a Devices notification switched active
    /// profiles) while the aborted exit was in flight.
    @discardableResult
    func resyncSecurityNotificationsAfterFailedExit(
        accountRef: String,
        using appState: AppState
    ) -> Task<Void, Never>? {
        guard appState.canUseLiveRuntime else { return nil }
        if let scope,
           scope.accountRef == accountRef,
           matches(appState) {
            return Task { @MainActor [weak self, weak appState] in
                guard let self, let appState,
                      self.scope == scope,
                      self.matches(appState)
                else { return }
                let currentSignIns = self.signIns
                await self.syncSignInNotifications(
                    accountIdHex: scope.accountIdHex,
                    accountRef: scope.accountRef,
                    signIns: currentSignIns,
                    runtimeGeneration: scope.runtimeGeneration,
                    using: appState
                )
                guard self.scope == scope, self.matches(appState) else { return }
                let warning = self.compromiseWarning
                await self.syncCompromiseNotifications(
                    accountIdHex: scope.accountIdHex,
                    accountRef: scope.accountRef,
                    compromiseWarning: warning,
                    runtimeGeneration: scope.runtimeGeneration,
                    using: appState
                )
            }
        }
        guard let account = appState.accounts.first(where: {
            ($0.label == accountRef || $0.accountIdHex == accountRef)
                && !$0.signedOut
                && !$0.unlinked
        }) else { return nil }
        let accountIdHex = account.accountIdHex
        return Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            await self.refreshOtherProfileSignIns(accountIdHex: accountIdHex, using: appState)
            await self.refreshOtherProfileCompromise(accountIdHex: accountIdHex, using: appState)
        }
    }

    @discardableResult
    private func bumpSecurityNotificationRevision(
        accountIdHex: String,
        kind: DeviceSecurityNotificationKind
    ) -> UInt64 {
        let key = SecurityNotificationKey(accountIdHex: accountIdHex, kind: kind)
        let next = (securityNotificationRevisions[key] ?? 0) &+ 1
        securityNotificationRevisions[key] = next
        return next
    }

    private func invalidateSecurityNotifications(for accountIdHex: String) {
        for kind in [DeviceSecurityNotificationKind.signIn, .compromise] {
            _ = bumpSecurityNotificationRevision(accountIdHex: accountIdHex, kind: kind)
        }
    }

    private func invalidateAllSecurityNotifications() {
        for key in securityNotificationRevisions.keys {
            securityNotificationRevisions[key] = (securityNotificationRevisions[key] ?? 0) &+ 1
        }
    }

    private func isEligibleForSecurityNotifications(
        accountIdHex: String,
        accountRef: String,
        runtimeGeneration: Int,
        using appState: AppState
    ) -> Bool {
        appState.canUseLiveRuntime
            && !appState.isAccountExiting(accountIdHex: accountIdHex, accountRef: accountRef)
            && appState.runtimeGeneration == runtimeGeneration
            && !appState.isAccountUnlinked(accountIdHex: accountIdHex, accountRef: accountRef)
            && appState.accounts.contains {
                $0.accountIdHex == accountIdHex && !$0.signedOut && !$0.unlinked
            }
    }

    private func enqueueSecurityNotificationOperation(
        accountIdHex: String,
        kind: DeviceSecurityNotificationKind,
        _ work: @escaping @MainActor (UInt64) async -> Void
    ) async {
        let key = SecurityNotificationKey(accountIdHex: accountIdHex, kind: kind)
        let revision = bumpSecurityNotificationRevision(accountIdHex: accountIdHex, kind: kind)
        let previous = securityNotificationOperations[key]
        let operation = Task { @MainActor in
            await previous?.value
            guard self.securityNotificationRevisions[key] == revision else { return }
            await work(revision)
        }
        securityNotificationOperations[key] = operation
        await operation.value
        if securityNotificationRevisions[key] == revision {
            securityNotificationOperations.removeValue(forKey: key)
        }
    }

    private func refreshOtherProfileSecurityAlerts(using appState: AppState) async {
        guard isAvailable else { return }
        let activeId = scope?.accountIdHex
        let others = appState.accounts.filter {
            !$0.signedOut && !$0.unlinked && $0.accountIdHex != activeId
        }
        for account in others {
            await refreshOtherProfileSignIns(accountIdHex: account.accountIdHex, using: appState)
            await refreshOtherProfileCompromise(accountIdHex: account.accountIdHex, using: appState)
        }
    }

    private func refreshOtherProfileSignIns(accountIdHex: String, using appState: AppState) async {
        guard isAvailable,
              appState.canUseLiveRuntime,
              let client = try? appState.currentMarmotClient(),
              let account = appState.accounts.first(where: {
                  $0.accountIdHex == accountIdHex && !$0.signedOut && !$0.unlinked
              }),
              account.accountIdHex != appState.activeAccount?.accountIdHex else { return }
        let runtimeGeneration = appState.runtimeGeneration
        let ticket = UUID()
        otherProfileSignInTickets[accountIdHex] = ticket
        guard let next = try? await calls.signIns(client.marmot, account.label) else { return }
        guard appState.canUseLiveRuntime,
              appState.runtimeGeneration == runtimeGeneration,
              otherProfileSignInTickets[accountIdHex] == ticket else { return }
        await syncSignInNotifications(
            accountIdHex: account.accountIdHex,
            accountRef: account.label,
            signIns: next,
            runtimeGeneration: runtimeGeneration,
            using: appState
        )
    }

    private func refreshOtherProfileCompromise(accountIdHex: String, using appState: AppState) async {
        guard isAvailable,
              appState.canUseLiveRuntime,
              let client = try? appState.currentMarmotClient(),
              let account = appState.accounts.first(where: {
                  $0.accountIdHex == accountIdHex && !$0.signedOut && !$0.unlinked
              }),
              account.accountIdHex != appState.activeAccount?.accountIdHex else { return }
        let runtimeGeneration = appState.runtimeGeneration
        let ticket = UUID()
        otherProfileCompromiseTickets[accountIdHex] = ticket
        guard let next = try? await calls.compromiseWarning(client.marmot, account.label) else { return }
        guard appState.canUseLiveRuntime,
              appState.runtimeGeneration == runtimeGeneration,
              otherProfileCompromiseTickets[accountIdHex] == ticket else { return }
        await syncCompromiseNotifications(
            accountIdHex: account.accountIdHex,
            accountRef: account.label,
            compromiseWarning: next,
            runtimeGeneration: runtimeGeneration,
            using: appState
        )
    }

    private func syncSignInNotifications(
        accountIdHex: String,
        accountRef: String,
        signIns: [UnrecognizedSignInFfi],
        runtimeGeneration: Int,
        using appState: AppState
    ) async {
        let key = SecurityNotificationKey(accountIdHex: accountIdHex, kind: .signIn)
        await enqueueSecurityNotificationOperation(accountIdHex: accountIdHex, kind: .signIn) { revision in
            @MainActor func isCurrent() -> Bool {
                self.securityNotificationRevisions[key] == revision
                    && self.isEligibleForSecurityNotifications(
                        accountIdHex: accountIdHex,
                        accountRef: accountRef,
                        runtimeGeneration: runtimeGeneration,
                        using: appState
                    )
            }
            guard isCurrent() else { return }

            var record = DeviceSecurityAlertLedger.record(for: accountIdHex, defaults: self.defaults)
            let plan = SignInAlertNotificationPlanner.plan(
                signIns: signIns,
                compromiseWarning: [],
                announcedSignIns: record.announcedSignInSlots,
                announcedWarnings: [],
                shownReviewCount: record.shownReviewCount
            )
            let allCurrentSlots = Set(signIns.map(\.slotIdHex))
            if plan.withdrawReview {
                appState.notifications.withdrawDeviceSecurityNotification(
                    accountIdHex: accountIdHex,
                    kind: .signIn
                )
                record.shownReviewCount = 0
                record.announcedSignInSlots.formIntersection(allCurrentSlots)
                DeviceSecurityAlertLedger.save(record, for: accountIdHex, defaults: self.defaults)
                return
            }
            guard let count = plan.reviewCount else {
                let pruned = record.announcedSignInSlots.intersection(allCurrentSlots)
                if pruned != record.announcedSignInSlots {
                    record.announcedSignInSlots = pruned
                    DeviceSecurityAlertLedger.save(record, for: accountIdHex, defaults: self.defaults)
                }
                return
            }
            let posted = await appState.notifications.presentDeviceSecurityNotification(
                accountIdHex: accountIdHex,
                accountRef: accountRef,
                kind: .signIn,
                count: count,
                alerting: plan.reviewAlerts,
                isCurrent: isCurrent
            )
            guard posted else { return }
            guard isCurrent() else {
                appState.notifications.withdrawDeviceSecurityNotification(
                    accountIdHex: accountIdHex,
                    kind: .signIn
                )
                return
            }
            var latest = DeviceSecurityAlertLedger.record(for: accountIdHex, defaults: self.defaults)
            latest.announcedSignInSlots.formUnion(plan.activeReviewSlots)
            latest.announcedSignInSlots.formIntersection(allCurrentSlots)
            latest.shownReviewCount = count
            DeviceSecurityAlertLedger.save(latest, for: accountIdHex, defaults: self.defaults)
        }
    }

    private func syncCompromiseNotifications(
        accountIdHex: String,
        accountRef: String,
        compromiseWarning: [CompromiseWarningItemFfi],
        runtimeGeneration: Int,
        using appState: AppState
    ) async {
        let key = SecurityNotificationKey(accountIdHex: accountIdHex, kind: .compromise)
        await enqueueSecurityNotificationOperation(accountIdHex: accountIdHex, kind: .compromise) { revision in
            @MainActor func isCurrent() -> Bool {
                self.securityNotificationRevisions[key] == revision
                    && self.isEligibleForSecurityNotifications(
                        accountIdHex: accountIdHex,
                        accountRef: accountRef,
                        runtimeGeneration: runtimeGeneration,
                        using: appState
                    )
            }
            guard isCurrent() else { return }

            var record = DeviceSecurityAlertLedger.record(for: accountIdHex, defaults: self.defaults)
            let plan = SignInAlertNotificationPlanner.plan(
                signIns: [],
                compromiseWarning: compromiseWarning,
                announcedSignIns: [],
                announcedWarnings: record.announcedWarningKeys,
                shownReviewCount: 0
            )
            if plan.withdrawCompromise {
                appState.notifications.withdrawDeviceSecurityNotification(
                    accountIdHex: accountIdHex,
                    kind: .compromise
                )
                record.announcedWarningKeys = []
                record.presentedWarningKeys = []
                DeviceSecurityAlertLedger.save(record, for: accountIdHex, defaults: self.defaults)
                return
            }
            guard plan.postCompromise else {
                let prunedAnnounced = record.announcedWarningKeys.intersection(plan.activeWarningKeys)
                let prunedPresented = record.presentedWarningKeys.intersection(plan.activeWarningKeys)
                if prunedAnnounced != record.announcedWarningKeys
                    || prunedPresented != record.presentedWarningKeys {
                    record.announcedWarningKeys = prunedAnnounced
                    record.presentedWarningKeys = prunedPresented
                    DeviceSecurityAlertLedger.save(record, for: accountIdHex, defaults: self.defaults)
                }
                return
            }
            let posted = await appState.notifications.presentDeviceSecurityNotification(
                accountIdHex: accountIdHex,
                accountRef: accountRef,
                kind: .compromise,
                count: compromiseWarning.count,
                alerting: true,
                isCurrent: isCurrent
            )
            guard posted else { return }
            guard isCurrent() else {
                appState.notifications.withdrawDeviceSecurityNotification(
                    accountIdHex: accountIdHex,
                    kind: .compromise
                )
                return
            }
            var latest = DeviceSecurityAlertLedger.record(for: accountIdHex, defaults: self.defaults)
            latest.announcedWarningKeys = plan.activeWarningKeys
            DeviceSecurityAlertLedger.save(latest, for: accountIdHex, defaults: self.defaults)
        }
    }

    /// Ends one "still in your old device list" hint. It neither links nor
    /// removes that device.
    func dismissMoveSibling(moveId: String, slotIdHex: String, using appState: AppState) async throws {
        try await mutateSnapshot(using: appState) { marmot, account in
            try await marmot.dismissDeviceGroupMoveSibling(accountRef: account, moveId: moveId, slotIdHex: slotIdHex)
        }
    }

    /// After a relaunch, raises the unlinked notice again for a profile whose
    /// removal the user put off with Later.
    func remindUnlinkedProfiles(_ accounts: [AccountSummaryFfi]) {
        guard let id = UnlinkedProfileReminder.next(
            accounts: accounts, reminded: remindedUnlinkedAccountIDs, showing: unlinkedNotice?.accountIdHex
        ) else { return }
        remindedUnlinkedAccountIDs.insert(id)
        raiseUnlinkedNotice(id)
    }

    private func raiseUnlinkedNotice(_ accountIdHex: String) {
        guard let showing = unlinkedNotice else {
            unlinkedNotice = UnlinkedNotice(accountIdHex: accountIdHex)
            return
        }
        guard showing.accountIdHex != accountIdHex, !queuedUnlinkedAccountIDs.contains(accountIdHex) else { return }
        queuedUnlinkedAccountIDs.append(accountIdHex)
    }

    /// The profile was removed, so a queued or showing notice for it is moot.
    func retireUnlinkedNotice(_ accountIdHex: String) {
        queuedUnlinkedAccountIDs.removeAll { $0 == accountIdHex }
        if unlinkedNotice?.accountIdHex == accountIdHex { unlinkedNoticeDismissed() }
    }

    /// The user answered the unlinked notice; raise the next one, if any.
    func unlinkedNoticeDismissed() {
        unlinkedNotice = nil
        guard !queuedUnlinkedAccountIDs.isEmpty else { return }
        // Raised after the closing alert's update, so SwiftUI presents it anew.
        Task { @MainActor in
            guard self.unlinkedNotice == nil, !self.queuedUnlinkedAccountIDs.isEmpty else { return }
            self.unlinkedNotice = UnlinkedNotice(accountIdHex: self.queuedUnlinkedAccountIDs.removeFirst())
        }
    }

    /// Discards this device's hidden device-group copy, publishes a fresh
    /// KeyPackage and opens Link to Another Device, ready for a new
    /// compared-code link. Keeps chats and keys. Returns a typed outcome so a
    /// succeeded reset whose KeyPackage rotation failed is never misreported as
    /// an unclear reset.
    @discardableResult
    func resetForRepair(using appState: AppState) async throws -> DeviceGroupResetResult {
        let scope = try actionScope(using: appState)
        // One lease and one account: the KeyPackage goes out for the profile
        // that was reset, even if the user switches profiles meanwhile.
        let (next, rotationError) = try await mutate(in: scope, using: appState) { marmot, account in
            let next = try await marmot.resetDeviceGroupForRepair(accountRef: account)
            do {
                try await self.calls.rotateKeyPackage(marmot, account)
                return (next, Error?.none)
            } catch {
                return (next, Error?.some(error))
            }
        }
        guard stillIn(scope, using: appState) else { return .success }
        // The reset stands even if publishing the KeyPackage fails; show it, then report.
        apply(next)
        await refresh(.devices, using: appState)
        if let rotationError {
            return .resetSucceededRotationFailed(UserFacingError.message(for: rotationError))
        }
        guard stillIn(scope, using: appState) else { return .success }
        present(.linkThisDevice)
        return .success
    }
}
