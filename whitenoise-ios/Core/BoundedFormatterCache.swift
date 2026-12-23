import Foundation
import Synchronization

/// Keep mutable ICU formatters inside the lock, including during formatting.
nonisolated final class BoundedFormatterCache<Key: Hashable & Sendable, Formatter>: Sendable {
    private let entries = Mutex<[Key: Formatter]>([:])
    private let observers = Mutex<[NSObjectProtocol]>([])
    private let maxEntries: Int
    private let notificationCenter: NotificationCenter

    init(maxEntries: Int = 16, notificationCenter: NotificationCenter = .default) {
        self.maxEntries = max(1, maxEntries)
        self.notificationCenter = notificationCenter
        let names: [Notification.Name] = [
            AppLanguage.didChangeNotification,
            NSLocale.currentLocaleDidChangeNotification,
            .NSSystemTimeZoneDidChange
        ]
        observers.withLock { observers in
            observers = names.map { name in
                notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.entries.withLock { $0.removeAll(keepingCapacity: true) }
                }
            }
        }
    }

    deinit {
        observers.withLock { observers in
            for observer in observers {
                notificationCenter.removeObserver(observer)
            }
        }
    }

    func withFormatter<Result: Sendable>(
        for key: Key,
        make: () -> sending Formatter,
        use: (Formatter) -> Result
    ) -> Result {
        entries.withLock { entries in
            if let cached = entries[key] { return use(cached) }
            if entries.count >= maxEntries { entries.removeAll(keepingCapacity: true) }
            let formatter = make()
            entries[key] = formatter
            return use(formatter)
        }
    }
}

extension Locale {
    nonisolated var formatterSnapshot: Locale {
        self == .autoupdatingCurrent ? .current : self
    }
}

nonisolated enum RelativeDateLabel {
    private static let formatters = BoundedFormatterCache<Locale, RelativeDateTimeFormatter>()

    static func text(for date: Date, relativeTo now: Date, locale: Locale) -> String {
        let locale = locale.formatterSnapshot
        return formatters.withFormatter(for: locale) {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.dateTimeStyle = .numeric
            formatter.unitsStyle = .full
            return formatter
        } use: { formatter in
            formatter.localizedString(for: date, relativeTo: now)
        }
    }
}
