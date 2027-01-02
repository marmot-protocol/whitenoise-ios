import Foundation
import MarmotKit

/// Why MDK refused a device-group call: the code of `MarmotKitError.Refused`,
/// so the app can word it.
nonisolated struct DeviceGroupRefusal: Equatable {
    let reason: String

    init(reason: String) {
        self.reason = reason
    }

    init?(error: Error) {
        guard let error = error as? MarmotKitError, case .Refused(let code) = error else { return nil }
        self.reason = code
    }

    var isUnsupported: Bool {
        reason == "pairing_unsupported" || reason == "roster_unsupported"
    }

    var message: String {
        switch reason {
        case "pairing_unsupported", "roster_unsupported":
            L10n.string("Linking devices isn’t turned on in this build.")
        case "pairing_in_progress":
            L10n.string("This device is already linking. Finish or cancel that first.")
        case "no_link_in_progress":
            L10n.string("There’s no link in progress.")
        case "key_package_not_published":
            L10n.string("This device couldn’t publish its messaging key. Check your connection and try again.")
        case "unknown_prompt":
            L10n.string("This request is no longer active. Start linking again on the new device.")
        case "link_unavailable":
            L10n.string("This device can’t be linked right now. Make sure only one new device is asking to link.")
        case "device_already_linked":
            L10n.string("That device is already linked.")
        case "sign_in_rejected":
            L10n.string("This sign-in was marked as not you, so it can’t be linked.")
        case "too_many_devices":
            L10n.string("Your profile already has 20 devices. Remove one before linking another.")
        case "label_invalid", "label_too_long":
            L10n.string("Enter a shorter device name.")
        case "no_device_group":
            L10n.string("This device isn’t linked to any other devices.")
        case "not_trusted_device_group":
            L10n.string("This device isn’t linked to another device yet. Link another device in Settings → Devices first.")
        case "device_group_forbidden":
            L10n.string("This chat can’t be repaired from another device.")
        case "sender_not_tagged":
            L10n.string("Your linked devices aren’t ready for chat repair yet. Try again in a moment.")
        case "no_pending_sibling_recovery_grant":
            L10n.string("There’s no pending chat repair to confirm.")
        case "sibling_recovery_offer_expired":
            L10n.string("That chat repair offer expired. Start Repair from Another Device again.")
        case "sibling_recovery_baseline_ineligible":
            L10n.string("This chat changed while waiting for confirmation. Start Repair from Another Device again.")
        case "unknown_device":
            L10n.string("That device is no longer in your device list.")
        case "device_group_busy":
            L10n.string("Your devices are still syncing an earlier change. Try again in a moment.")
        case "this_device":
            L10n.string("To remove this device, sign out on it instead.")
        case "device_link_pending":
            L10n.string("That device hasn’t finished linking yet. Try again later.")
        case "roster_unavailable":
            L10n.string("Couldn’t read your device list.")
        case "key_packages_unreachable":
            L10n.string("Couldn’t reach your relays to check for sign-ins. Check your connection and try again.")
        case "sign_ins_unchecked":
            L10n.string("This device hasn’t finished checking for other sign-ins. Try again in a moment.")
        case "device_group_exists":
            L10n.string("This device is already linked to your other devices.")
        case "sign_in_unknown":
            L10n.string("That sign-in is no longer listed.")
        case "sign_in_answered":
            L10n.string("That sign-in was already answered.")
        case "sign_in_answered_elsewhere":
            L10n.string("That sign-in was answered on another device.")
        case "sign_in_unanswered":
            L10n.string("That sign-in hasn’t been answered on another device yet.")
        default:
            L10n.string("Something went wrong with your linked devices. Try again.")
        }
    }
}

/// Why a link ended, worded for either side.
nonisolated enum DeviceLinkEndPresentation {
    static func message(for reason: DeviceLinkEndReasonFfi) -> String {
        switch reason {
        case .cancelled:
            L10n.string("Linking was cancelled.")
        case .cancelledElsewhere:
            L10n.string("Linking was cancelled on the other device.")
        case .codesDiffer:
            L10n.string("The emoji didn’t match, so the devices weren’t linked.")
        case .verificationFailed:
            L10n.string("The devices couldn’t verify each other, so they weren’t linked. If this keeps happening, someone else may have your private key.")
        case .timedOut:
            L10n.string("Linking took too long and stopped. Try again with both devices open.")
        case .answeredElsewhere:
            L10n.string("Another of your devices answered this request. Continue on that device, or try again to approve on the intended device.")
        case .cannotLink:
            L10n.string("This profile’s device group needs a reset before new devices can join.")
        case .updateOtherDevice:
            L10n.string("Update White Noise on your other device first, then try linking again.")
        case .rejected:
            L10n.string("This sign-in was marked as not you, so it wasn’t linked.")
        case .linkFailed:
            L10n.string("Linking didn’t finish. Try again with both devices open.")
        }
    }
}

/// The new device's side of a link, from `DeviceLinkSnapshotFfi.newDevice`.
nonisolated enum NewDeviceLinkStep: Equatable {
    /// Nothing started yet, or the user is starting over after a finished link.
    case intro
    case waitingForAnswer
    case comparing([DeviceLinkEmojiFfi])
    case waitingForOtherDevice
    case joining
    case linked
    case ended(DeviceLinkEndReasonFfi)

    init(_ state: NewDeviceLinkStateFfi?) {
        switch state {
        case nil: self = .intro
        case .waitingForAnswer: self = .waitingForAnswer
        case .comparing(let code): self = .comparing(code)
        case .waitingForOtherDevice: self = .waitingForOtherDevice
        case .joining: self = .joining
        case .linked: self = .linked
        case .ended(let reason): self = .ended(reason)
        }
    }

    /// A link MDK is still running, which Cancel ends.
    var isInProgress: Bool {
        switch self {
        case .waitingForAnswer, .comparing, .waitingForOtherDevice, .joining: true
        case .intro, .linked, .ended: false
        }
    }

    var isFinished: Bool {
        switch self {
        case .linked, .ended: true
        default: false
        }
    }

    /// The step a freshly opened flow shows. A finished link from an earlier
    /// attempt is history, so the flow opens on the intro instead.
    static func opening(_ state: NewDeviceLinkStateFfi?) -> NewDeviceLinkStep {
        let step = NewDeviceLinkStep(state)
        return step.isFinished ? .intro : step
    }
}

