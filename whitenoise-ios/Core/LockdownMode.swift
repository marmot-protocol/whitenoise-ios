import Foundation
import Observation
import Synchronization
import WebKit

/// Who may trigger automatic loading for avatars, chat attachments, link previews,
/// or remote GIFs. Defaults to `.acceptedChats` normally, and `.off` while iOS
/// Lockdown Mode is active; explicit user choices always take precedence.
nonisolated enum MediaAutoLoadScope: String, CaseIterable, Equatable, Hashable, Sendable {
    /// No automatic fetching or decoding; tap to load manually.
    case off
    /// Automatic loading for contacts (people you follow and accepted 1-on-1
    /// chats, plus your own profile).
    case contacts
    /// Automatic loading in all accepted chats and groups you are in
    /// (unaccepted invites still wait for an explicit tap).
    case acceptedChats
}

typealias LockdownMediaScope = MediaAutoLoadScope

/// Pure decision helper for whether an avatar or group image may load and decode
/// under the active scope, relationship, and manual tap reveal.
nonisolated enum LockdownAvatarPolicy {
    static func allowsAvatar(
        scope: MediaAutoLoadScope,
        isOwnAccount: Bool,
        isContact: Bool,
        isManuallyRevealed: Bool
    ) -> Bool {
        if isManuallyRevealed { return true }
        switch scope {
        case .off:
            return false
        case .contacts:
            return isOwnAccount || isContact
        case .acceptedChats:
            return true
        }
    }
}

/// Session-only manual avatar reveals when automatic avatar loading is paused
/// (`.off`, or `.contacts` for a non-contact). Scoped per account and cleared
/// on sign-out and app-data erasure.
@MainActor
@Observable
final class AvatarManualRevealStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private var revealedChats: Set<ChatKey> = []
    private var revealedProfiles: Set<ProfileKey> = []

    private struct ChatKey: Hashable {
        let account: String
        let groupIdHex: String
    }

    private struct ProfileKey: Hashable {
        let account: String
        let profileAccountIdHex: String
    }

    func isChatRevealed(account: String?, groupIdHex: String?) -> Bool {
        guard let account = Self.normalized(account),
              let group = Self.normalized(groupIdHex) else { return false }
        return revealedChats.contains(ChatKey(account: account, groupIdHex: group))
    }

    func isProfileRevealed(account: String?, profileAccountIdHex: String?) -> Bool {
        guard let account = Self.normalized(account),
              let profile = Self.normalized(profileAccountIdHex) else { return false }
        return revealedProfiles.contains(ProfileKey(account: account, profileAccountIdHex: profile))
    }

    func revealChat(account: String?, groupIdHex: String, directPeerAccountIdHex: String? = nil) {
        guard let account = Self.normalized(account),
              let group = Self.normalized(groupIdHex) else { return }
        revealedChats.insert(ChatKey(account: account, groupIdHex: group))
        if let peer = Self.normalized(directPeerAccountIdHex) {
            revealedProfiles.insert(ProfileKey(account: account, profileAccountIdHex: peer))
        }
    }

    func revealProfile(account: String?, profileAccountIdHex: String?) {
        guard let account = Self.normalized(account),
              let profile = Self.normalized(profileAccountIdHex) else { return }
        revealedProfiles.insert(ProfileKey(account: account, profileAccountIdHex: profile))
    }

    func clear(account: String) {
        guard let key = Self.normalized(account) else { return }
        revealedChats = revealedChats.filter { $0.account != key }
        revealedProfiles = revealedProfiles.filter { $0.account != key }
    }

    func clearAll() {
        revealedChats.removeAll()
        revealedProfiles.removeAll()
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return nil }
        return value
    }
}

