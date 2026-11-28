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
}

/// Tracks the cooldown after an admin dismisses the conversation-level "Ready
/// for linked devices" banner so it returns later until enabled.
nonisolated enum AccountDevicesNudgeCooldown {
    static let storageKey = "accountDevicesNudge.dismissedUntil"
    static let cooldownInterval: TimeInterval = 3 * 24 * 60 * 60

    static func isCoolingDown(
        accountIdHex: String,
        groupIdHex: String,
        now: Date = .now,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let key = scopedPreferenceKey(accountIdHex, groupIdHex),
              let stored = defaults.dictionary(forKey: storageKey) as? [String: Double],
              let deadline = stored[key] else { return false }
        return deadline > now.timeIntervalSince1970
    }

    static func dismiss(
        accountIdHex: String,
        groupIdHex: String,
        now: Date = .now,
        defaults: UserDefaults = .standard
    ) {
        guard let key = scopedPreferenceKey(accountIdHex, groupIdHex) else { return }
        let nowTimestamp = now.timeIntervalSince1970
        var stored = (defaults.dictionary(forKey: storageKey) as? [String: Double] ?? [:])
            .filter { $0.value > nowTimestamp }
        stored[key] = nowTimestamp + cooldownInterval
        defaults.set(stored, forKey: storageKey)
    }

    static func clear(
        accountIdHex: String,
        groupIdHex: String,
        defaults: UserDefaults = .standard
    ) {
        guard let key = scopedPreferenceKey(accountIdHex, groupIdHex),
              var stored = defaults.dictionary(forKey: storageKey) as? [String: Double],
              stored.removeValue(forKey: key) != nil else { return }
        defaults.set(stored, forKey: storageKey)
    }
}
