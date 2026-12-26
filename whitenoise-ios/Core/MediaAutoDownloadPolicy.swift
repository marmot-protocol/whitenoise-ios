import Foundation
import Network
import MarmotKit
import Synchronization

/// The kinds of media a bubble can carry. Each call site already knows its
/// own type (image bubble → `.image`, voice bubble → `.audio`), so the gate
/// is passed the literal type rather than re-deriving it from MIME.
nonisolated enum MediaAutoDownloadType: String, CaseIterable {
    case image
    case audio
    case video
    case document
}

/// The network conditions an auto-download decision is made against. A live
/// connection can match several at once (cellular that is also constrained);
/// the decision applies the most-restrictive matching rule. Mirrors the
/// Android client's matrix, minus its roaming row — this platform exposes no
/// public roaming signal, so the constrained/expensive flags stand in as the
/// "user is paying for data" condition.
nonisolated enum MediaAutoDownloadNetwork: String, CaseIterable {
    case wifi
    case mobile
    case metered

    /// Pure mapping from a live path's flags to every condition it matches.
    /// Wi-Fi that is expensive (a personal hotspot) counts as metered, as
    /// does any connection in Low Data Mode (`isConstrained`). Cellular is
    /// NOT automatically metered — the system flags all cellular as
    /// expensive, and stacking metered onto every mobile connection would
    /// make the mobile row meaningless. Empty means no/unknown connection,
    /// which `shouldAutoDownload` treats as "do not auto-download".
    static func matching(
        usesWifi: Bool,
        usesCellular: Bool,
        isExpensive: Bool,
        isConstrained: Bool
    ) -> Set<MediaAutoDownloadNetwork> {
        var networks: Set<MediaAutoDownloadNetwork> = []
        if usesWifi {
            networks.insert(.wifi)
            if isExpensive { networks.insert(.metered) }
        }
        if usesCellular {
            networks.insert(.mobile)
        }
        if isConstrained { networks.insert(.metered) }
        return networks
    }
}

/// The user-facing choice for one media type. The settings surface offers a
/// per-type level rather than raw matrix cells; each level projects onto a
/// canonical set of enabled networks. Wi-Fi-only deliberately excludes
/// metered connections (hotspots, Low Data Mode) — the level in between
/// exists to save data, and those are exactly the connections asking for it.
nonisolated enum MediaAutoDownloadLevel: CaseIterable, Equatable {
    case never
    case wifiOnly
    case wifiAndCellular

    var enabledNetworks: Set<MediaAutoDownloadNetwork> {
        switch self {
        case .never: return []
        case .wifiOnly: return [.wifi]
        case .wifiAndCellular: return [.wifi, .mobile, .metered]
        }
    }

    var autoFetchNetworkRule: AutoFetchNetworkRuleFfi {
        switch self {
        case .never: return .never
        case .wifiOnly: return .unmeteredOnly
        case .wifiAndCellular: return .always
        }
    }
}

