import Foundation
import Observation

/// Sole owner of chat-list search presentation.
///
/// Chats is the root of its navigation stack, so there is no route to pop and
/// no back button to fall back on. Every way out — the ✕ beside the field,
/// opening a result, a deep link, switching profiles — has to converge on
/// `exit()`, or the surface becomes unescapable.
///
/// One flag, deliberately: the search bar is app-drawn, so there is no system
/// presentation to mirror and nothing that can disagree with it.
@MainActor
@Observable
final class ChatListSearchPresentation {
    private(set) var isActive = false
    var query = ""

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isFiltering: Bool { !trimmedQuery.isEmpty }

    /// Repeated Search taps are a no-op rather than a re-mount, which would
    /// drop the query and the field's first responder.
    func activate() {
        guard !isActive else { return }
        isActive = true
    }

    /// Idempotent full cleanup. Removing the bar releases its focus, so the
    /// keyboard follows without a second flag to track it.
    func exit() {
        isActive = false
        query = ""
    }
}

/// Pure presentation decision for Chats search empty states and the scoped
/// Attachments section.
///
/// Active `npub`/NIP-05 contact lookups always take precedence over attachment
/// pagination chrome, and non-matching ordinary searches keep the empty state
/// (with explanatory copy and an optional continuation button when unsearched
/// history remains) instead of rendering an empty Attachments section.
nonisolated struct ChatListAttachmentSearchLayout: Equatable {
    let showsAttachmentSection: Bool
    let showsAttachmentContinuationFooter: Bool
    let showsContinuationFooterRefresh: Bool
    let showsContinuationFooterLoadMore: Bool
    let showsEmptyState: Bool
    let showsEmptyStateLoading: Bool
    let showsEmptyStateUnsearchedHistoryCopy: Bool
    let showsEmptyStateLoadMore: Bool
    let showsEmptyStateRefresh: Bool
    let showsSectionRefresh: Bool
    let showsSectionLoadMore: Bool

    static func isActiveIdentifierLookup(_ resolution: RecipientResolutionState) -> Bool {
        switch resolution {
        case .resolving, .noProfile, .failed:
            return true
        case .idle, .resolved, .invalid:
            return false
        }
    }

    init(
        isFiltering: Bool,
        hasChatRows: Bool,
        identifierResolution: RecipientResolutionState,
        hasMatchingAttachments: Bool,
        hasLoadedAnyAttachments: Bool,
        attachmentLoadError: String?,
        hasMoreAttachments: Bool,
        hasNewAttachments: Bool,
        isLoadingAttachments: Bool
    ) {
        guard isFiltering else {
            self.showsAttachmentSection = false
            self.showsAttachmentContinuationFooter = false
            self.showsContinuationFooterRefresh = false
            self.showsContinuationFooterLoadMore = false
            self.showsEmptyState = !hasChatRows
            self.showsEmptyStateLoading = false
            self.showsEmptyStateUnsearchedHistoryCopy = false
            self.showsEmptyStateLoadMore = false
            self.showsEmptyStateRefresh = false
            self.showsSectionRefresh = false
            self.showsSectionLoadMore = false
            return
        }

        if Self.isActiveIdentifierLookup(identifierResolution) {
            self.showsAttachmentSection = false
            self.showsAttachmentContinuationFooter = false
            self.showsContinuationFooterRefresh = false
            self.showsContinuationFooterLoadMore = false
            self.showsEmptyState = !hasChatRows
            self.showsEmptyStateLoading = false
            self.showsEmptyStateUnsearchedHistoryCopy = false
            self.showsEmptyStateLoadMore = false
            self.showsEmptyStateRefresh = false
            self.showsSectionRefresh = false
            self.showsSectionLoadMore = false
            return
        }

        let hasSectionContent = hasMatchingAttachments || attachmentLoadError != nil
        self.showsAttachmentSection = hasSectionContent
        let showsFooter = hasChatRows && !hasSectionContent && (hasMoreAttachments || hasNewAttachments)
        self.showsAttachmentContinuationFooter = showsFooter
        self.showsContinuationFooterRefresh = showsFooter && hasNewAttachments
        self.showsContinuationFooterLoadMore = showsFooter && hasMoreAttachments
        self.showsEmptyState = !hasChatRows && !hasSectionContent
        self.showsEmptyStateLoading = showsEmptyState && isLoadingAttachments && !hasLoadedAnyAttachments
        self.showsEmptyStateUnsearchedHistoryCopy = showsEmptyState && !showsEmptyStateLoading && hasMoreAttachments
        self.showsEmptyStateLoadMore = showsEmptyState && !showsEmptyStateLoading && hasMoreAttachments
        self.showsEmptyStateRefresh = showsEmptyState && !showsEmptyStateLoading && hasNewAttachments
        self.showsSectionRefresh = showsAttachmentSection && hasNewAttachments
        self.showsSectionLoadMore = showsAttachmentSection && hasMoreAttachments && attachmentLoadError == nil
    }

    /// Explicit attachments-scoped wording for the continuation footer rendered
    /// beneath matching chat rows when loaded attachment history has no matches.
    var continuationFooterNoMatchesMessage: String? {
        showsContinuationFooterLoadMore
            ? L10n.string("No matching attachments in loaded history")
            : nil
    }
}