/// What the device already signed in shows for one link request.
nonisolated enum DeviceLinkPromptPresentation {
    /// Whether the request still waits on this device, so it surfaces in the
    /// Chats banner and Devices screen (including ones MDK can't link yet,
    /// which explain why once opened).
    static func needsAttention(_ state: DeviceLinkPromptStateFfi) -> Bool {
        switch state {
        case .preparing, .comparing, .competingRequests, .rateLimited, .cannotLink, .updateNewDevice, .updateThisDevice, .tooManyDevices, .linking: true
        case .linked, .addedElsewhere, .ended: false
        }
    }

    /// Not Now is offered while the request still waits on this device's answer.
    static func canDecline(_ state: DeviceLinkPromptStateFfi) -> Bool {
        switch state {
        case .preparing, .comparing, .competingRequests, .rateLimited, .cannotLink, .updateNewDevice, .updateThisDevice, .tooManyDevices: true
        case .linking, .linked, .addedElsewhere, .ended: false
        }
    }

    static func isFinished(_ state: DeviceLinkPromptStateFfi) -> Bool {
        switch state {
        case .linked, .addedElsewhere, .ended: true
        default: false
        }
    }

    static func summary(_ state: DeviceLinkPromptStateFfi, now: Date = .now) -> String {
        switch state {
        case .preparing:
            L10n.string("Checking the new device…")
        case .comparing:
            L10n.string("Compare the emoji on both devices.")
        case .competingRequests:
            L10n.string("More than one device is asking to link at the same time. To keep your profile safe, none of them can be linked. Cancel on the new device and try again.")
        case .rateLimited(let retryAt):
            L10n.formatted(
                "Too many link requests. Try again %@.",
                DeviceTimePresentation.relative(unixSeconds: retryAt, now: now)
            )
        case .cannotLink:
            L10n.string("This device can’t be linked. This profile’s device group may need to be reset first.")
        case .updateNewDevice:
            L10n.string("Update White Noise on the new device first, then try linking again.")
        case .updateThisDevice:
            L10n.string("Update White Noise on this device first, then try linking again.")
        case .tooManyDevices:
            L10n.string("Your profile already has 20 devices. Remove one before linking another.")
        case .linking:
            L10n.string("Linking… Keep White Noise open on both devices.")
        case .linked:
            L10n.string("The new device is linked.")
        case .addedElsewhere(let deviceLabel, let addedByLabel):
            L10n.formatted(
                "%@ was added by %@.",
                LinkedDevicePresentation.name(label: deviceLabel),
                LinkedDevicePresentation.name(label: addedByLabel)
            )
        case .ended(let reason):
            DeviceLinkEndPresentation.message(for: reason)
        }
    }
}

/// Lists waiting link requests for the Chats banner and Devices screen.
nonisolated enum DeviceLinkPromptPolicy {
    /// Requests still waiting here, newest first, for the Devices screen and
    /// the Chats banner.
    static func pending(_ prompts: [DeviceLinkPromptFfi]) -> [DeviceLinkPromptFfi] {
        prompts.filter { DeviceLinkPromptPresentation.needsAttention($0.state) }.reversed()
    }
}

/// Tracks explicitly refused link requests in an in-memory rolling window so
/// repeated prompts escalate to a single warning banner only after the user
/// refused at least one request within the past hour and another distinct
/// refused or currently waiting request is present. Timed-out, cancelled, and
/// answered-elsewhere retries are not counted. This is a UI heuristic cleared
/// on relaunch, not durable MDK security state; durable prompt history belongs
/// in MDK.
nonisolated struct DeviceLinkRepeatedRequestTracker: Equatable, Sendable {
    static let windowSeconds: TimeInterval = 3_600
    static let warningThreshold = 2

    private(set) var refusedRequests: [String: Date] = [:]
    private(set) var approvedRequests: Set<String> = []

    /// End reasons that represent an explicit user refusal (emoji mismatch or
    /// rejected sign-in). Timeouts, cancellations, and requests answered by
    /// another linked device are ordinary retries and never count as refusals.
    static func isRefusal(_ reason: DeviceLinkEndReasonFfi) -> Bool {
        switch reason {
        case .codesDiffer, .rejected:
            true
        case .cancelled, .cancelledElsewhere, .timedOut, .answeredElsewhere,
             .verificationFailed, .cannotLink, .updateOtherDevice, .linkFailed:
            false
        }
    }

    mutating func recordRefused(promptID: String, at now: Date = .now) {
        recordRefused(promptIDs: [promptID], at: now)
    }

    mutating func recordRefused(promptIDs: [String], at now: Date = .now) {
        for promptID in promptIDs
        where !promptID.isEmpty && refusedRequests[promptID] == nil && !approvedRequests.contains(promptID) {
            refusedRequests[promptID] = now
        }
    }

    /// Approved requests are expected user-initiated links, not suspicious
    /// attempts, so remove them from the tracker and ignore stale snapshots
    /// that still list them.
    mutating func recordApproved(promptID: String) {
        approvedRequests.insert(promptID)
        refusedRequests.removeValue(forKey: promptID)
    }

    /// True when at least one request was explicitly refused within the past
    /// hour and at least two distinct requests exist across recent refusals
    /// and currently waiting prompts.
    func hasRepeatedRequests(waitingPromptIDs: [String] = [], at now: Date = .now) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.windowSeconds)
        let recentRefused = Set(
            refusedRequests.compactMap { promptID, recordedAt in
                recordedAt >= cutoff && !approvedRequests.contains(promptID) ? promptID : nil
            }
        )
        guard !recentRefused.isEmpty else { return false }
        let activeWaiting = Set(waitingPromptIDs.filter { !$0.isEmpty && !approvedRequests.contains($0) })
        return recentRefused.union(activeWaiting).count >= Self.warningThreshold
    }
}