/// Pure, immutable per-type × per-network auto-download matrix. Holds only
/// the set of enabled `(type, network)` cells; everything else is derived.
/// Decision semantics and serialization mirror the Android client so the
/// same stored preference means the same behavior on both platforms.
nonisolated struct MediaAutoDownloadMatrix: Equatable {
    private var enabled: Set<Cell>

    struct Cell: Hashable {
        let type: MediaAutoDownloadType
        let network: MediaAutoDownloadNetwork
    }

    init(enabled: Set<Cell>) {
        self.enabled = enabled
    }

    func isEnabled(_ type: MediaAutoDownloadType, on network: MediaAutoDownloadNetwork) -> Bool {
        enabled.contains(Cell(type: type, network: network))
    }

    func toggling(_ type: MediaAutoDownloadType, on network: MediaAutoDownloadNetwork, to on: Bool) -> Self {
        var next = enabled
        if on {
            next.insert(Cell(type: type, network: network))
        } else {
            next.remove(Cell(type: type, network: network))
        }
        return Self(enabled: next)
    }

    /// Snaps a type's cells to its user-facing level. Mobile-enabled means
    /// everywhere; otherwise Wi-Fi-enabled means Wi-Fi-only — so matrices
    /// written by an older per-cell surface still read as a sensible level.
    func level(for type: MediaAutoDownloadType) -> MediaAutoDownloadLevel {
        if isEnabled(type, on: .mobile) { return .wifiAndCellular }
        if isEnabled(type, on: .wifi) { return .wifiOnly }
        return .never
    }

    /// Replaces every cell for `type` with the level's canonical networks.
    func setting(_ type: MediaAutoDownloadType, to level: MediaAutoDownloadLevel) -> Self {
        var next = enabled.filter { $0.type != type }
        for network in level.enabledNetworks {
            next.insert(Cell(type: type, network: network))
        }
        return Self(enabled: next)
    }

    /// Most-restrictive decision: auto-download `type` only when
    /// `activeNetworks` is non-empty AND the type is enabled for every
    /// network the live connection matches — if metered is OFF for a type,
    /// that wins over Wi-Fi being ON. Empty (unknown/offline) is
    /// conservative: no auto-download.
    func shouldAutoDownload(
        _ type: MediaAutoDownloadType,
        activeNetworks: Set<MediaAutoDownloadNetwork>
    ) -> Bool {
        guard !activeNetworks.isEmpty else { return false }
        return activeNetworks.allSatisfy { isEnabled(type, on: $0) }
    }

    /// Flat, order-stable `type:network` CSV — the same wire format the
    /// Android client persists, so the preference is portable in meaning.
    func toPreference() -> String {
        MediaAutoDownloadType.allCases.flatMap { type in
            MediaAutoDownloadNetwork.allCases.compactMap { network in
                isEnabled(type, on: network) ? "\(type.rawValue):\(network.rawValue)" : nil
            }
        }
        .joined(separator: ",")
    }

    static func fromPreference(_ raw: String?) -> Self? {
        guard let raw else { return nil }
        var cells: Set<Cell> = []
        for pair in raw.split(separator: ",") {
            let parts = pair.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  let type = MediaAutoDownloadType(rawValue: String(parts[0])),
                  let network = MediaAutoDownloadNetwork(rawValue: String(parts[1]))
            else { continue }
            cells.insert(Cell(type: type, network: network))
        }
        return Self(enabled: cells)
    }

    /// Reference-messenger defaults: photos and audio download everywhere,
    /// video and files only on unmetered Wi-Fi.
    static let defaultMatrix = Self(enabled: [])
        .setting(.image, to: .wifiAndCellular)
        .setting(.audio, to: .wifiAndCellular)
        .setting(.video, to: .wifiOnly)
        .setting(.document, to: .wifiOnly)
}

/// Persistence + live-network resolution for the matrix. Device-scoped like
/// the send-quality preference — download policy is a property of the device
/// and its connection.
@MainActor
@Observable
final class MediaAutoDownloadStore {
    static let shared = MediaAutoDownloadStore(onPolicyChange: { AttachmentPolicyBridge.shared.policyDidChange() })
    static let storageKey = "media.autoDownloadMatrix"
    /// Posted on the offline→online transition — the app's cue to run the
    /// same relay catch-up it runs on foreground activation.
    static let connectivityRestored = Notification.Name("MediaAutoDownloadStore.connectivityRestored")

    private(set) var matrix: MediaAutoDownloadMatrix
    private(set) var connectivity = MediaConnectivityState()
    var activeNetworks: Set<MediaAutoDownloadNetwork> { connectivity.activeNetworks }
    /// Raw path satisfaction — distinct from `activeNetworks`, which is empty
    /// both when offline and on interface types the matrix doesn't model.
    var isOnline: Bool { connectivity.isOnline }
    private(set) var permissionRevision: UInt64 = 0
    private var baseAttachmentPolicyRevision: String
    private let defaults: UserDefaults
    private let lockdownMode: LockdownModeStore
    private let externalContactsSyncNeeded: @MainActor () -> Bool
    private let onPolicyChange: @MainActor () -> Void
    private let monitor = NWPathMonitor()
    private var accountIdHex: String?

