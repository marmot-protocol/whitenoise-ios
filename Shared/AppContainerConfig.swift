import Foundation

/// Failures resolving the on-disk location for the Marmot store.
nonisolated enum AppContainerError: Error, LocalizedError, Equatable {
    /// The shared App Group container could not be resolved. Marmot data must
    /// live in a single location shared by the app and its extensions, so we
    /// refuse to run rather than fork the store into a per-process path.
    case appGroupContainerUnavailable
    case storageDirectoryCreationFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .appGroupContainerUnavailable:
            return "The shared App Group container (\(AppContainerConfig.appGroupIdentifier)) is unavailable, so Marmot storage cannot be opened safely."
        case .storageDirectoryCreationFailed(let path, let reason):
            return "Could not create Marmot storage directory at \(path): \(reason)"
        }
    }
}

nonisolated enum AppContainerConfig {
    /// The App Group is flavor-specific (production vs. staging) and both the
    /// app and the NSE link this file, so it can't be a compile-time constant.
    /// Each target's Info.plist carries `AppGroupIdentifier` = `$(APP_GROUP_IDENTIFIER)`
    /// from its flavor xcconfig. A missing value means a build misconfiguration;
    /// fail hard rather than silently fall back to the production group, which
    /// would fork a staging build's data into the wrong container.
    static let appGroupIdentifier: String = {
        guard let identifier = (Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String)
            .flatMap({ $0.isEmpty ? nil : $0 }) else {
            fatalError("AppGroupIdentifier is missing from Info.plist; cannot resolve the shared App Group container.")
        }
        return identifier
    }()

    // Reuse the suite, never its values. A failed lookup must be retried.
    private static let sharedUserDefaultsLock = NSLock()
    nonisolated(unsafe) private static var cachedSharedUserDefaults: UserDefaults?

    static var sharedUserDefaults: UserDefaults? {
        sharedUserDefaultsLock.withLock {
            if cachedSharedUserDefaults == nil {
                cachedSharedUserDefaults = UserDefaults(suiteName: appGroupIdentifier)
            }
            return cachedSharedUserDefaults
        }
    }

    static let productDirectoryName = "White Noise"
    static let legacyMarmotDirectoryName = "Marmot"
    static let marmotDirectoryName = "Marmot"
    /// Shown with the client name on the account's Devices screen.
    static let marmotDevicePlatform = "iOS"
    static let seedRelays = [
        "wss://relay.eu.whitenoise.chat",
        "wss://relay.us.whitenoise.chat"
    ]

    /// General-purpose relays added to new accounts' NIP-65 (kind 10002) lists.
    /// White Noise relays accept only the event kinds White Noise needs, so other
    /// Nostr clients need these to publish and read the account's other events.
    static let generalPurposeRelays = [
        "wss://nos.lol",
        "wss://relay.primal.net",
        "wss://whitenoise.nostrdev.com"
    ]

    /// NIP-65 defaults for new accounts and onboarding relay repairs. The inbox
    /// (kind 10050) list keeps the runtime relays. A custom (development or test)
    /// runtime relay set is used as given.
    static func accountRelays(runtimeRelays: [String]) -> [String] {
        runtimeRelays == seedRelays ? seedRelays + generalPurposeRelays : runtimeRelays
    }

    /// MIP-05 notification-server inbox relay stamped into push registrations.
    /// Kind-446 triggers publish here; keep aligned with `seedRelays`.
    static let pushNotificationRelayHint = seedRelays[0]

    static func marmotRoot(in baseURL: URL) -> URL {
        baseURL
            .appendingPathComponent(productDirectoryName, isDirectory: true)
            .appendingPathComponent(marmotDirectoryName, isDirectory: true)
    }

    static func sharedBase(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// Resolves the on-disk root for the production Marmot store.
    ///
    /// The Marmot root lives only in the shared App Group container so the main
    /// app and the Notification Service Extension read and write one store. The
    /// MDK cutover deliberately uses `White Noise/Marmot` instead of migrating
    /// the legacy top-level `Marmot` store, so users re-import their nsec into
    /// a clean account home. If that container is unavailable we throw rather
    /// than fall back to a per-process location: a second path would silently
    /// fork runtime data between the app and the extension. The caller surfaces
    /// a hard failure.
    static func productionMarmotRoot(fileManager: FileManager = .default) throws -> URL {
        guard let sharedBase = sharedBase(fileManager: fileManager) else {
            throw AppContainerError.appGroupContainerUnavailable
        }

        let sharedRoot = marmotRoot(in: sharedBase)
        try ensureDirectoryExists(sharedRoot, fileManager: fileManager)
        excludeFromBackup(sharedRoot)
        return sharedRoot
    }

    /// MDK keeps account databases and encrypted `media/` files here with
    /// device-bound keys, so a restored copy is unreadable; MDK requires hosts
    /// to keep the account directory out of iCloud and device backups.
    /// Best-effort: a failure must not block opening the store.
    static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func ensureDirectoryExists(_ url: URL, fileManager: FileManager = .default) throws {
        if !fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw AppContainerError.storageDirectoryCreationFailed(
                    path: url.path,
                    reason: error.localizedDescription
                )
            }
        }
    }
}

nonisolated struct NativePushServerConfig: Equatable {
    static let serverPubkeyInfoKey = "WhiteNoisePushServerPubkeyHex"
    static let relayHintInfoKey = "WhiteNoisePushRelayHint"

    let serverPubkeyHex: String
    let relayHint: String?

    static func current(bundle: Bundle = .main) -> NativePushServerConfig? {
        current(
            rawPubkey: bundle.object(forInfoDictionaryKey: serverPubkeyInfoKey) as? String,
            rawRelayHint: bundle.object(forInfoDictionaryKey: relayHintInfoKey) as? String
        )
    }

    static func current(rawPubkey: String?, rawRelayHint: String?) -> NativePushServerConfig? {
        // The push server pubkey must be a 32-byte (64-char) hex string. A
        // misconfigured build previously passed the raw value straight through
        // and only failed deep inside push registration (issue #72); reject it
        // here so the app cleanly behaves as if push were unconfigured.
        guard let pubkey = Hex.normalized32Bytes(rawPubkey) else { return nil }

        let relayHint = rawRelayHint.flatMap(RelayURL.normalized)

        return NativePushServerConfig(serverPubkeyHex: pubkey, relayHint: relayHint)
    }
}

nonisolated enum RelayURL {
    private static let maxRelayURLUTF8Bytes = 2048

    static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxRelayURLUTF8Bytes,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss",
              let host = components.host,
              !host.isEmpty,
              !ContentSanitizer.isNonPublicAddressLiteral(host),
              components.user == nil,
              components.password == nil
        else { return nil }

        components.scheme = scheme
        components.host = host.lowercased()
        components.fragment = nil
        return components.url?.absoluteString
    }
}