/// The name a user gives the new device on the device that links it.
nonisolated enum DeviceLabelInput {
    /// MDK's limit, in UTF-8 bytes.
    static let maxBytes = 64

    /// The label to send, or nil while blank or too long.
    static func validated(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        return trimmed
    }

    static func isTooLong(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > maxBytes
    }
}

nonisolated enum LinkedDevicePresentation {
    static func name(label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.string("Unnamed device") : trimmed
    }

    /// A device nobody named reads as what it runs ("iOS · whitenoise"), as on the Mac.
    static func name(_ device: LinkedDeviceFfi) -> String {
        let trimmed = device.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if device.isThisDevice { return L10n.string("This device") }
        return clientLine(device) ?? name(label: "")
    }

    /// The device list's detail line: what it runs, unless that is already its name.
    static func detailClientLine(_ device: LinkedDeviceFfi) -> String? {
        let named = !device.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return named || device.isThisDevice ? clientLine(device) : nil
    }

    /// How far a newly linked device is through its chats, while some remain.
    /// On the device that approved the link, the count is chats it has added
    /// the new device to; on the new device, chats it has joined. MDK reports
    /// nothing once progress is unavailable, so neither does this.
    static func chatProgress(_ device: LinkedDeviceFfi, progress: [LinkChatProgressFfi]) -> String? {
        guard let entry = progress.first(where: { $0.slotIdHex == device.slotIdHex }),
              entry.remaining > 0, entry.total >= entry.remaining else { return nil }
        return chatProgressText(
            done: entry.total - entry.remaining,
            total: entry.total,
            onNewDevice: entry.onNewDevice,
            closed: entry.closed
        )
    }

    static func chatProgressText(
        done: UInt32,
        total: UInt32,
        onNewDevice: Bool,
        closed: UInt32 = 0
    ) -> String {
        let doneText = String(done)
        let totalText = String(total)
        let base = onNewDevice
            ? L10n.formatted("Joining chats: %1$@ of %2$@", doneText, totalText)
            : L10n.formatted("Adding to chats: %1$@ of %2$@", doneText, totalText)
        guard closed > 0 else { return base }
        let closedText = L10n.plural("%lld not ready yet", Int64(closed))
        return "\(base) · \(closedText)"
    }

    /// The active chat-sync progress to surface on the Chats list, preferring
    /// this device's own joining progress over an outgoing sibling add.
    static func activeChatProgress(
        in progress: [LinkChatProgressFfi]
    ) -> ChatSyncProgressBanner? {
        let active = progress.filter { $0.remaining > 0 && $0.total >= $0.remaining }
        guard let chosen = active.first(where: \.onNewDevice) ?? active.first else { return nil }
        return ChatSyncProgressBanner(
            done: chosen.total - chosen.remaining,
            total: chosen.total,
            onNewDevice: chosen.onNewDevice,
            closedChats: chosen.closed
        )
    }

    /// How many chats on the approving device stayed behind because they can't
    /// take a linked device yet, as reported in the new device's link progress.
    static func newDeviceClosedChats(in progress: [LinkChatProgressFfi]) -> UInt32 {
        progress.first(where: \.onNewDevice)?.closed ?? 0
    }

    /// Whether an empty active Chats list on a newly linked device should
    /// explain why older chats on the approving device haven't appeared yet.
    static func shouldShowLinkedEmptyChatsState(
        hasDeviceGroup: Bool,
        startedFresh: Bool,
        newDeviceStep: NewDeviceLinkStep
    ) -> Bool {
        hasDeviceGroup && !startedFresh && newDeviceStep == .linked
    }

    /// "iOS · whitenoise", or nil before the device has announced either.
    static func clientLine(_ device: LinkedDeviceFfi) -> String? {
        let parts = [device.platform, device.client]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func symbol(_ device: LinkedDeviceFfi) -> String {
        switch device.platform.lowercased() {
        case "ios", "ipados": "iphone"
        case "android": "smartphone"
        case "macos": "laptopcomputer"
        case "linux", "windows": "desktopcomputer"
        default: device.isThisDevice ? "iphone" : "rectangle.on.rectangle"
        }
    }

    /// A short status for the device list, or nil for an ordinary active device.
    static func status(_ device: LinkedDeviceFfi) -> String? {
        if device.removalPending { return L10n.string("Removing…") }
        switch device.status {
        case .leaving: return L10n.string("Signing out…")
        case .moved: return L10n.string("Moved to another device list")
        case .inactive: return L10n.string("Inactive")
        case .active: break
        }
        return device.inactive ? L10n.string("Not seen for 30 days") : nil
    }

    static func lastActive(_ device: LinkedDeviceFfi, now: Date = .now) -> String? {
        guard !device.isThisDevice else { return L10n.string("Active now") }
        guard let lastActiveAt = device.lastActiveAt else { return nil }
        return L10n.formatted(
            "Last active %@", DeviceTimePresentation.relative(unixSeconds: lastActiveAt, now: now)
        )
    }

    /// MDK's own "Inactive" mark without Keep: offer Keep and Remove.
    static func offersInactiveChoice(_ device: LinkedDeviceFfi) -> Bool {
        !device.isThisDevice && device.status == .inactive && !device.keepWhileInactive && !device.removalPending
    }

    static func canRemove(_ device: LinkedDeviceFfi) -> Bool {
        !device.isThisDevice && !device.removalPending && device.status != .leaving
    }

    static func chatCounts(closedToLinkedDevices: UInt32, leftoverChats: UInt32) -> [String] {
        var lines: [String] = []
        if closedToLinkedDevices > 0 {
            lines.append(L10n.plural("%lld chats can’t add your other devices.", Int64(closedToLinkedDevices)))
        }
        if leftoverChats > 0 {
            lines.append(L10n.plural(
                "%lld chats still include a device you removed. A chat admin can remove it.", Int64(leftoverChats)
            ))
        }
        return lines
    }
}

nonisolated enum UnrecognizedSignInPresentation {
    /// Maximum user-perceived characters shown for a sign-in's untrusted
    /// self-reported client claim.
    static let maxClientClaimCharacters = 32

    private static let firstStrongIsolate = "\u{2068}"
    private static let popDirectionalIsolate = "\u{2069}"

    /// New unknown sign-ins that require user attention outside the Devices
    /// screen: appeared after this device, still signed in, and waiting in
    /// MDK's `.prompt` state. Earlier sign-ins, signed-out slots, and ones
    /// answered `Not now` or answered elsewhere stay passive in Devices.
    static func reviewable(_ signIns: [UnrecognizedSignInFfi]) -> [UnrecognizedSignInFfi] {
        signIns.filter { !$0.beforeThisDevice && $0.signedIn && $0.state == .prompt }
    }

    /// Formats a sign-in's untrusted self-reported client name as a safe,
    /// bidi-isolated, length-capped string, or nil when nothing visible remains.
    static func clientClaim(_ raw: String) -> String? {
        guard let cleaned = ContentSanitizer.compactSingleLine(
            raw,
            maxLength: maxClientClaimCharacters + 1
        ) else { return nil }
        let filteredScalars = cleaned.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .privateUse, .surrogate, .unassigned, .control, .format,
                 .lineSeparator, .paragraphSeparator:
                return false
            default:
                return true
            }
        }
        let visible = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !visible.isEmpty else { return nil }
        let capped: String
        if visible.count > maxClientClaimCharacters {
            let trimmedPrefix = String(visible.prefix(maxClientClaimCharacters))
                .trimmingCharacters(in: .whitespaces)
            capped = trimmedPrefix + "…"
        } else {
            capped = visible
        }
        return "\(firstStrongIsolate)\(capped)\(popDirectionalIsolate)"
    }

    static func title(_ signIn: UnrecognizedSignInFfi) -> String {
        switch signIn.state {
        case .linkedElsewhere: return L10n.string("Linked on another device")
        case .rejectedElsewhere: return L10n.string("Marked as not you on another device")
        case .prompt, .notNow: break
        }
        if signIn.beforeThisDevice { return L10n.string("Signed in before this device") }
        return L10n.string("New sign-in")
    }

    /// Leads with the time, then frames any self-reported client name as an
    /// untrusted claim ("Says it’s: …"), then signed-out status if applicable.
    static func detail(_ signIn: UnrecognizedSignInFfi, now: Date = .now) -> String {
        var parts: [String] = []
        if signIn.beforeThisDevice {
            parts.append(L10n.formatted(
                "last seen %@", DeviceTimePresentation.relative(unixSeconds: signIn.lastSeenAt, now: now)
            ))
        } else {
            parts.append(L10n.formatted(
                "appeared %@", DeviceTimePresentation.relative(unixSeconds: signIn.appearedAt, now: now)
            ))
        }
        if let claim = clientClaim(signIn.client) {
            parts.append(L10n.formatted("Says it’s: %@", claim))
        }
        if !signIn.signedIn { parts.append(L10n.string("signed out")) }
        return parts.joined(separator: " · ")
    }

    static func otherPqKeyMessage(_ signIn: UnrecognizedSignInFfi) -> String? {
        guard signIn.otherPqKey else { return nil }
        return L10n.string(
            "Another device is using your account with a different quantum-safe key. Link it from this device, or your contacts will see a security warning."
        )
    }

    /// Dismiss only ends a sign-in another device already answered.
    static func answeredElsewhere(_ signIn: UnrecognizedSignInFfi) -> Bool {
        signIn.state == .linkedElsewhere || signIn.state == .rejectedElsewhere
    }

    /// "No, start fresh" applies before this device trusts a device group, to
    /// sign-ins found by its first check.
    static func offersStartFresh(signIns: [UnrecognizedSignInFfi], hasDeviceGroup: Bool, startedFresh: Bool) -> Bool {
        !hasDeviceGroup && !startedFresh && signIns.contains { $0.beforeThisDevice && $0.state == .prompt }
    }
}