    var isLockdownModeEnabled: Bool { lockdownMode.isEnabled }
    var isRestrictedByLockdownMode: Bool { lockdownMode.attachmentScope == .off }
    var lockdownAttachmentScope: MediaAutoLoadScope { lockdownMode.attachmentScope }
    var needsMDKTrustedSendersSync: Bool {
        lockdownMode.avatarScope == .contacts
            || lockdownMode.attachmentScope == .contacts
    }
    var needsContactsSync: Bool {
        needsMDKTrustedSendersSync || externalContactsSyncNeeded()
    }

    func cachedLockdownContacts(forAccountIdHex accountIdHex: String) -> Set<String>? {
        lockdownMode.cachedContacts(forAccount: accountIdHex)
    }

    func updateLockdownContacts(_ contacts: Set<String>, forAccountIdHex accountIdHex: String, accountLabel: String?) {
        lockdownMode.updateContacts(contacts, forAccountIdHex: accountIdHex, accountLabel: accountLabel)
    }

    /// The matrix is an account-scoped preference; the bare key holds the
    /// pre-account default and the no-account fallback.
    static func storageKey(accountIdHex: String?) -> String {
        guard let accountIdHex, !accountIdHex.isEmpty else { return storageKey }
        return "\(storageKey):\(accountIdHex)"
    }

    /// Reloads the matrix for the account whose preference should govern.
    func setActiveAccount(_ accountIdHex: String?) {
        guard self.accountIdHex != accountIdHex else { return }
        self.accountIdHex = accountIdHex
        let nextMatrix = MediaAutoDownloadMatrix.fromPreference(
            defaults.string(forKey: Self.storageKey(accountIdHex: accountIdHex))
        ) ?? .defaultMatrix
        if matrix != nextMatrix {
            matrix = nextMatrix
            updateAttachmentPolicyRevision()
        }
    }

    init(
        defaults: UserDefaults = .standard,
        lockdownMode: LockdownModeStore? = nil,
        externalContactsSyncNeeded: (@MainActor () -> Bool)? = nil,
        onPolicyChange: @escaping @MainActor () -> Void = {}
    ) {
        self.defaults = defaults
        self.lockdownMode = lockdownMode ?? .shared
        self.externalContactsSyncNeeded = externalContactsSyncNeeded ?? {
            LinkPreviewSettingsStore.shared.scope == .contacts
                || RemoteGIFLoadingStore.shared.scope == .contacts
        }
        self.onPolicyChange = onPolicyChange
        let initialMatrix = MediaAutoDownloadMatrix.fromPreference(defaults.string(forKey: Self.storageKey))
            ?? .defaultMatrix
        self.matrix = initialMatrix
        let initialRevision = Self.makeAttachmentPolicyRevision(
            matrix: initialMatrix,
            activeNetworks: [],
            permissionRevision: 0
        )
        self.baseAttachmentPolicyRevision = initialRevision
        let generations = Mutex<UInt64>(0)
        monitor.pathUpdateHandler = { [weak self] path in
            let generation = generations.withLock { value in
                value &+= 1
                return value
            }
            let reading = MediaConnectivityState.Reading(
                generation: generation,
                satisfied: path.status == .satisfied,
                networks: MediaAutoDownloadNetwork.matching(
                    usesWifi: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
                    usesCellular: path.usesInterfaceType(.cellular),
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained
                )
            )
            Task { @MainActor [weak self] in
                self?.apply(reading)
            }
        }
        monitor.start(queue: DispatchQueue(label: "media.autodownload.path"))
    }

    func apply(_ reading: MediaConnectivityState.Reading) {
        switch connectivity.apply(reading) {
        case .stale, .unchanged:
            return
        case .applied:
            break
        case .restored:
            NotificationCenter.default.post(name: Self.connectivityRestored, object: nil)
        }
        updateAttachmentPolicyRevision()
        onPolicyChange()
    }

    func setLevel(_ level: MediaAutoDownloadLevel, for type: MediaAutoDownloadType) {
        let nextMatrix = matrix.setting(type, to: level)
        if matrix != nextMatrix {
            matrix = nextMatrix
            updateAttachmentPolicyRevision()
        }
        HostSettingsSaveTiming.measure { defaults.set(matrix.toPreference(), forKey: Self.storageKey(accountIdHex: accountIdHex)) }
        self.onPolicyChange()
    }

