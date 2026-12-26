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