/// Result state of an explicit `resetDeviceGroupForRepair` action.
nonisolated enum DeviceGroupResetResult: Equatable {
    case success
    case resetSucceededRotationFailed(String)
    case busy(String)
    case refused(DeviceGroupRefusal)
    case unclear(String)

    static func fromError(_ error: Error) -> DeviceGroupResetResult {
        if let refusal = DeviceGroupRefusal(error: error) {
            if refusal.reason == "device_group_busy" {
                return .busy(refusal.message)
            }
            return .refused(refusal)
        }
        return .unclear(
            UserFacingError.message(
                for: error,
                fallbackMessage: L10n.string("Couldn’t confirm whether the device group reset finished. Refresh Devices and try again.")
            )
        )
    }

    var message: String {
        switch self {
        case .success:
            L10n.string("This device’s hidden device group was reset. Link your devices again to sync.")
        case .resetSucceededRotationFailed(let detail):
            L10n.formatted(
                "This device’s hidden device group was reset, but publishing a fresh messaging key failed (%@). Try linking again once you’re online.",
                detail
            )
        case .busy(let message), .unclear(let message):
            message
        case .refused(let refusal):
            refusal.message
        }
    }
}

nonisolated enum CompromiseWarningPresentation {
    /// Stable per-item identity so each compromise reason is notified and
    /// surfaced in the one-time guidance sheet once even across refreshes.
    static func itemKey(_ item: CompromiseWarningItemFfi) -> String {
        let reasonTag: String
        switch item.reason {
        case .rejectedSignIn: reasonTag = "rejected_sign_in"
        case .foreignOwnSlotKeyPackage: reasonTag = "foreign_own_slot_key_package"
        }
        return "\(reasonTag):\(item.slotIdHex):\(item.occurredAt):\(item.keyPackageRefHex ?? "")"
    }

    static func detail(_ item: CompromiseWarningItemFfi, now: Date = .now) -> String {
        let when = DeviceTimePresentation.relative(unixSeconds: item.occurredAt, now: now)
        switch item.reason {
        case .rejectedSignIn:
            return L10n.formatted("A sign-in marked as not you, %@", when)
        case .foreignOwnSlotKeyPackage:
            return L10n.formatted("A messaging key this device didn’t make, %@", when)
        }
    }

    static var explainer: String {
        L10n.string(
            "Your key can sign in anywhere and can’t be changed or cancelled. White Noise keeps unknown devices out of your linked devices, but it can’t lock them out."
        )
    }

    static var stepsTitle: String {
        L10n.string("What to do")
    }

    static var steps: [String] {
        [
            L10n.string("1. Remove any device you don’t recognize."),
            L10n.string("2. If you use a signer app, open its connected apps and remove any you don’t recognize."),
            L10n.string("3. Move to a new account. Your contacts will need to add it."),
        ]
    }

    static var hideFootnote: String {
        L10n.string(
            "Hides this warning on this device only. It doesn’t remove a device, reject a sign-in, or change your key."
        )
    }
}