    func resetToDefaults() {
        if matrix != .defaultMatrix {
            matrix = .defaultMatrix
            updateAttachmentPolicyRevision()
        }
        HostSettingsSaveTiming.measure { defaults.removeObject(forKey: Self.storageKey(accountIdHex: accountIdHex)) }
        self.onPolicyChange()
    }

    private static func makeAttachmentPolicyRevision(
        matrix: MediaAutoDownloadMatrix,
        activeNetworks: Set<MediaAutoDownloadNetwork>,
        permissionRevision: UInt64
    ) -> String {
        "\(matrix.toPreference())/\(activeNetworks.map(\.rawValue).sorted().joined(separator: ","))/\(permissionRevision)"
    }

    private func updateAttachmentPolicyRevision() {
        let next = Self.makeAttachmentPolicyRevision(
            matrix: matrix,
            activeNetworks: activeNetworks,
            permissionRevision: permissionRevision
        )
        if baseAttachmentPolicyRevision != next {
            baseAttachmentPolicyRevision = next
        }
    }

    var attachmentPolicyRevision: String {
        let scopeSuffix = "/scope:\(lockdownMode.avatarScope.rawValue):\(lockdownMode.attachmentScope.rawValue):\(lockdownMode.contactsRevision)"
        return baseAttachmentPolicyRevision + scopeSuffix
    }

    /// The revision a chat's views key automatic loads on. Accepting an invite
    /// changes it, so the loads the invite held back run then.
    func attachmentPolicyRevision(allowingAutomaticLoads allowed: Bool) -> String {
        allowed ? attachmentPolicyRevision : attachmentPolicyRevision + "/held"
    }

    func didApplyAttachmentPermission() {
        permissionRevision &+= 1
        updateAttachmentPolicyRevision()
    }

    func attachmentPermission(accountID: String) -> AttachmentAutomaticPermissionFfi {
        if isRestrictedByLockdownMode {
            return AttachmentAutomaticPermissionFfi(
                images: false,
                videos: false,
                audio: false,
                files: false
            )
        }
        let preference = MediaAutoDownloadMatrix.fromPreference(
            defaults.string(forKey: Self.storageKey(accountIdHex: accountID))) ?? .defaultMatrix
        return AttachmentAutomaticPermissionFfi(
            images: preference.shouldAutoDownload(.image, activeNetworks: activeNetworks),
            videos: preference.shouldAutoDownload(.video, activeNetworks: activeNetworks),
            audio: preference.shouldAutoDownload(.audio, activeNetworks: activeNetworks),
            files: preference.shouldAutoDownload(.document, activeNetworks: activeNetworks))
    }

    var runtimeNetworkClass: RuntimeNetworkClassFfi {
        if lockdownMode.avatarScope == .off && lockdownMode.attachmentScope == .off { return .restricted }
        guard let latest = connectivity.latest else { return .unknown }
        guard latest.satisfied else { return .offline }
        if latest.networks == [.wifi] { return .unmetered }
        if !latest.networks.isEmpty { return .metered }
        return .unknown
    }

    private static let lockdownBaselinePrefix = "media.lockdownFetchBaseline:"

    static func lockdownBaselineKey(accountIdHex: String) -> String {
        "\(lockdownBaselinePrefix)\(accountIdHex.lowercased())"
    }

    /// Forgets a removed profile's download choices.
    static func clear(accountIdHex: String, defaults: UserDefaults) {
        guard !accountIdHex.isEmpty else { return }
        defaults.removeObject(forKey: storageKey(accountIdHex: accountIdHex))
        defaults.removeObject(forKey: lockdownBaselineKey(accountIdHex: accountIdHex))
    }

