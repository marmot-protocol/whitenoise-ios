import SwiftUI

enum ConversationDateHeader {
    static func dayStart(
        timestamp: UInt64,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    static func label(
        timestamp: UInt64,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let date = min(Date(timeIntervalSince1970: TimeInterval(timestamp)), now)
        if calendar.isDate(date, inSameDayAs: now) {
            return L10n.string("Today")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return L10n.string("Yesterday")
        }
        let monthDistance = calendar.dateComponents([.month], from: date, to: now).month ?? 0
        if monthDistance < 6 {
            return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .weekday(.abbreviated).month(.abbreviated).day())
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted,
                                               locale: locale, calendar: calendar, timeZone: calendar.timeZone))
    }
}

nonisolated enum MessageSelectionPolicy {
    static let maximumForwardCount = 30

    /// Forwarding sends the forwardable text in the selection and drops the
    /// rest, so one uncaptioned image must not disable the whole action.
    static func canForward(selectedCount: Int, anyForwardable: Bool) -> Bool {
        selectedCount > 0
            && selectedCount <= maximumForwardCount
            && anyForwardable
    }

    static func canDelete(selectedCount: Int, allDeletable: Bool) -> Bool {
        selectedCount > 0 && allDeletable
    }

    static func canCopy(selectedCount: Int, anyHasText: Bool) -> Bool {
        selectedCount > 0 && anyHasText
    }

    /// Joins the copyable bodies of the selected messages with blank lines,
    /// in the order given (callers pass them chronologically). Whitespace-only
    /// bodies are dropped; each remaining message keeps its original whitespace.
    static func combinedCopyText(_ bodies: [String]) -> String {
        bodies
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }
}

/// Pure state transitions for conversation-wide message selection.
nonisolated struct MessageSelectionState: Equatable {
    private(set) var isSelecting = false
    private(set) var selectedMessageIds: Set<String> = []
    private(set) var shouldRestoreComposerFocusOnExit = false

    /// Every joined conversation exposes the trailing overflow menu when
    /// neither search nor selection is already active.
    static func allowsEntry(
        hasConversation: Bool,
        hasPendingInvite: Bool,
        isSearching: Bool,
        isSelecting: Bool
    ) -> Bool {
        hasConversation && !hasPendingInvite && !isSearching && !isSelecting
    }

    /// Accessibility label for a selectable message row: describes the row
    /// without baking selected state into the label (`.isSelected` conveys it).
    static func rowAccessibilityLabel(body: String, fallback: String = L10n.string("Message")) -> String {
        ContentSanitizer.compactSingleLine(body, maxLength: 120) ?? fallback
    }

    /// Enters selection mode with no implicit initial selection.
    mutating func begin(composerWasFocused: Bool = false) {
        isSelecting = true
        selectedMessageIds.removeAll()
        shouldRestoreComposerFocusOnExit = composerWasFocused
    }

    /// Toggles `messageIdHex` and returns the updated selected count when a
    /// change occurred, or `nil` when ignored.
    @discardableResult
    mutating func toggle(_ messageIdHex: String) -> Int? {
        guard isSelecting, !messageIdHex.isEmpty else { return nil }
        if selectedMessageIds.remove(messageIdHex) == nil {
            selectedMessageIds.insert(messageIdHex)
        }
        return selectedMessageIds.count
    }

    mutating func prune(keeping availableIds: Set<String>) {
        guard isSelecting else { return }
        selectedMessageIds.formIntersection(availableIds)
    }

    /// Exits selection mode and returns whether composer focus should be restored.
    @discardableResult
    mutating func exit(restoreComposerFocus: Bool = true) -> Bool {
        let shouldRestore = isSelecting && restoreComposerFocus && shouldRestoreComposerFocusOnExit
        isSelecting = false
        selectedMessageIds.removeAll()
        shouldRestoreComposerFocusOnExit = false
        return shouldRestore
    }
}

nonisolated enum ChatBubbleMetrics {
    static let dimmedSearchOpacity = 0.28
    static let timelineMargin: CGFloat = 16
    static let textMaximumWidth: CGFloat = 332
    static let regularMaximumWidth: CGFloat = 560
    static let compactOppositeInset: CGFloat = 48
    static let regularOppositeInset: CGFloat = 64
    static let horizontalInset: CGFloat = 12
    static let verticalInset: CGFloat = 8
    static let cornerRadius: CGFloat = 18
}

