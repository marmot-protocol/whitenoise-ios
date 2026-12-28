import Foundation

struct TimelineDayHeadingsProjection: Equatable {
    let headings: [TimelineDateHeading]
    let orderedHeaderIDs: [String]
    let headersByID: [String: TimelineDateHeading]
    let headerIDByItemID: [String: String]
    let indexByHeaderID: [String: Int]
}

@MainActor
final class ConversationDaySectionProjectionCache {
    private struct CacheKey: Equatable {
        let generation: Int
        let today: Date
        let calendarIdentifier: Calendar.Identifier
        let timeZoneIdentifier: String
        let localeIdentifier: String
        let appLanguage: String
    }

    private var cached: (key: CacheKey, projection: TimelineDayHeadingsProjection)?

    func headingsProjection(
        for items: [TimelineItem],
        generation: Int,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        now: Date = .now
    ) -> TimelineDayHeadingsProjection {
        let key = CacheKey(
            generation: generation,
            today: calendar.startOfDay(for: now),
            calendarIdentifier: calendar.identifier,
            timeZoneIdentifier: calendar.timeZone.identifier,
            localeIdentifier: locale.identifier,
            appLanguage: AppLanguage.current.rawValue
        )
        if let cached, cached.key == key {
            return cached.projection
        }

        var headings: [TimelineDateHeading] = []
        var orderedHeaderIDs: [String] = []
        var headersByID: [String: TimelineDateHeading] = [:]
        var headerIDByItemID: [String: String] = [:]
        var indexByHeaderID: [String: Int] = [:]
        headerIDByItemID.reserveCapacity(items.count)

        var lastDay: Date?
        var currentHeaderID: String?

        var days = TimelineDayLookup(calendar: calendar)
        for item in items {
            let day = min(key.today, days.start(for: item.timestamp))
            if lastDay == day, let currentHeaderID {
                headerIDByItemID[item.id] = currentHeaderID
            } else {
                lastDay = day
                currentHeaderID = item.id
                let label = ConversationDateHeader.label(
                    timestamp: UInt64(max(0, day.timeIntervalSince1970)),
                    now: now,
                    calendar: calendar,
                    locale: locale
                )
                let heading = TimelineDateHeading(id: item.id, day: day, label: label)
                if indexByHeaderID[item.id] == nil {
                    indexByHeaderID[item.id] = orderedHeaderIDs.count
                }
                headings.append(heading)
                orderedHeaderIDs.append(item.id)
                if headersByID[item.id] == nil {
                    headersByID[item.id] = heading
                }
                headerIDByItemID[item.id] = item.id
            }
        }
        let projection = TimelineDayHeadingsProjection(
            headings: headings,
            orderedHeaderIDs: orderedHeaderIDs,
            headersByID: headersByID,
            headerIDByItemID: headerIDByItemID,
            indexByHeaderID: indexByHeaderID
        )
        cached = (key, projection)
        return projection
    }
}
