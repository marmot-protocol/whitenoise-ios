import Foundation

/// Per-device notification quick-reaction emoji.
///
/// Mirrors the first eligible standard Unicode emoji from the user's quick-reaction
/// settings into the shared App Group suite so both the main app and the
/// Notification Service Extension bind the same reaction emoji onto delivered
/// message notifications.
nonisolated enum NotificationQuickReactionStore {
    static let storageKey = "notifications.quickReactionEmoji"
    static let registeredEmojisStorageKey = "notifications.registeredQuickReactionEmojis"
    static let defaultEmoji = "❤️"
    static let maxRetainedRegisteredEmojis = 12
    /// Upper bound on extra categories retained solely for still-live delivered
    /// or pending notifications in Notification Center (matching iOS's 64-item
    /// pending notification ceiling). Never persisted to `UserDefaults`.
    static let maxLiveNotificationEmojis = 64
    /// Maximum UTF-8 byte length accepted for a stored notification quick-reaction
    /// emoji so every persisted value round-trips through `NotificationActionCategory`.
    static let maxEmojiUTF8Bytes = 128

    static var defaults: UserDefaults? {
        UserDefaults(suiteName: AppContainerConfig.appGroupIdentifier)
    }

    /// Validates a single standard Unicode emoji for notification quick-react.
    /// Rejects empty strings and NIP-30 `:shortcode:` custom emoji tokens
    /// (which require media upload and cannot be sent via plain `reactToMessage`).
    static func validatedEmoji(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(":"), trimmed.hasSuffix(":"), trimmed.count >= 3 {
            return nil
        }
        let sanitized = ContentSanitizer.reactionEmoji(trimmed)
        guard !sanitized.isEmpty, sanitized.utf8.count <= maxEmojiUTF8Bytes else { return nil }
        if sanitized.hasPrefix(":"), sanitized.hasSuffix(":"), sanitized.count >= 3 {
            return nil
        }
        return sanitized
    }

    /// Picks the first eligible standard Unicode emoji from quick-reaction choices,
    /// falling back to `defaultEmoji`.
    static func eligibleEmoji(from choices: [String]) -> String {
        for raw in choices {
            if let valid = validatedEmoji(raw) {
                return valid
            }
        }
        return defaultEmoji
    }

    /// Compares two reaction emojis ignoring text/emoji variation selectors,
    /// matching `QuickReactionChoices` and Android duplicate-reaction detection.
    static func sameEmoji(_ lhs: String, _ rhs: String) -> Bool {
        normalizedIdentity(lhs) == normalizedIdentity(rhs)
    }

    /// Returns the stored quick-reaction emoji only after the main app has
    /// written `storageKey` and registered its reaction notification categories.
    /// Returns `nil` before first launch after an upgrade so the NSE stays on
    /// `NotificationActionCategory.message` instead of stamping an unregistered
    /// category identifier that hides Reply and Mark as read.
    static func storedEmoji(defaults: UserDefaults) -> String? {
        validatedEmoji(defaults.string(forKey: storageKey))
    }

    static func storedEmoji() -> String? {
        defaults.flatMap { storedEmoji(defaults: $0) }
    }

    static func emoji(defaults: UserDefaults) -> String {
        storedEmoji(defaults: defaults) ?? defaultEmoji
    }

    static func emoji() -> String {
        storedEmoji() ?? defaultEmoji
    }

    /// Bounded set of recently used notification quick-reaction emojis whose
    /// `UNNotificationCategory` registrations stay active so older delivered
    /// notifications keep their exact `React %@` title after settings change.
    static func registeredEmojis(
        current: String? = nil,
        defaults: UserDefaults
    ) -> [String] {
        var ordered: [String] = []
        let candidates = [current, emoji(defaults: defaults)]
            + (defaults.stringArray(forKey: registeredEmojisStorageKey) ?? [])
            + [defaultEmoji]
        for raw in candidates {
            guard let valid = validatedEmoji(raw), !ordered.contains(valid) else { continue }
            ordered.append(valid)
            if ordered.count >= maxRetainedRegisteredEmojis {
                break
            }
        }
        return ordered
    }

    static func registeredEmojis(current: String? = nil) -> [String] {
        guard let defaults else {
            return validatedEmoji(current).map {
                $0 == defaultEmoji ? [$0] : [$0, defaultEmoji]
            } ?? [defaultEmoji]
        }
        return registeredEmojis(current: current, defaults: defaults)
    }

    /// Extracts bounded, deduplicated quick-reaction emojis referenced by
    /// currently delivered or pending notifications so older notifications keep
    /// their Reply, React, and Mark as read actions even after newer selections
    /// evict them from the persisted MRU list.
    static func liveNotificationEmojis(
        fromCategoryIdentifiers identifiers: [String],
        excluding existing: [String] = []
    ) -> [String] {
        var seen = Set(existing)
        var live: [String] = []
        for identifier in identifiers {
            guard let emoji = NotificationActionCategory.quickReactionEmoji(
                fromCategoryIdentifier: identifier
            ) else { continue }
            guard seen.insert(emoji).inserted else { continue }
            live.append(emoji)
            if live.count >= maxLiveNotificationEmojis {
                break
            }
        }
        return live
    }

    @discardableResult
    static func setEmoji(from choices: [String], defaults: UserDefaults) -> Bool {
        let resolved = eligibleEmoji(from: choices)
        let retained = registeredEmojis(current: resolved, defaults: defaults)
        if defaults.string(forKey: storageKey) == resolved,
           defaults.stringArray(forKey: registeredEmojisStorageKey) == retained {
            return false
        }
        HostSettingsSaveTiming.measure {
            defaults.set(resolved, forKey: storageKey)
            defaults.set(retained, forKey: registeredEmojisStorageKey)
        }
        return true
    }

    @discardableResult
    static func setEmoji(from choices: [String]) -> Bool {
        guard let defaults else { return false }
        return setEmoji(from: choices, defaults: defaults)
    }

    private static func normalizedIdentity(_ emoji: String) -> String {
        emoji.unicodeScalars
            .filter { $0.value != 0xFE0E && $0.value != 0xFE0F }
            .map(String.init)
            .joined()
    }
}