enum MessageBubblePalette {
    static let sentBackground = Color.primary
    static let sentForeground = Color(uiColor: .systemBackground)
    static let receivedBackground = Color(uiColor: .systemGray5)
    static let receivedForeground = Color(uiColor: .label)

    // De-emphasized text drawn on a bubble. `Color.secondary` cannot express
    // this: it resolves against the label color, which is also the sent
    // bubble's background, so on-bubble secondary text has to be a tint of the
    // bubble's own foreground.
    static let sentSecondaryForeground = sentForeground.opacity(secondaryForegroundOpacity)
    static let receivedSecondaryForeground = receivedForeground.opacity(secondaryForegroundOpacity)

    static func background(isFromMe: Bool) -> Color {
        isFromMe ? sentBackground : receivedBackground
    }

    static func foreground(isFromMe: Bool) -> Color {
        isFromMe ? sentForeground : receivedForeground
    }

    static func secondaryForeground(isFromMe: Bool) -> Color {
        isFromMe ? sentSecondaryForeground : receivedSecondaryForeground
    }

    private static let secondaryForegroundOpacity = 0.75
}

nonisolated enum MessageMetadataRowArrangement {
    static func timestampOnLeadingEdge(isFromMe: Bool) -> Bool {
        !isFromMe
    }
}

nonisolated enum MessageBubbleChromeSizing {
    static func width(
        proposedWidth: CGFloat?,
        bubbleWidth: CGFloat,
        metadataWidth: CGFloat
    ) -> CGFloat {
        let idealWidth = max(0, bubbleWidth, metadataWidth)
        guard let proposedWidth, proposedWidth.isFinite else { return idealWidth }
        return min(max(0, proposedWidth), idealWidth)
    }

    static func height(
        bubbleHeight: CGFloat,
        metadataHeight: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        max(0, bubbleHeight) + (metadataHeight > 0 ? max(0, spacing) + metadataHeight : 0)
    }
}

extension VerticalAlignment {
    private enum MessageSurfaceBottom: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat { dimensions[.bottom] }
    }
    static let messageSurfaceBottom = VerticalAlignment(MessageSurfaceBottom.self)
}

struct MessageBubbleChromeLayout: Layout {
    struct Cache {
        var resolvedWidth: CGFloat?
        var bubbleSize: CGSize?
    }

    let isFromMe: Bool
    var spacing: CGFloat = 3
    var widensTextForReactions = false

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        let widthProposal = ProposedViewSize(width: proposal.width, height: nil)
        let bubbleSize = subviews[0].sizeThatFits(widthProposal)
        let metadataIdealSize = subviews.dropFirst().first?.sizeThatFits(.unspecified) ?? .zero
        let width = MessageBubbleChromeSizing.width(
            proposedWidth: proposal.width,
            bubbleWidth: bubbleSize.width,
            metadataWidth: metadataIdealSize.width
        )
        let resolvedProposal = ProposedViewSize(width: width, height: nil)
        let resolvedBubbleSize = subviews[0].sizeThatFits(resolvedProposal)
        let resolvedMetadataSize = subviews.dropFirst().first?.sizeThatFits(resolvedProposal) ?? .zero
        cache.resolvedWidth = width
        cache.bubbleSize = resolvedBubbleSize

        return CGSize(
            width: width,
            height: MessageBubbleChromeSizing.height(
                bubbleHeight: resolvedBubbleSize.height,
                metadataHeight: resolvedMetadataSize.height,
                spacing: spacing
            )
        )
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? {
        guard guide == .messageSurfaceBottom, let bubble = subviews.first else { return nil }
        let height = cache.resolvedWidth == bounds.width ? cache.bubbleSize?.height : nil
        return bounds.minY + (height ?? bubble.sizeThatFits(.init(width: bounds.width, height: nil)).height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard !subviews.isEmpty else { return }

        let resolvedProposal = ProposedViewSize(width: bounds.width, height: nil)
        let bubbleSize: CGSize
        if cache.resolvedWidth == bounds.width, let measured = cache.bubbleSize {
            bubbleSize = measured
        } else {
            bubbleSize = subviews[0].sizeThatFits(resolvedProposal)
            cache.resolvedWidth = bounds.width
            cache.bubbleSize = bubbleSize
        }
        let surfaceWidth = widensTextForReactions ? bounds.width : bubbleSize.width
        subviews[0].place(
            at: CGPoint(x: isFromMe ? bounds.maxX : bounds.minX, y: bounds.minY),
            anchor: isFromMe ? .topTrailing : .topLeading,
            proposal: ProposedViewSize(width: surfaceWidth, height: bubbleSize.height)
        )
        subviews.dropFirst().first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + bubbleSize.height + spacing),
            anchor: .topLeading,
            proposal: resolvedProposal
        )
    }
}