    func clearAllLockdownBaselines() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.lockdownBaselinePrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    private struct LockdownFetchBaseline: Equatable {
        let remoteAvatars: AutoFetchNetworkRuleFfi
        let senderAudience: AutoFetchSenderAudienceFfi
        let hostPolicy: AutoFetchHostPolicyFfi

        var encoded: String {
            "\(Self.encode(remoteAvatars))|\(Self.encode(senderAudience))|\(Self.encode(hostPolicy))"
        }

        static func decode(_ raw: String?) -> Self? {
            guard let raw else { return nil }
            let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let avatars = decodeRule(String(parts[0])),
                  let audience = decodeAudience(String(parts[1])),
                  let host = decodeHost(String(parts[2]))
            else { return nil }
            return Self(remoteAvatars: avatars, senderAudience: audience, hostPolicy: host)
        }

        private static func encode(_ value: AutoFetchNetworkRuleFfi) -> String {
            switch value {
            case .never: "never"
            case .unmeteredOnly: "unmeteredOnly"
            case .always: "always"
            }
        }

        private static func decodeRule(_ raw: String) -> AutoFetchNetworkRuleFfi? {
            switch raw {
            case "never": .never
            case "unmeteredOnly": .unmeteredOnly
            case "always": .always
            default: nil
            }
        }

        private static func encode(_ value: AutoFetchSenderAudienceFfi) -> String {
            switch value {
            case .allMembers: "allMembers"
            case .trustedOnly: "trustedOnly"
            }
        }

        private static func decodeAudience(_ raw: String) -> AutoFetchSenderAudienceFfi? {
            switch raw {
            case "allMembers": .allMembers
            case "trustedOnly": .trustedOnly
            default: nil
            }
        }

        private static func encode(_ value: AutoFetchHostPolicyFfi) -> String {
            switch value {
            case .trustedServersOnly: "trustedServersOnly"
            case .allowSenderLocators: "allowSenderLocators"
            }
        }

        private static func decodeHost(_ raw: String) -> AutoFetchHostPolicyFfi? {
            switch raw {
            case "trustedServersOnly": .trustedServersOnly
            case "allowSenderLocators": .allowSenderLocators
            default: nil
            }
        }
    }

    func automaticFetchPolicy(
        accountID: String,
        existing: AutomaticFetchPolicyFfi
    ) -> AutomaticFetchPolicyUpdate {
        let preference = MediaAutoDownloadMatrix.fromPreference(
            defaults.string(forKey: Self.storageKey(accountIdHex: accountID))
        ) ?? .defaultMatrix
        let baselineKey = Self.lockdownBaselineKey(accountIdHex: accountID)

        if lockdownMode.avatarScope == .acceptedChats && lockdownMode.attachmentScope == .acceptedChats {
            let restored = LockdownFetchBaseline.decode(defaults.string(forKey: baselineKey))
            return AutomaticFetchPolicyUpdate(
                policy: AutomaticFetchPolicyFfi(
                    images: preference.level(for: .image).autoFetchNetworkRule,
                    videos: preference.level(for: .video).autoFetchNetworkRule,
                    audio: preference.level(for: .audio).autoFetchNetworkRule,
                    files: preference.level(for: .document).autoFetchNetworkRule,
                    remoteAvatars: restored?.remoteAvatars ?? existing.remoteAvatars,
                    senderAudience: restored?.senderAudience ?? existing.senderAudience,
                    hostPolicy: restored?.hostPolicy ?? existing.hostPolicy
                ),
                clearsBaseline: true
            )
        }

        if lockdownMode.avatarScope == .off && lockdownMode.attachmentScope == .off {
            // Runtime network class is `.restricted`, which denies all automatic fetches;
            // keep durable policy restored/unchanged rather than overwriting it.
            let restored = LockdownFetchBaseline.decode(defaults.string(forKey: baselineKey))
            return AutomaticFetchPolicyUpdate(
                policy: AutomaticFetchPolicyFfi(
                    images: preference.level(for: .image).autoFetchNetworkRule,
                    videos: preference.level(for: .video).autoFetchNetworkRule,
                    audio: preference.level(for: .audio).autoFetchNetworkRule,
                    files: preference.level(for: .document).autoFetchNetworkRule,
                    remoteAvatars: restored?.remoteAvatars ?? existing.remoteAvatars,
                    senderAudience: restored?.senderAudience ?? existing.senderAudience,
                    hostPolicy: restored?.hostPolicy ?? existing.hostPolicy
                ),
                clearsBaseline: true
            )
        }

        let baseline: LockdownFetchBaseline
        if let saved = LockdownFetchBaseline.decode(defaults.string(forKey: baselineKey)) {
            baseline = saved
        } else {
            baseline = LockdownFetchBaseline(
                remoteAvatars: existing.remoteAvatars,
                senderAudience: existing.senderAudience,
                hostPolicy: existing.hostPolicy
            )
            defaults.set(baseline.encoded, forKey: baselineKey)
        }

        let allowsAttachments = lockdownMode.attachmentScope != .off
        // When Chat Avatars is `.contacts` while Chat Attachments is `.acceptedChats`,
        // MDK's shared `senderAudience` must stay `.allMembers` for attachments. Keep
        // MDK's `remoteAvatars` `.never` so MDK never auto-fetches non-contact profile
        // photos, and let `NativeAvatarBubble` fetch visible contact avatars explicitly.
        let remoteAvatars: AutoFetchNetworkRuleFfi
        if lockdownMode.avatarScope == .off
            || (lockdownMode.avatarScope == .contacts && lockdownMode.attachmentScope == .acceptedChats) {
            remoteAvatars = .never
        } else {
            remoteAvatars = .always
        }
        let senderAudience: AutoFetchSenderAudienceFfi
        if lockdownMode.attachmentScope == .contacts
            || (lockdownMode.attachmentScope == .off && lockdownMode.avatarScope == .contacts) {
            senderAudience = .trustedOnly
        } else {
            senderAudience = .allMembers
        }
        let hostPolicy: AutoFetchHostPolicyFfi = (
            lockdownMode.avatarScope == .acceptedChats && lockdownMode.attachmentScope == .off
        ) ? .allowSenderLocators : baseline.hostPolicy

        return AutomaticFetchPolicyUpdate(
            policy: AutomaticFetchPolicyFfi(
                images: allowsAttachments ? preference.level(for: .image).autoFetchNetworkRule : .never,
                videos: allowsAttachments ? preference.level(for: .video).autoFetchNetworkRule : .never,
                audio: allowsAttachments ? preference.level(for: .audio).autoFetchNetworkRule : .never,
                files: allowsAttachments ? preference.level(for: .document).autoFetchNetworkRule : .never,
                remoteAvatars: remoteAvatars,
                senderAudience: senderAudience,
                hostPolicy: hostPolicy
            ),
            clearsBaseline: false
        )
    }

