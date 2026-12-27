import Testing
import Foundation
@testable import whitenoise_ios

/// Runtime localization behaviour and the built app's permission strings.
/// Static catalog checks (every locale translated, placeholders preserved,
/// plural variations, InfoPlist keys, no English fallback) run in the lint job
/// through `scripts/check-localization-catalog.py`.
struct LocalizationCatalogTests {
    private let expectedLocales = ["de", "es", "fi", "fr", "it", "pt", "ru", "tr", "zh-Hans", "zh-Hant"]

    @Test func formattedLocalizationUsesStaticCatalogKeys() {
        #expect(
            L10n.plural(
                "%lld members",
                Int64(3),
                locale: Locale(identifier: "de")
            ) == "3 Mitglieder"
        )
        #expect(
            L10n.plural(
                "Invited %lld members",
                Int64(3),
                locale: Locale(identifier: "it")
            ) == "3 membri invitati"
        )
        #expect(
            L10n.plural(
                "Published %lld updates.",
                Int64(2),
                locale: Locale(identifier: "zh-Hans")
            ) == "已发布 2 个更新。"
        )
        #expect(
            L10n.plural(
                "Your kind:0 metadata is live on %lld relays.",
                Int64(4),
                locale: Locale(identifier: "de")
            ) == "Ihre kind:0-Metadaten sind auf 4 Relays live."
        )
        #expect(
            L10n.plural(
                "%lld person group",
                Int64(3),
                locale: Locale(identifier: "it")
            ) == "Gruppo di 3 persone"
        )
        #expect(
            L10n.plural(
                "Published %lld updates.",
                Int64(5),
                locale: Locale(identifier: "ru")
            ) == "Опубликовано 5 обновлений."
        )
    }

    @Test func bundleLookupIsResolvedOncePerBaseAndPreferenceUntilTheLanguageChanges() {
        let notificationCenter = NotificationCenter()
        let cache = L10nBundleCache(notificationCenter: notificationCenter)
        let probe = Bundle(for: L10nBundleCacheProbe.self)
        var resolutions = 0
        // Resolves to a bundle other than the base, so a hit that returns the
        // base instead of the stored bundle is caught.
        @discardableResult
        func lookUp(_ preference: String, in base: Bundle) -> Bundle {
            cache.bundle(forPreference: preference, in: base) {
                resolutions += 1
                return base === probe ? Bundle.main : probe
            }
        }

        let resolved = lookUp("fr", in: probe)
        #expect(resolved === Bundle.main)
        #expect(lookUp("fr", in: probe) === resolved)
        #expect(resolutions == 1)

        lookUp("de", in: probe)
        lookUp("fr", in: .main)
        #expect(resolutions == 3)
        lookUp("fr", in: probe)
        #expect(resolutions == 3)

        notificationCenter.post(name: AppLanguage.didChangeNotification, object: nil)
        lookUp("fr", in: probe)
        #expect(resolutions == 4)
    }

    @Test func permissionDescriptionsMatchBuiltAppAndCoverEveryLanguage() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let usageKeys = info.keys.filter { $0.hasPrefix("NS") && $0.hasSuffix("UsageDescription") }
        #expect(usageKeys.contains("NSPhotoLibraryAddUsageDescription"))
        #expect(usageKeys.contains("NSLocationWhenInUseUsageDescription"))

        let englishStrings = try compiledInfoPlistStrings(for: "en")
        let localizedStringsByLocale = try Dictionary(
            uniqueKeysWithValues: expectedLocales.map { locale in
                (locale, try compiledInfoPlistStrings(for: locale))
            }
        )

        for key in usageKeys {
            let purpose = try #require(info[key] as? String)
            #expect(englishStrings[key] == purpose)
            for locale in expectedLocales {
                let localized = try #require(
                    localizedStringsByLocale[locale]?[key],
                    "Missing \(locale) InfoPlist.strings entry for \(key)"
                )
                #expect(!localized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(localized != purpose)
            }
        }
    }

    private func compiledInfoPlistStrings(for locale: String) throws -> [String: String] {
        let lprojURL = try #require(
            Bundle.main.url(forResource: locale, withExtension: "lproj"),
            "Missing \(locale).lproj in app bundle"
        )
        let stringsURL = lprojURL.appendingPathComponent("InfoPlist.strings")
        let data = try Data(contentsOf: stringsURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(
            plist as? [String: String],
            "Invalid InfoPlist.strings for \(locale)"
        )
    }
}

private final class L10nBundleCacheProbe {}