nonisolated enum SingleEmojiMessagePresentation {
    static let fontSize: CGFloat = 64

    static func emoji(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let character = trimmed.first else { return nil }

        let scalars = character.unicodeScalars
        let hasEmojiCapableScalar = scalars.contains { $0.properties.isEmoji }
        let requestsEmojiRendering = scalars.contains {
            $0.properties.isEmojiPresentation
                || $0.value == 0xFE0F
                || $0.value == 0x20E3
        }

        guard hasEmojiCapableScalar, requestsEmojiRendering else { return nil }
        return trimmed
    }
}

/// A message whose whole text is one resolvable `:shortcode:` shows that
/// custom emoji at sticker size without a bubble.
nonisolated enum SingleCustomEmojiMessagePresentation {
    static let side: CGFloat = 112

    static func shortcode(in text: String, resolvable: Set<CustomEmojiShortcode>) -> CustomEmojiShortcode? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let shortcode = CustomEmojiShortcode(reactionContent: trimmed), resolvable.contains(shortcode)
        else { return nil }
        return shortcode
    }
}

nonisolated enum MessageExpirationPresentation {
    enum Detail: Equatable {
        case expired
        case relative(Date)
        case absolute(Date)
    }

    static let systemImage = "timer"
    static let relativeTimeHorizon: TimeInterval = 24 * 60 * 60

    static func showsIndicator(retentionSeconds: UInt64?, expiresAt: UInt64?) -> Bool {
        guard let retentionSeconds, retentionSeconds > 0,
              let expiresAt, expiresAt > 0
        else { return false }

        return true
    }

    static func detail(expiresAt: UInt64?, now: Date = Date()) -> Detail? {
        guard let expiresAt, expiresAt > 0 else { return nil }
        let expirationDate = Date(timeIntervalSince1970: TimeInterval(expiresAt))
        let remaining = expirationDate.timeIntervalSince(now)

        if remaining <= 0 {
            return .expired
        }
        if remaining <= relativeTimeHorizon {
            return .relative(expirationDate)
        }
        return .absolute(expirationDate)
    }

    @MainActor
    static func detailLabel(
        expiresAt: UInt64?,
        now: Date = Date(),
        locale: Locale = AppLanguage.currentLocale
    ) -> String? {
        switch detail(expiresAt: expiresAt, now: now) {
        case .expired:
            return L10n.formatted("Expired", arguments: [], locale: locale)
        case .relative(let expirationDate):
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.dateTimeStyle = .numeric
            formatter.unitsStyle = .full
            return formatter.localizedString(for: expirationDate, relativeTo: now)
        case .absolute(let expirationDate):
            let style = Date.FormatStyle(date: .long, time: .standard).locale(locale)
            return expirationDate.formatted(style)
        case nil:
            return nil
        }
    }
}

/// A failed send replaces its usual timestamp with the action that opens its options.
struct MessageFailureNotice {
    let action: () -> Void
    let showsTimestamp: Bool

    init?(status: MessageStatus, isDeleted: Bool, isEdited: Bool, hasReports: Bool, action: (() -> Void)?) {
        guard status == .failed, !isDeleted, let action else { return nil }
        self.action = action
        showsTimestamp = isEdited || hasReports
    }
}

struct MessageFooterPresentation: Equatable {
    let systemImage: String?
    let accessibilityLabel: String?
    let isFailure: Bool

    static func value(for status: MessageStatus, isFromMe: Bool) -> Self {
        guard isFromMe else {
            return Self(systemImage: nil, accessibilityLabel: nil, isFailure: false)
        }

        switch status {
        case .received:
            return Self(systemImage: nil, accessibilityLabel: nil, isFailure: false)
        case .sending:
            return Self(systemImage: "ellipsis.message", accessibilityLabel: L10n.string("Sending…"), isFailure: false)
        case .sent:
            return Self(systemImage: "checkmark.circle.fill", accessibilityLabel: L10n.string("Sent"), isFailure: false)
        case .failed:
            return Self(
                systemImage: "exclamationmark.circle.fill",
                accessibilityLabel: L10n.string("Not delivered"),
                isFailure: true
            )
        }
    }
}

