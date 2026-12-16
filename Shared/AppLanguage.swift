import Foundation

nonisolated enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case german = "de"
    case spanish = "es"
    case finnish = "fi"
    case french = "fr"
    case italian = "it"
    case portuguese = "pt"
    case russian = "ru"
    case turkish = "tr"
    case chineseSimplified = "zh-Hans"
    case chineseTraditional = "zh-Hant"

    static let storageKey = "appearance.language"
    static let didChangeNotification = Notification.Name("AppLanguageDidChange")
    static let didChangeLanguageUserInfoKey = "language"

    static var defaults: UserDefaults? {
        if let testDefaults {
            return testDefaults
        }
        return AppContainerConfig.sharedUserDefaults
    }

    static let supportedAppLanguages: [AppLanguage] = [
        .english,
        .german,
        .spanish,
        .finnish,
        .french,
        .italian,
        .portuguese,
        .russian,
        .turkish,
        .chineseSimplified,
        .chineseTraditional
    ]

    static let pickerChoices: [AppLanguage] = [.system] + supportedAppLanguages

    static var current: AppLanguage {
        #if DEBUG
        if let testCurrentOverride { return testCurrentOverride }
        #endif
        return resolved(rawValue: currentRawValue)
    }

    #if DEBUG
    /// Task-scoped language override for tests. Parallel suites share the
    /// process-scoped `testDefaults`, so a test that wrote the preference
    /// there would leak its language into concurrently-running assertions on
    /// other suites; a task-local is visible only inside the test that set it.
    /// A documented exception to the test-only-hooks policy (AGENTS.md): the
    /// default `L10n` entry points read the language, so injecting it per
    /// caller would mean threading a language through all presentation code.
    @TaskLocal static var testCurrentOverride: AppLanguage?
    #endif

    static var currentRawValue: String {
        storedRawValue(in: defaults)
    }

    static func storedRawValue(in defaults: UserDefaults?) -> String {
        defaults?.string(forKey: storageKey) ?? AppLanguage.system.rawValue
    }

    static var currentLocale: Locale {
        current.locale ?? .autoupdatingCurrent
    }

    static func resolved(rawValue: String?) -> AppLanguage {
        rawValue.flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    static func setCurrentRawValue(
        _ rawValue: String,
        defaults: UserDefaults? = AppLanguage.defaults,
        notificationCenter: NotificationCenter = .default
    ) {
        guard let defaults else { return }
        let resolved = resolved(rawValue: rawValue).rawValue
        HostSettingsSaveTiming.measure { defaults.set(resolved, forKey: storageKey) }
        notificationCenter.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [didChangeLanguageUserInfoKey: resolved]
        )
    }

    /// In a unit-test process (unit-test host or loaded `XCTestCase`), a
    /// per-process preference suite that keeps tests' language preference
    /// away from the real App Group one. A documented exception to the
    /// test-only-hooks policy (AGENTS.md): when no test override is set, every
    /// default `L10n` call reads the language from these defaults, so injecting
    /// them would mean threading them through all presentation code.
    private static let testDefaults: UserDefaults? = {
        guard ProcessEnvironment.isUnitTestHost()
            || NSClassFromString("XCTestCase") != nil
        else { return nil }

        let suiteName = [
            AppContainerConfig.appGroupIdentifier,
            "unit-tests",
            String(ProcessInfo.processInfo.processIdentifier)
        ].joined(separator: ".")
        let defaults = UserDefaults(suiteName: suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
        return defaults
    }()

    var id: String { rawValue }

    var localeIdentifier: String? {
        switch self {
        case .system:
            nil
        default:
            rawValue
        }
    }

    private static let locales = Dictionary(uniqueKeysWithValues: supportedAppLanguages.map {
        ($0, Locale(identifier: $0.rawValue))
    })

    var locale: Locale? { Self.locales[self] }

    var displayName: String {
        switch self {
        case .system:
            L10n.string("System")
        case .english:
            "English"
        case .german:
            "Deutsch"
        case .spanish:
            "Español"
        case .finnish:
            "Suomi"
        case .french:
            "Français"
        case .italian:
            "Italiano"
        case .portuguese:
            "Português"
        case .russian:
            "Русский"
        case .turkish:
            "Türkçe"
        case .chineseSimplified:
            "简体中文"
        case .chineseTraditional:
            "繁體中文"
        }
    }
}