/// How loudly an account's sign-in and key-compromise state is announced
/// outside Settings → Devices. Time alone never escalates a sign-in.
nonisolated enum SignInAlertTier: Equatable, Sendable {
    case passive
    case review(count: Int)
    case compromise

    static func classify(
        signIns: [UnrecognizedSignInFfi],
        compromiseWarning: [CompromiseWarningItemFfi]
    ) -> SignInAlertTier {
        if !compromiseWarning.isEmpty {
            return .compromise
        }
        let reviewableCount = UnrecognizedSignInPresentation.reviewable(signIns).count
        if reviewableCount > 0 {
            return .review(count: reviewableCount)
        }
        return .passive
    }
}

/// Planned notification mutations for one account after reading its sign-ins
/// and compromise warnings.
nonisolated struct SignInAlertNotificationPlan: Equatable, Sendable {
    let reviewCount: Int?
    let reviewAlerts: Bool
    let withdrawReview: Bool
    let postCompromise: Bool
    let withdrawCompromise: Bool
    let activeReviewSlots: Set<String>
    let activeWarningKeys: Set<String>
}

nonisolated enum SignInAlertNotificationPlanner {
    static func plan(
        signIns: [UnrecognizedSignInFfi],
        compromiseWarning: [CompromiseWarningItemFfi],
        announcedSignIns: Set<String>,
        announcedWarnings: Set<String>,
        shownReviewCount: Int
    ) -> SignInAlertNotificationPlan {
        let reviewSlots = Set(UnrecognizedSignInPresentation.reviewable(signIns).map(\.slotIdHex))
        let newSignIns = reviewSlots.subtracting(announcedSignIns)
        let warningKeys = Set(compromiseWarning.map(CompromiseWarningPresentation.itemKey))
        let newWarnings = warningKeys.subtracting(announcedWarnings)

        let reviewCount: Int?
        if !newSignIns.isEmpty {
            reviewCount = reviewSlots.count
        } else if !reviewSlots.isEmpty && shownReviewCount > reviewSlots.count {
            reviewCount = reviewSlots.count
        } else {
            reviewCount = nil
        }

        return SignInAlertNotificationPlan(
            reviewCount: reviewCount,
            reviewAlerts: !newSignIns.isEmpty,
            withdrawReview: reviewSlots.isEmpty,
            postCompromise: !newWarnings.isEmpty,
            withdrawCompromise: warningKeys.isEmpty,
            activeReviewSlots: reviewSlots,
            activeWarningKeys: warningKeys
        )
    }
}

nonisolated enum DeviceTimePresentation {
    static func date(unixSeconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(Int64(clamping: unixSeconds)))
    }

    static func relative(unixSeconds: UInt64, now: Date = .now) -> String {
        let locale = AppLanguage.currentLocale
        let target = date(unixSeconds: unixSeconds)
        return RelativeDateLabel.text(for: target, relativeTo: now, locale: locale)
    }
}

/// Active post-link chat transfer progress shown on the Chats list.
nonisolated struct ChatSyncProgressBanner: Equatable {
    let done: UInt32
    let total: UInt32
    let onNewDevice: Bool
    let closedChats: UInt32
}

/// The one device item the Chats list shows above the chats, most urgent first.
nonisolated enum DeviceAttentionBanner: Equatable {
    case compromiseWarning
    case repeatedLinkRequests
    case linkRequest(promptID: String)
    case linkingThisDevice
    case otherProfileLinkRequest(OtherProfileLinkRequest)
    case unrecognizedSignIns(count: Int)
    case syncingChats(ChatSyncProgressBanner)
    case postLinkChatsNotice(closedChats: UInt32)

    static func select(
        compromiseWarningCount: Int,
        pendingPromptIDs: [String],
        presentedPromptID: String?,
        hasRepeatedLinkRequests: Bool = false,
        newDeviceStep: NewDeviceLinkStep,
        newDeviceFlowVisible: Bool,
        otherProfileRequest: OtherProfileLinkRequest? = nil,
        reviewableSignInCount: Int = 0,
        chatSyncProgress: ChatSyncProgressBanner? = nil,
        showsPostLinkChatsNotice: Bool = false,
        postLinkClosedChats: UInt32 = 0
    ) -> DeviceAttentionBanner? {
        if compromiseWarningCount > 0 { return .compromiseWarning }
        if let promptID = pendingPromptIDs.first(where: { $0 != presentedPromptID }) {
            return hasRepeatedLinkRequests ? .repeatedLinkRequests : .linkRequest(promptID: promptID)
        }
        if newDeviceStep.isInProgress, !newDeviceFlowVisible { return .linkingThisDevice }
        if let otherProfileRequest { return .otherProfileLinkRequest(otherProfileRequest) }
        if reviewableSignInCount > 0 { return .unrecognizedSignIns(count: reviewableSignInCount) }
        if let chatSyncProgress { return .syncingChats(chatSyncProgress) }
        if showsPostLinkChatsNotice { return .postLinkChatsNotice(closedChats: postLinkClosedChats) }
        return nil
    }
}

