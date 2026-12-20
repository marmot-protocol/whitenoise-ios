import Foundation
import Testing
@testable import whitenoise_ios

struct BoundedFormatterCacheTests {
    @Test func reusesEntriesForRepeatedKeysAndEnforcesMaxEntries() {
        let center = NotificationCenter()
        let cache = BoundedFormatterCache<String, String>(maxEntries: 2, notificationCenter: center)
        var buildCount = 0

        let first = cache.withFormatter(for: "en_US", make: {
            buildCount += 1
            return "formatter-1"
        }, use: { $0 })
        let second = cache.withFormatter(for: "en_US", make: {
            buildCount += 1
            return "formatter-2"
        }, use: { $0 })

        #expect(first == "formatter-1")
        #expect(second == "formatter-1")
        #expect(buildCount == 1)

        _ = cache.withFormatter(for: "de_DE", make: {
            buildCount += 1
            return "formatter-de"
        }, use: { $0 })
        #expect(buildCount == 2)

        // Adding a 3rd key exceeds maxEntries (2), clearing the cache before insertion.
        _ = cache.withFormatter(for: "es_ES", make: {
            buildCount += 1
            return "formatter-es"
        }, use: { $0 })
        #expect(buildCount == 3)

        let rebuilt = cache.withFormatter(for: "en_US", make: {
            buildCount += 1
            return "formatter-rebuilt"
        }, use: { $0 })
        #expect(rebuilt == "formatter-rebuilt")
        #expect(buildCount == 4)
    }

    @Test(arguments: [
        AppLanguage.didChangeNotification,
        NSLocale.currentLocaleDidChangeNotification,
        Notification.Name.NSSystemTimeZoneDidChange,
    ])
    func clearsCachedFormattersOnEnvironmentNotifications(_ notificationName: Notification.Name) {
        let center = NotificationCenter()
        let cache = BoundedFormatterCache<String, Int>(maxEntries: 4, notificationCenter: center)
        var builds = 0

        let initial = cache.withFormatter(for: "key", make: {
            builds += 1
            return builds
        }, use: { $0 })
        #expect(initial == 1)

        center.post(name: notificationName, object: nil)

        let afterNotification = cache.withFormatter(for: "key", make: {
            builds += 1
            return builds
        }, use: { $0 })
        #expect(afterNotification == 2)
    }

    @MainActor
    @Test func expirationLabelTracksLocaleAndRemainingTime() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = UInt64(now.addingTimeInterval(10 * 60).timeIntervalSince1970)
        let enFirst = try #require(MessageExpirationPresentation.detailLabel(
            expiresAt: expiresAt, now: now, locale: Locale(identifier: "en_US")
        ))
        let fr = try #require(MessageExpirationPresentation.detailLabel(
            expiresAt: expiresAt, now: now, locale: Locale(identifier: "fr_FR")
        ))
        let enSecond = try #require(MessageExpirationPresentation.detailLabel(
            expiresAt: expiresAt, now: now, locale: Locale(identifier: "en_US")
        ))
        #expect(enFirst == enSecond)
        #expect(enFirst != fr)
        let later = MessageExpirationPresentation.detailLabel(
            expiresAt: expiresAt, now: now.addingTimeInterval(300), locale: Locale(identifier: "en_US")
        )
        #expect(later != enFirst)
    }
}