nonisolated enum MessageRetryPresentation {
    static func isAvailable(status: MessageStatus, hasRetryableSend: Bool) -> Bool {
        guard hasRetryableSend else { return false }
        switch status {
        case .sending, .failed:
            return true
        case .received, .sent:
            return false
        }
    }
}

enum MessageMediaUploadPresentation {
    static func showsIndicator(status: MessageStatus, items: [MessageMediaAttachment]) -> Bool {
        items.contains { $0.kind != .audio && isUploading($0, status: status) }
    }

    static func isUploading(_ item: MessageMediaAttachment, status: MessageStatus) -> Bool {
        status == .sending && item.reference == nil && item.localData != nil
    }
}

nonisolated struct ReactionSummaryPresentation: Equatable {
    let emojis: [String]
    let totalCount: Int
    let mine: Bool

    static func value(
        from reactions: [ConversationViewModel.ReactionTally],
        maximumVisibleEmojis: Int = 3
    ) -> Self? {
        guard maximumVisibleEmojis > 0, !reactions.isEmpty else { return nil }

        let sorted = reactions.sorted {
            if $0.mine != $1.mine { return $0.mine && !$1.mine }
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.emoji < $1.emoji
        }
        return Self(
            emojis: sorted.prefix(maximumVisibleEmojis).map(\.emoji),
            totalCount: sorted.reduce(0) { $0 + $1.count },
            mine: reactions.contains(where: \.mine)
        )
    }
}

nonisolated enum ReactionPillPresentation {
    static let height: CGFloat = 22
    static let minimumWidth: CGFloat = 34
    static let symbolSize: CGFloat = 14
    static let maximumRenderedPills = 4

    enum TapAction { case toggle, showDetails }

    static func tapAction(for tally: ConversationViewModel.ReactionTally, in reactions: [ConversationViewModel.ReactionTally],
                          omittedKinds: UInt64, canRepeatCustom: (CustomEmojiShortcode) -> Bool) -> TapAction {
        if tally.mine {
            return canRemoveIndividually(tally.emoji, from: reactions, omittedKinds: omittedKinds) ? .toggle : .showDetails
        }
        if let shortcode = CustomEmojiShortcode(reactionContent: tally.emoji) {
            return canRepeatCustom(shortcode) ? .toggle : .showDetails
        }
        guard ContentSanitizer.reactionEmoji(tally.emoji) == tally.emoji,
              SingleEmojiMessagePresentation.emoji(in: tally.emoji) != nil else { return .showDetails }
        return .toggle
    }

    static func canRemoveIndividually(_ emoji: String, from reactions: [ConversationViewModel.ReactionTally],
                                      omittedKinds: UInt64) -> Bool {
        omittedKinds == 0 && reactions.filter(\.mine).map(\.emoji) == [emoji]
    }

}

nonisolated struct ReactionMetadataFit: Equatable {
    let visibleReactionCount: Int
    let hiddenReactionCount: Int

    var usesOverflowPill: Bool { hiddenReactionCount > 0 }
}

