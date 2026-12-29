import Foundation

/// Decides whether launch may open the Marmot runtime before the user leaves
/// Welcome, and whether the notification extension may open one at all.
///
/// Opening a runtime fixes MDK's network policy for the rest of the process:
/// the saved one, else the `WN_SOCKS5_*` environment, else direct. A root that
/// holds nothing but MDK's lock file has no accounts and no saved network
/// choice, so launch shows Welcome without a runtime and opens it only once
/// the user continues. Until then the app makes no network request at all.
nonisolated struct RuntimeLaunchGate: Sendable {
    /// Whether the Marmot root holds anything MDK wrote, such as accounts or a
    /// saved network policy.
    let rootHoldsData: @Sendable () -> Bool

    /// Reads the App Group root that production runtimes open, without
    /// creating it.
    static let production = RuntimeLaunchGate {
        // Without the container, opening the runtime reports the failure.
        guard let base = AppContainerConfig.sharedBase() else { return true }
        return holdsData(contentsOf: AppContainerConfig.marmotRoot(in: base))
    }

    /// MDK's root lease file, which Erase App Data keeps.
    static let runtimeLockName = ".marmot-runtime.lock"

    static func holdsData(contentsOf root: URL, fileManager: FileManager = .default) -> Bool {
        do {
            return holdsData(entryNames: try fileManager.contentsOfDirectory(atPath: root.path))
        } catch let error as NSError where isNotFoundError(error) {
            return false
        } catch {
            // An unreadable root is not known to be empty; opening reports it.
            return true
        }
    }

    /// Erase App Data keeps MDK's lock file, so a root with only that file is
    /// as empty as a missing one.
    static func holdsData(entryNames: [String]) -> Bool {
        entryNames.contains { $0 != runtimeLockName }
    }

    static func isNotFoundError(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }
}