/// "Signed in on another device?" after setup: offered only on the device that
/// just finished setup in this launch, so it is the new one. An established
/// device's first sign-in check sees every other installation as earlier, and
/// would otherwise be pointed at the wrong side of the link.
nonisolated enum NewDeviceLinkOffer {
    static func shouldOffer(
        finishedSetupThisLaunch: Bool,
        dismissed: Bool,
        signIns: [UnrecognizedSignInFfi],
        hasDeviceGroup: Bool,
        startedFresh: Bool,
        newDeviceState: NewDeviceLinkStateFfi?
    ) -> Bool {
        finishedSetupThisLaunch && !dismissed && newDeviceState == nil
            && UnrecognizedSignInPresentation.offersStartFresh(
                signIns: signIns, hasDeviceGroup: hasDeviceGroup, startedFresh: startedFresh
            )
    }
}

nonisolated struct AccountDevicesBlockerRow: Identifiable, Equatable {
    let accountIdHex: String
    let displayName: String
    let isSelf: Bool
    let block: AccountDevicesBlockFfi

    var id: String { accountIdHex }
}

nonisolated enum AccountDevicesActivationPresentation {
    enum EnableOutcome: Equatable, Sendable {
        case confirmed
        case queued
        case awaitingConfirmation

        @MainActor var toast: Toast {
            switch self {
            case .confirmed:
                return .success(
                    L10n.string("Linked devices turned on"),
                    message: L10n.string("Members’ linked devices can now join this chat.")
                )
            case .queued:
                return .warning(
                    L10n.string("Linked devices pending"),
                    message: L10n.string("Saved and waiting to send. Linked devices can join once the update is confirmed.")
                )
            case .awaitingConfirmation:
                return .warning(
                    L10n.string("Linked devices pending"),
                    message: L10n.string("Delivery confirmation is pending. Linked devices can join once the update is confirmed.")
                )
            }
        }
    }

    /// Resolves the user-facing outcome after `enableAccountDevices` returns.
    /// Linked devices are reported as enabled only once MDK confirms the commit
    /// in group state (`refreshedActivation == .alreadyEnabled`). A missing,
    /// failed, or non-`.alreadyEnabled` refresh—even after `.published`—must
    /// report a pending outcome rather than claiming linked devices can join.
    static func enableOutcome(
        disposition: SendAcceptDispositionFfi,
        refreshedActivation: AccountDevicesActivationFfi?
    ) -> EnableOutcome {
        if refreshedActivation == .alreadyEnabled {
            return .confirmed
        }
        switch disposition {
        case .acceptedPending:
            return .queued
        case .published, .completionUnknown:
            return .awaitingConfirmation
        }
    }

    /// Why MDK refused to turn it on. Group details offers the action only on
    /// `eligible`, so this words a refusal that raced a membership change.
    static func blocker(_ activation: AccountDevicesActivationFfi) -> String? {
        switch activation {
        case .eligible, .alreadyEnabled: nil
        case .notAdmin: L10n.string("Only admins can let members’ linked devices join this chat.")
        case .legacyGroup: L10n.string("This chat is too old to add linked devices.")
        case .membersNeedUpdate: L10n.string("Some members need to update White Noise first.")
        case .devicesNeedReplacement:
            L10n.string("A member’s device needs to leave and be added again first.")
        case .deviceLimitExceeded: L10n.string("A member has too many devices in this chat.")
        }
    }

    static func statusTitle(for activation: AccountDevicesActivationFfi) -> String {
        switch activation {
        case .eligible, .notAdmin: L10n.string("Turning On Automatically")
        case .alreadyEnabled: L10n.string("Linked Devices")
        case .membersNeedUpdate: L10n.string("Waiting on App Updates")
        case .devicesNeedReplacement: L10n.string("A Device Needs to Rejoin")
        case .deviceLimitExceeded: L10n.string("Device Limit Reached")
        case .legacyGroup: L10n.string("Linked Devices Unavailable")
        }
    }

    static func statusDetail(for activation: AccountDevicesActivationFfi, isDirectMessage: Bool) -> String {
        switch activation {
        case .eligible, .notAdmin:
            return isDirectMessage
                ? L10n.string("Both of you updated. Linked devices will turn on automatically soon.")
                : L10n.string("Everyone’s app is ready. Linked devices will turn on automatically soon.")
        case .alreadyEnabled:
            return isDirectMessage
                ? L10n.string("Your linked devices can join this chat.")
                : L10n.string("Members can add their other devices to this chat.")
        case .membersNeedUpdate:
            return isDirectMessage
                ? L10n.string("Both of you need an updated version of White Noise before linked devices can turn on.")
                : L10n.string("Some members need to update White Noise before linked devices can turn on.")
        case .devicesNeedReplacement:
            return L10n.string("A device in this chat needs to leave and be added again before linked devices can turn on.")
        case .deviceLimitExceeded:
            return L10n.string("A member has reached the device limit in this chat. Removing an extra device will allow linked devices to turn on.")
        case .legacyGroup:
            return L10n.string("This older chat can’t use linked devices. Start a new chat with updated contacts to sync across devices.")
        }
    }

    static func ownAccountMessage(for block: AccountDevicesBlockFfi) -> String {
        switch block {
        case .needsUpdate:
            return L10n.string("One of your devices needs to update White Noise.")
        case .needsReplacement:
            return L10n.string("One of your devices needs to leave this chat and be added again.")
        case .deviceLimitExceeded:
            return L10n.string("Your account has too many devices in this chat. Remove an unused device in Settings → Devices.")
        }
    }

    static func memberBlockReason(for block: AccountDevicesBlockFfi) -> String {
        switch block {
        case .needsUpdate: L10n.string("Needs to update White Noise")
        case .needsReplacement: L10n.string("A device needs to rejoin")
        case .deviceLimitExceeded: L10n.string("Too many devices in this chat")
        }
    }

    /// Orders blocking accounts for an active admin: this account first when
    /// present, then remaining accounts alphabetically by display name.
    static func orderedBlockers(
        _ blockers: [AccountDevicesBlockerFfi],
        myAccountIdHex: String?,
        resolveName: (String) -> String
    ) -> [AccountDevicesBlockerRow] {
        let rows = blockers.map { blocker in
            let isSelf = myAccountIdHex.map { $0.caseInsensitiveCompare(blocker.accountIdHex) == .orderedSame } ?? false
            return AccountDevicesBlockerRow(
                accountIdHex: blocker.accountIdHex,
                displayName: resolveName(blocker.accountIdHex),
                isSelf: isSelf,
                block: blocker.block
            )
        }
        return rows.sorted { lhs, rhs in
            isBlockerOrderedBefore(
                lhs: (lhs.accountIdHex, lhs.displayName, lhs.isSelf),
                rhs: (rhs.accountIdHex, rhs.displayName, rhs.isSelf)
            )
        }
    }

    /// Canonical sort order for admin-only blocker lists: this account first,
    /// then alphabetically by resolved name, then by hex ID.
    static func isBlockerOrderedBefore(
        lhs: (accountIdHex: String, displayName: String, isSelf: Bool),
        rhs: (accountIdHex: String, displayName: String, isSelf: Bool)
    ) -> Bool {
        if lhs.isSelf != rhs.isSelf { return lhs.isSelf }
        let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.accountIdHex < rhs.accountIdHex
    }

    static func errorMessage(for error: Error) -> String {
        guard let marmotError = error as? MarmotKitError else {
            return UserFacingError.message(for: error)
        }
        switch marmotError {
        case .AccountDevicesActivationRefused(_, let reason):
            return blocker(reason)
                ?? L10n.string("Linked devices can’t be turned on for this chat right now.")
        case .NotGroupAdmin:
            return L10n.string("Only admins can manage group members.")
        case .GroupDisbanding:
            return GroupManagementPresentation.disbandingComposerMessage
        default:
            return UserFacingError.message(for: marmotError)
        }
    }
}

