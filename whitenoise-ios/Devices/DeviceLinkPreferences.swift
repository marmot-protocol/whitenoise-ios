import Foundation

/// Shared key builder for per-account device-link preference entries.
private nonisolated func scopedPreferenceKey(_ accountIdHex: String, _ itemIdHex: String) -> String? {
    guard !accountIdHex.isEmpty, !itemIdHex.isEmpty else { return nil }
    return "\(accountIdHex):\(itemIdHex)"
}

/// Remembers that the user dismissed the post-link "missing older chats" banner
/// for a specific profile and linked device slot. Re-linking under a new slot
/// shows the notice again.
nonisolated enum PostLinkChatsNoticeDismissal {
    static let storageKey = "deviceLink.postLinkChatsNoticeDismissed"

    static func isDismissed(
        accountIdHex: String,
        slotIdHex: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let key = scopedPreferenceKey(accountIdHex, slotIdHex) else { return false }
        let stored = defaults.stringArray(forKey: storageKey) ?? []
        return stored.contains(key)
    }

    static func dismiss(
        accountIdHex: String,
        slotIdHex: String,
        defaults: UserDefaults = .standard
    ) {
        guard let key = scopedPreferenceKey(accountIdHex, slotIdHex) else { return }
        var stored = defaults.stringArray(forKey: storageKey) ?? []
        guard !stored.contains(key) else { return }
        stored.append(key)
        defaults.set(stored, forKey: storageKey)
    }

    static func clear(accountIdHex: String, defaults: UserDefaults) {
        guard !accountIdHex.isEmpty, let stored = defaults.stringArray(forKey: storageKey) else { return }
        defaults.set(stored.filter { !$0.hasPrefix("\(accountIdHex):") }, forKey: storageKey)
    }
}

/// Persists per-account delivery bookkeeping for unknown sign-in and
/// key-compromise notifications/modals so foreground runtime restarts and
/// relaunches never spam duplicate alerts for already-announced MDK items.
/// Cleared on sign-out, unlink, wipe, and app-data erasure.
nonisolated enum DeviceSecurityAlertLedger {
    struct AccountRecord: Codable, Equatable, Sendable {
        var announcedSignInSlots: Set<String> = []
        var announcedWarningKeys: Set<String> = []
        var presentedWarningKeys: Set<String> = []
        var shownReviewCount: Int = 0
    }

    static let storageKey = "deviceLink.securityAlertLedger.v1"

    static func record(
        for accountIdHex: String,
        defaults: UserDefaults = .standard
    ) -> AccountRecord {
        guard !accountIdHex.isEmpty else { return AccountRecord() }
        return allRecords(defaults: defaults)[accountIdHex] ?? AccountRecord()
    }

    static func save(
        _ record: AccountRecord,
        for accountIdHex: String,
        defaults: UserDefaults = .standard
    ) {
        guard !accountIdHex.isEmpty else { return }
        var all = allRecords(defaults: defaults)
        if record == AccountRecord() {
            all.removeValue(forKey: accountIdHex)
        } else {
            all[accountIdHex] = record
        }
        persist(all, defaults: defaults)
    }

    static func clear(
        accountIdHex: String,
        defaults: UserDefaults = .standard
    ) {
        guard !accountIdHex.isEmpty else { return }
        var all = allRecords(defaults: defaults)
        guard all.removeValue(forKey: accountIdHex) != nil else { return }
        persist(all, defaults: defaults)
    }

    static func clearAll(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }

    private static func allRecords(defaults: UserDefaults) -> [String: AccountRecord] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: AccountRecord].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func persist(_ records: [String: AccountRecord], defaults: UserDefaults) {
        if records.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