/// Observes Apple's system Lockdown Mode and stores the unified automatic loading
/// scopes for avatars and chat attachments.
///
/// Uses WebKit's public `WKWebpagePreferences().isLockdownModeEnabled` API
/// (available from iOS 16 through iOS 27+, requiring no private defaults or
/// restricted entitlements).
///
/// Lockdown Mode only governs the default scope (`.off` when enabled,
/// `.acceptedChats` when disabled). Explicit user choices persist and apply
/// regardless of whether Lockdown Mode is on or off.
@MainActor
@Observable
final class LockdownModeStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let shared = LockdownModeStore()
    static let avatarScopeKey = "media.avatarAutoLoadScope"
    static let attachmentScopeKey = "media.attachmentAutoLoadScope"
    private static let legacyAvatarScopeKey = "lockdown.avatarScope"
    private static let legacyAttachmentScopeKey = "lockdown.attachmentScope"
    static let simulatedKey = "lockdown.developerSimulated"

    private(set) var systemIsEnabled: Bool
    private(set) var isSimulated: Bool
    var isEnabled: Bool { systemIsEnabled || isSimulated }
    /// Thread-safe mirror of `isEnabled` for nonisolated `@concurrent` checks
    /// (such as re-checking Lockdown Mode immediately before `PDFDocument(data:)`).
    @ObservationIgnored private let liveEnabled: Mutex<Bool>
    nonisolated var isEnabledSnapshot: Bool { liveEnabled.withLock { $0 } }

    /// Mode-aware default for automatic media and external-content loading.
    var defaultScope: MediaAutoLoadScope { isEnabled ? .off : .acceptedChats }

    private(set) var storedAvatarScope: MediaAutoLoadScope?
    private(set) var storedAttachmentScope: MediaAutoLoadScope?
    var avatarScope: MediaAutoLoadScope { storedAvatarScope ?? defaultScope }
    var attachmentScope: MediaAutoLoadScope { storedAttachmentScope ?? defaultScope }
    var hasCustomAvatarScope: Bool { storedAvatarScope != nil }
    var hasCustomAttachmentScope: Bool { storedAttachmentScope != nil }

    private(set) var contactsRevision: UInt64 = 0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let detect: @MainActor () -> Bool
    @ObservationIgnored private let onChange: @MainActor () -> Void
    private var contactsByAccountKey: [String: Set<String>] = [:]

    init(
        defaults: UserDefaults = .standard,
        detect: @escaping @MainActor () -> Bool = LockdownModeStore.systemLockdownModeEnabled,
        onChange: @escaping @MainActor () -> Void = { AttachmentPolicyBridge.shared.policyDidChange() }
    ) {
        self.defaults = defaults
        self.detect = detect
        self.onChange = onChange
        let initialSystem = detect()
        let initialSimulated = defaults.bool(forKey: Self.simulatedKey)
        self.systemIsEnabled = initialSystem
        self.isSimulated = initialSimulated
        self.liveEnabled = Mutex(initialSystem || initialSimulated)
        self.storedAvatarScope = (defaults.string(forKey: Self.avatarScopeKey)
            ?? defaults.string(forKey: Self.legacyAvatarScopeKey))
            .flatMap(MediaAutoLoadScope.init(rawValue:))
        self.storedAttachmentScope = (defaults.string(forKey: Self.attachmentScopeKey)
            ?? defaults.string(forKey: Self.legacyAttachmentScopeKey))
            .flatMap(MediaAutoLoadScope.init(rawValue:))
    }

    func refresh() {
        let wasEnabled = isEnabled
        let next = detect()
        guard next != systemIsEnabled else { return }
        systemIsEnabled = next
        syncLiveEnabled()
        if isEnabled != wasEnabled {
            onChange()
        }
    }

    func setSimulated(_ simulated: Bool) {
        guard simulated != isSimulated else { return }
        let wasEnabled = isEnabled
        isSimulated = simulated
        syncLiveEnabled()
        if simulated {
            defaults.set(true, forKey: Self.simulatedKey)
        } else {
            defaults.removeObject(forKey: Self.simulatedKey)
        }
        if isEnabled != wasEnabled {
            onChange()
        }
    }

    private func syncLiveEnabled() {
        let enabled = isEnabled
        liveEnabled.withLock { $0 = enabled }
    }

    func setAvatarScope(_ scope: MediaAutoLoadScope) {
        guard storedAvatarScope != scope else { return }
        let previousEffective = avatarScope
        storedAvatarScope = scope
        HostSettingsSaveTiming.measure {
            defaults.set(scope.rawValue, forKey: Self.avatarScopeKey)
            defaults.removeObject(forKey: Self.legacyAvatarScopeKey)
        }
        if avatarScope != previousEffective {
            onChange()
        }
    }

    func setAttachmentScope(_ scope: MediaAutoLoadScope) {
        guard storedAttachmentScope != scope else { return }
        let previousEffective = attachmentScope
        storedAttachmentScope = scope
        HostSettingsSaveTiming.measure {
            defaults.set(scope.rawValue, forKey: Self.attachmentScopeKey)
            defaults.removeObject(forKey: Self.legacyAttachmentScopeKey)
        }
        if attachmentScope != previousEffective {
            onChange()
        }
    }

    func resetMediaScopes() {
        let hadCustom = storedAvatarScope != nil || storedAttachmentScope != nil
        let previousAvatar = avatarScope
        let previousAttachment = attachmentScope
        storedAvatarScope = nil
        storedAttachmentScope = nil
        HostSettingsSaveTiming.measure {
            defaults.removeObject(forKey: Self.avatarScopeKey)
            defaults.removeObject(forKey: Self.attachmentScopeKey)
            defaults.removeObject(forKey: Self.legacyAvatarScopeKey)
            defaults.removeObject(forKey: Self.legacyAttachmentScopeKey)
        }
        if hadCustom || avatarScope != previousAvatar || attachmentScope != previousAttachment {
            onChange()
        }
    }

    func resetOverrides() {
        let changed = storedAvatarScope != nil || storedAttachmentScope != nil || isSimulated || !contactsByAccountKey.isEmpty
        storedAvatarScope = nil
        storedAttachmentScope = nil
        isSimulated = false
        syncLiveEnabled()
        contactsByAccountKey.removeAll()
        defaults.removeObject(forKey: Self.avatarScopeKey)
        defaults.removeObject(forKey: Self.attachmentScopeKey)
        defaults.removeObject(forKey: Self.legacyAvatarScopeKey)
        defaults.removeObject(forKey: Self.legacyAttachmentScopeKey)
        defaults.removeObject(forKey: Self.simulatedKey)
        if changed {
            contactsRevision &+= 1
            onChange()
        }
    }

    /// Updates the cached contact pubkeys (follows + accepted 1-on-1 DM peers)
    /// for an account, indexed by both its hex ID and label so lookups succeed
    /// regardless of whether a caller holds `activeAccountRef` or `accountIdHex`.
    func updateContacts(_ contacts: Set<String>, forAccountIdHex accountIdHex: String, accountLabel: String? = nil) {
        let normalizedContacts = Set(contacts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let hexKey = accountIdHex.lowercased()
        let previous = contactsByAccountKey[hexKey]
        contactsByAccountKey[hexKey] = normalizedContacts
        if let label = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !label.isEmpty {
            contactsByAccountKey[label] = normalizedContacts
        }
        if previous != normalizedContacts {
            contactsRevision &+= 1
        }
    }

    func clearContacts(forAccount accountRef: String, accountIdHex: String? = nil) {
        var removed = contactsByAccountKey.removeValue(forKey: accountRef.lowercased()) != nil
        if let hex = accountIdHex?.lowercased() {
            removed = (contactsByAccountKey.removeValue(forKey: hex) != nil) || removed
        }
        if removed {
            contactsRevision &+= 1
        }
    }

    func cachedContacts(forAccount accountKey: String?) -> Set<String>? {
        guard let account = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !account.isEmpty
        else { return nil }
        return contactsByAccountKey[account]
    }

    func isContact(_ pubkeyHex: String?, forAccount accountKey: String?) -> Bool {
        guard let pubkey = pubkeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !pubkey.isEmpty,
              let account = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !account.isEmpty
        else { return false }
        if pubkey == account { return true }
        return contactsByAccountKey[account]?.contains(pubkey) == true
    }

    func allowsSender(
        scope: MediaAutoLoadScope,
        senderAccountIdHex: String?,
        isFromMe: Bool,
        viewerAccountKey: String?,
        viewerAccountIdHex: String? = nil
    ) -> Bool {
        switch scope {
        case .off:
            return false
        case .contacts:
            if isFromMe { return true }
            return isContact(senderAccountIdHex, forAccount: viewerAccountIdHex ?? viewerAccountKey)
                || isContact(senderAccountIdHex, forAccount: viewerAccountKey)
        case .acceptedChats:
            return true
        }
    }

    func allowsAvatar(
        viewerAccountKey: String?,
        viewerAccountIdHex: String? = nil,
        ownerAccountIdHex: String?,
        isOwnAccount: Bool = false,
        isManuallyRevealed: Bool = false
    ) -> Bool {
        let normalizedOwner = ownerAccountIdHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedViewerHex = viewerAccountIdHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedOwn = isOwnAccount
            || (normalizedOwner != nil && normalizedViewerHex != nil && normalizedOwner == normalizedViewerHex)
        let contact = isContact(normalizedOwner, forAccount: viewerAccountIdHex ?? viewerAccountKey)
            || isContact(normalizedOwner, forAccount: viewerAccountKey)
        return LockdownAvatarPolicy.allowsAvatar(
            scope: avatarScope,
            isOwnAccount: resolvedOwn,
            isContact: contact,
            isManuallyRevealed: isManuallyRevealed
        )
    }

    static func systemLockdownModeEnabled() -> Bool {
        WKWebpagePreferences().isLockdownModeEnabled
    }
}