/// Grouping and wording for `chatsClosedToLinkedDevices` in Settings → Devices.
nonisolated enum ClosedLinkedDeviceChatBucket: Int, CaseIterable, Identifiable {
    case turningOnAutomatically
    case waitingOnMembers
    case deviceLimitReached
    case cannotSync

    var id: Int { rawValue }

    var header: String {
        switch self {
        case .turningOnAutomatically: L10n.string("Turning On Automatically")
        case .waitingOnMembers: L10n.string("Waiting on Member Updates")
        case .deviceLimitReached: L10n.string("Device Limit Reached")
        case .cannotSync: L10n.string("Can’t Add Linked Devices")
        }
    }

    var footer: String {
        switch self {
        case .turningOnAutomatically:
            return L10n.string("Everyone in these chats has updated. Linked devices will turn on automatically soon.")
        case .waitingOnMembers:
            return L10n.string("Open a chat’s details to check its status. Admins can see which members still need to update.")
        case .deviceLimitReached:
            return L10n.string("These chats already hold your account’s maximum of 20 devices. Remove an unused device to free a slot.")
        case .cannotSync:
            return L10n.string("Older chats or chats without compatible relays can’t add linked devices. Start a new chat to sync across devices.")
        }
    }
}

nonisolated struct ClosedLinkedDeviceChatRow: Identifiable, Equatable {
    let groupIdHex: String
    let title: String
    let isArchived: Bool
    let reason: ChatClosedToLinkedDevicesReasonFfi
    let activation: AccountDevicesActivationFfi
    let bucket: ClosedLinkedDeviceChatBucket
    let subtitle: String

    var id: String { groupIdHex }
    var canTurnOnDirectly: Bool { reason == .accountDevicesOff && activation == .eligible }
}

nonisolated struct ClosedLinkedDeviceChatSection: Identifiable, Equatable {
    let bucket: ClosedLinkedDeviceChatBucket
    let rows: [ClosedLinkedDeviceChatRow]

    var id: ClosedLinkedDeviceChatBucket { bucket }
}