    func didApplyAutomaticFetchPolicy(accountID: String, clearsBaseline: Bool) {
        guard clearsBaseline else { return }
        defaults.removeObject(forKey: Self.lockdownBaselineKey(accountIdHex: accountID))
    }

    /// Whether automatic downloads of `type` can fire for at least some senders
    /// on the current network (used by lookahead prefetchers before filtering per row).
    func canAutoDownloadAny(_ type: MediaAutoDownloadType) -> Bool {
        guard lockdownMode.attachmentScope != .off else { return false }
        return matrix.shouldAutoDownload(type, activeNetworks: activeNetworks)
    }

    func shouldAutoDownload(
        _ type: MediaAutoDownloadType,
        senderAccountIdHex: String? = nil,
        isFromMe: Bool = false
    ) -> Bool {
        guard matrix.shouldAutoDownload(type, activeNetworks: activeNetworks) else { return false }
        return lockdownMode.allowsSender(
            scope: lockdownMode.attachmentScope,
            senderAccountIdHex: senderAccountIdHex,
            isFromMe: isFromMe,
            viewerAccountKey: accountIdHex
        )
    }
}

nonisolated struct MediaConnectivityState: Equatable {
    struct Reading: Equatable, Sendable {
        let generation: UInt64
        let satisfied: Bool
        let networks: Set<MediaAutoDownloadNetwork>
    }

    enum Outcome: Equatable {
        case stale
        case unchanged
        case applied
        case restored
    }

    private(set) var latest: Reading?

    var isOnline: Bool { latest?.satisfied == true }

    var activeNetworks: Set<MediaAutoDownloadNetwork> {
        guard let latest, latest.satisfied else { return [] }
        return latest.networks
    }

    mutating func apply(_ reading: Reading) -> Outcome {
        let previous = latest
        if let previous, reading.generation <= previous.generation { return .stale }
        latest = reading
        if let previous, previous.satisfied == reading.satisfied, previous.networks == reading.networks {
            return .unchanged
        }
        return reading.satisfied && previous?.satisfied == false ? .restored : .applied
    }
}