nonisolated enum ReactionMetadataFitting {
    static let pillSpacing: CGFloat = 3
    static let metadataSpacing: CGFloat = 8

    static func fit(
        reactionWidths: [CGFloat],
        overflowWidthForHiddenCount: [Int: CGFloat],
        footerWidth: CGFloat,
        availableWidth: CGFloat,
        footerSpacing: CGFloat = metadataSpacing,
        preHiddenReactionCount: Int = 0
    ) -> ReactionMetadataFit {
        guard !reactionWidths.isEmpty else {
            return ReactionMetadataFit(visibleReactionCount: 0, hiddenReactionCount: preHiddenReactionCount)
        }

        let boundedWidth = max(0, availableWidth)
        var prefixWidths = [CGFloat](repeating: 0, count: reactionWidths.count + 1)
        for index in reactionWidths.indices {
            prefixWidths[index + 1] = prefixWidths[index] + reactionWidths[index]
        }
        if preHiddenReactionCount == 0, requiredWidth(
            visibleWidth: prefixWidths[reactionWidths.count],
            visibleCount: reactionWidths.count,
            overflowWidth: nil,
            footerWidth: footerWidth,
            footerSpacing: footerSpacing
        ) <= boundedWidth {
            return ReactionMetadataFit(
                visibleReactionCount: reactionWidths.count,
                hiddenReactionCount: 0
            )
        }

        let firstVisibleCount = preHiddenReactionCount > 0
            ? reactionWidths.count
            : reactionWidths.count - 1
        for visibleCount in stride(from: firstVisibleCount, through: 1, by: -1) {
            let hiddenCount = preHiddenReactionCount + reactionWidths.count - visibleCount
            guard let overflowWidth = overflowWidthForHiddenCount[hiddenCount] else { continue }
            if requiredWidth(
                visibleWidth: prefixWidths[visibleCount],
                visibleCount: visibleCount,
                overflowWidth: overflowWidth,
                footerWidth: footerWidth,
                footerSpacing: footerSpacing
            ) <= boundedWidth {
                return ReactionMetadataFit(
                    visibleReactionCount: visibleCount,
                    hiddenReactionCount: hiddenCount
                )
            }
        }

        // This is the minimum strip. Its parent must allocate its measured width.
        return ReactionMetadataFit(
            visibleReactionCount: 1,
            hiddenReactionCount: preHiddenReactionCount + (reactionWidths.count - 1)
        )
    }

    static func requiredWidth(
        visibleReactionWidths: [CGFloat],
        overflowWidth: CGFloat?,
        footerWidth: CGFloat,
        footerSpacing: CGFloat = metadataSpacing
    ) -> CGFloat {
        requiredWidth(
            visibleWidth: visibleReactionWidths.reduce(0, +),
            visibleCount: visibleReactionWidths.count,
            overflowWidth: overflowWidth,
            footerWidth: footerWidth,
            footerSpacing: footerSpacing
        )
    }

    private static func requiredWidth(
        visibleWidth: CGFloat,
        visibleCount: Int,
        overflowWidth: CGFloat?,
        footerWidth: CGFloat,
        footerSpacing: CGFloat
    ) -> CGFloat {
        let pillCount = visibleCount + (overflowWidth == nil ? 0 : 1)
        let reactionWidth = visibleWidth
            + (overflowWidth ?? 0)
            + CGFloat(max(0, pillCount - 1)) * pillSpacing
        return reactionWidth + (pillCount > 0 ? max(0, footerSpacing) : 0) + max(0, footerWidth)
    }
}

/// A tombstone keeps its timestamp — a removed message still has a place in
/// the timeline — but drops the delivery checkmark, which says nothing once
/// the message is gone.
nonisolated enum MessageTombstonePresentation {
    static func showsDeliveryStatus(isDeleted: Bool) -> Bool { !isDeleted }
}

struct MessageMetadataFooter: View {
    enum Caption: Equatable {
        case timestamp(String)
        case failureNotice
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var statusSize: CGFloat = 12
    let caption: Caption
    let isEdited: Bool
    let status: MessageStatus
    let isFromMe: Bool
    var showsDeliveryStatus: Bool = true
    var hasReports: Bool = false
    var onViewEditHistory: (() -> Void)?

    private var presentation: MessageFooterPresentation {
        .value(for: status, isFromMe: isFromMe)
    }

    private var resolvedForeground: Color {
        presentation.isFailure ? .red : .secondary
    }

    var body: some View {
        HStack(spacing: 3) {
            if showsDeliveryStatus, let symbol = presentation.systemImage {
                Image(systemName: symbol)
                    .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: status == .sending && !reduceMotion)
                    .font(.system(size: statusSize, weight: .medium))
                    .frame(width: statusSize, height: statusSize)
                    .accessibilityLabel(presentation.accessibilityLabel ?? "")
                    .accessibilityHidden(caption == .failureNotice)
            }
            switch caption {
            case .timestamp(let time): Text(time)
            case .failureNotice: Text("Not delivered. Tap for options.")
            }
            if hasReports {
                Image(systemName: "exclamationmark.bubble")
                    .accessibilityLabel(L10n.string("Reported message"))
            }
            if isEdited {
                Text("·")
                if let onViewEditHistory {
                    Button(L10n.string("Edited"), action: onViewEditHistory)
                        .buttonStyle(.plain)
                } else {
                    Text(L10n.string("Edited"))
                }
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(resolvedForeground)
        .fixedSize(horizontal: caption != .failureNotice, vertical: true)
    }
}
