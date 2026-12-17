import Foundation
import SwiftUI
import Synchronization

nonisolated enum LocalizedNumberLabel {
    private struct Labels {
        var language: AppLanguage?
        var locale: Locale?
        var unread: [UInt64: String] = [:]
    }

    private static let labels = Mutex(Labels())

    static func unreadMessages(_ count: UInt64) -> String {
        guard count <= 99 else { return L10n.plural("%llu unread messages", count) }
        let language = AppLanguage.current
        let locale = language.locale ?? Locale.current
        return labels.withLock { labels in
            if labels.language != language || labels.locale != locale {
                labels = Labels(language: language, locale: locale)
            }
            if let label = labels.unread[count] { return label }
            let label = L10n.plural("%llu unread messages", count, locale: locale)
            labels.unread[count] = label
            return label
        }
    }

    static func decimal(_ value: UInt64, locale: Locale = AppLanguage.currentLocale) -> String {
        value.formatted(.number.grouping(.never).locale(locale))
    }
}

/// Compact unread indicator shared by chat-list and profile rows. A manual
/// unread reminder with no unread messages renders as a dot; positive counts
/// render in a capsule capped at "99+".
struct UnreadCountBadge: View {
    nonisolated enum Presentation: Equatable {
        case dot
        case count(String)
    }

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption2) private var diameter = WNBadge.Metrics.minimumHeight

    let count: UInt64

    @ViewBuilder
    var body: some View {
        switch Self.presentation(for: count) {
        case .dot:
            Circle()
                .fill(WNBadge.Metrics.accent(for: colorScheme))
                .frame(width: diameter, height: diameter)
                .accessibilityLabel(L10n.string("Unread"))
        case .count(let label):
            WNBadge(text: label)
                .accessibilityLabel(LocalizedNumberLabel.unreadMessages(count))
        }
    }

    static func presentation(
        for count: UInt64,
        locale: Locale = AppLanguage.currentLocale
    ) -> Presentation {
        count == 0 ? .dot : .count(label(for: count, locale: locale))
    }

    /// Compact count label, capped at "99+" so the capsule keeps a small,
    /// fixed width no matter how many messages are unread.
    static func label(for count: UInt64, locale: Locale = AppLanguage.currentLocale) -> String {
        if count > 99 {
            return L10n.formatted(
                "%@+",
                arguments: [LocalizedNumberLabel.decimal(99, locale: locale)],
                locale: locale
            )
        }
        return LocalizedNumberLabel.decimal(count, locale: locale)
    }
}