nonisolated enum ClosedLinkedDeviceChatPresentation {
    static func bucket(for chat: ChatClosedToLinkedDevicesFfi) -> ClosedLinkedDeviceChatBucket {
        switch chat.reason {
        case .deviceLimitReached:
            return .deviceLimitReached
        case .chatRelays:
            return .cannotSync
        case .accountDevicesOff:
            switch chat.activation {
            case .eligible, .notAdmin:
                return .turningOnAutomatically
            case .membersNeedUpdate, .devicesNeedReplacement, .deviceLimitExceeded:
                return .waitingOnMembers
            case .legacyGroup, .alreadyEnabled:
                return .cannotSync
            }
        }
    }

    static func subtitle(for chat: ChatClosedToLinkedDevicesFfi) -> String {
        switch chat.reason {
        case .deviceLimitReached:
            return L10n.string("20-device limit reached")
        case .chatRelays:
            return L10n.string("No compatible chat relays")
        case .accountDevicesOff:
            switch chat.activation {
            case .eligible, .notAdmin:
                return L10n.string("Turning on automatically")
            case .membersNeedUpdate:
                return L10n.string("Members need to update White Noise")
            case .devicesNeedReplacement:
                return L10n.string("A device needs to rejoin")
            case .deviceLimitExceeded:
                return L10n.string("A member reached the device limit")
            case .legacyGroup:
                return L10n.string("Older chat format")
            case .alreadyEnabled:
                return L10n.string("Can’t add linked devices")
            }
        }
    }

    static func turningOnCount(in chats: [ChatClosedToLinkedDevicesFfi]) -> Int {
        chats.count { bucket(for: $0) == .turningOnAutomatically }
    }

    /// Resolves presented chat titles and archived flags from MDK's presented
    /// chat-list rows, applying local contact nicknames for direct chats.
    @MainActor
    static func chatMetadata(
        from rows: [PresentedChatRowFfi],
        nicknameForAccount: (String) -> String?
    ) -> (titlesByGroupId: [String: String], archivedGroupIds: Set<String>) {
        var titles: [String: String] = [:]
        var archived: Set<String> = []
        for prepared in rows {
            let nickname = prepared.row.conversationKind == .direct
                ? prepared.presentation.peerId.flatMap(nicknameForAccount)
                : nil
            let display = SelectedChatPresentation.display(
                prepared.presentation,
                row: prepared.row,
                nickname: nickname
            )
            titles[prepared.row.groupIdHex] = display.title
            if prepared.row.archived {
                archived.insert(prepared.row.groupIdHex)
            }
        }
        return (titles, archived)
    }

    static func sections(
        from chats: [ChatClosedToLinkedDevicesFfi],
        titlesByGroupId: [String: String],
        archivedGroupIds: Set<String> = []
    ) -> [ClosedLinkedDeviceChatSection] {
        var grouped: [ClosedLinkedDeviceChatBucket: [ClosedLinkedDeviceChatRow]] = [:]
        for chat in chats {
            let bucket = bucket(for: chat)
            let rawTitle = titlesByGroupId[chat.groupIdHex]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? L10n.string("Chat")
            let row = ClosedLinkedDeviceChatRow(
                groupIdHex: chat.groupIdHex,
                title: title,
                isArchived: archivedGroupIds.contains(chat.groupIdHex),
                reason: chat.reason,
                activation: chat.activation,
                bucket: bucket,
                subtitle: subtitle(for: chat)
            )
            grouped[bucket, default: []].append(row)
        }

        return ClosedLinkedDeviceChatBucket.allCases.compactMap { bucket in
            guard let rows = grouped[bucket], !rows.isEmpty else { return nil }
            let sorted = rows.sorted { lhs, rhs in
                let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                return lhs.groupIdHex < rhs.groupIdHex
            }
            return ClosedLinkedDeviceChatSection(bucket: bucket, rows: sorted)
        }
    }
}

/// A link request waiting for one of this device's other signed-in profiles.
nonisolated struct OtherProfileLinkRequest: Identifiable, Equatable {
    let accountIdHex: String
    let accountRef: String
    let promptID: String
    var id: String { "\(accountIdHex):\(promptID)" }

    /// The first request, in the account list's order, still waiting and not
    /// put away. Comparing the emoji needs that profile active, so these are
    /// offered as a switch rather than presented.
    static func first(
        accounts: [(accountIdHex: String, accountRef: String)],
        prompts: [String: [DeviceLinkPromptFfi]],
        dismissedPromptIDs: Set<String>
    ) -> OtherProfileLinkRequest? {
        for account in accounts {
            let waiting = DeviceLinkPromptPolicy.pending(prompts[account.accountIdHex] ?? [])
            if let prompt = waiting.first(where: { !dismissedPromptIDs.contains($0.promptId) }) {
                return OtherProfileLinkRequest(
                    accountIdHex: account.accountIdHex, accountRef: account.accountRef, promptID: prompt.promptId
                )
            }
        }
        return nil
    }
}

/// This device moving to another device list: linking it while it already has
/// one. MDK keeps the old list until the move is Made.
nonisolated enum DeviceGroupMovePresentation {
    static func title(_ state: DeviceGroupMoveStateFfi) -> String {
        switch state {
        case .waitingForWelcome: L10n.string("Waiting to join your other device’s list")
        case .joining: L10n.string("Joining your other device’s list")
        case .made: L10n.string("Moved to your other device’s list")
        case .failed: L10n.string("Couldn’t move to your other device’s list")
        }
    }

    /// Devices left in the old list that MDK recognizes. Each one links from
    /// its own side, as only a new device can start a link.
    static func siblings(_ move: DeviceGroupMoveViewFfi) -> [DeviceGroupMoveSiblingFfi] {
        move.oldSiblings.filter(\.questionSuppressed)
    }

    static func siblingMessage(_ sibling: DeviceGroupMoveSiblingFfi) -> String {
        L10n.formatted(
            "%@ is still in your old device list. Link it from that device.",
            LinkedDevicePresentation.name(label: sibling.label)
        )
    }

    /// Moving while a link this device approved is still joining can end that
    /// link and skip its chat additions, so MDK advises finishing it first.
    static func warnsAboutPendingLink(hasDeviceGroup: Bool, prompts: [DeviceLinkPromptFfi]) -> Bool {
        hasDeviceGroup && prompts.contains { $0.state == .linking }
    }
}

/// Raises the unlinked notice again after a relaunch for a profile the user
/// put off removing, once per launch each, as the Mac does.
nonisolated enum UnlinkedProfileReminder {
    static func next(
        accounts: [AccountSummaryFfi],
        reminded: Set<String>,
        showing: String?
    ) -> String? {
        guard showing == nil else { return nil }
        return accounts.first { $0.unlinked && $0.signedOut && !reminded.contains($0.accountIdHex) }?.accountIdHex
    }
}
