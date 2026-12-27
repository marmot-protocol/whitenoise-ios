import Foundation
import Testing

@testable import whitenoise_ios

@MainActor
struct ChatListSearchPresentationTests {
    /// Chats is a navigation-stack root, so an exit that leaves any part of
    /// this set behind is the no-way-out bug.
    private func expectFullyExited(
        _ search: ChatListSearchPresentation,
        _ comment: Comment
    ) {
        #expect(!search.isActive, comment)
        #expect(search.query.isEmpty, comment)
        #expect(!search.isFiltering, comment)
    }

    @Test func startsInactiveSoALaunchShowsTheOrdinaryToolbar() {
        expectFullyExited(ChatListSearchPresentation(), "fresh state")
    }

    @Test func activationShowsTheBarThatCarriesTheExit() {
        let search = ChatListSearchPresentation()

        search.activate()

        #expect(search.isActive)
        #expect(search.query.isEmpty)
    }

    @Test func repeatedSearchTapsKeepTheLiveFieldAndItsQuery() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "alice"

        search.activate()
        search.activate()

        #expect(search.isActive)
        #expect(search.query == "alice")
    }

    @Test func exitClearsEverything() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "alice"

        search.exit()

        expectFullyExited(search, "explicit exit")
    }

    @Test func exitIsIdempotentAcrossOverlappingDismissals() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "alice"

        // The ✕ and a result tap can land in the same update.
        search.exit()
        search.exit()

        expectFullyExited(search, "overlapping dismissals")
    }

    @Test func exitingWhileAlreadyInactiveChangesNothing() {
        let search = ChatListSearchPresentation()

        search.exit()

        expectFullyExited(search, "exit from rest")
    }

    @Test func reactivationAfterExitStartsFromAnEmptyQuery() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "alice"
        search.exit()

        search.activate()

        #expect(search.isActive)
        #expect(search.query.isEmpty)
    }

    @Test(arguments: ["", "   ", "\n\t "])
    func blankQueriesDoNotFilter(_ query: String) {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = query

        #expect(search.isActive)
        #expect(!search.isFiltering)
        #expect(search.trimmedQuery.isEmpty)
    }

    @Test func surroundingWhitespaceIsTrimmedForFiltering() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "  alice  "

        #expect(search.isFiltering)
        #expect(search.trimmedQuery == "alice")
    }

    /// Clearing the query keeps the bar up so the field stays reachable.
    @Test func clearingTheQueryDoesNotExitSearch() {
        let search = ChatListSearchPresentation()
        search.activate()
        search.query = "alice"

        search.query = ""

        #expect(search.isActive)
        #expect(!search.isFiltering)
    }

    @Test(arguments: [
        RecipientResolutionState.resolving,
        .noProfile,
        .failed,
    ])
    func activeContactLookupIsNeverSuppressedByPaginatedAttachmentHistory(
        _ resolution: RecipientResolutionState
    ) {
        let layout = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: false,
            identifierResolution: resolution,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: true,
            hasNewAttachments: true,
            isLoadingAttachments: true
        )

        #expect(!layout.showsAttachmentSection)
        #expect(!layout.showsAttachmentContinuationFooter)
        #expect(layout.showsEmptyState)
        #expect(!layout.showsEmptyStateLoading)
        #expect(!layout.showsEmptyStateLoadMore)
        #expect(!layout.showsEmptyStateRefresh)
    }

    @Test func nonMatchingSearchWithRemainingAttachmentHistoryKeepsEmptyStateWithExplanationAndLoadMore() {
        let withRemainingHistory = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: false,
            identifierResolution: .idle,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: true,
            hasNewAttachments: false,
            isLoadingAttachments: false
        )
        #expect(!withRemainingHistory.showsAttachmentSection)
        #expect(withRemainingHistory.showsEmptyState)
        #expect(!withRemainingHistory.showsEmptyStateLoading)
        #expect(withRemainingHistory.showsEmptyStateUnsearchedHistoryCopy)
        #expect(withRemainingHistory.showsEmptyStateLoadMore)
        #expect(!withRemainingHistory.showsEmptyStateRefresh)

        let exhausted = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: false,
            identifierResolution: .idle,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: false,
            hasNewAttachments: true,
            isLoadingAttachments: false
        )
        #expect(!exhausted.showsAttachmentSection)
        #expect(exhausted.showsEmptyState)
        #expect(!exhausted.showsEmptyStateUnsearchedHistoryCopy)
        #expect(!exhausted.showsEmptyStateLoadMore)
        #expect(exhausted.showsEmptyStateRefresh)

        // Matching chats with no loaded attachment hits expose continuation/refresh footer without an empty Attachments section.
        let matchingChatsWithRemainingHistory = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: true,
            identifierResolution: .idle,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: true,
            hasNewAttachments: true,
            isLoadingAttachments: false
        )
        #expect(!matchingChatsWithRemainingHistory.showsAttachmentSection)
        #expect(!matchingChatsWithRemainingHistory.showsEmptyState)
        #expect(matchingChatsWithRemainingHistory.showsAttachmentContinuationFooter)
        #expect(matchingChatsWithRemainingHistory.showsContinuationFooterLoadMore)
        #expect(matchingChatsWithRemainingHistory.showsContinuationFooterRefresh)
        #expect(
            matchingChatsWithRemainingHistory.continuationFooterNoMatchesMessage
                == L10n.string("No matching attachments in loaded history")
        )
        #expect(withRemainingHistory.continuationFooterNoMatchesMessage == nil)

        let matchingChatsRefreshOnly = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: true,
            identifierResolution: .idle,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: false,
            hasNewAttachments: true,
            isLoadingAttachments: false
        )
        #expect(matchingChatsRefreshOnly.showsAttachmentContinuationFooter)
        #expect(matchingChatsRefreshOnly.showsContinuationFooterRefresh)
        #expect(!matchingChatsRefreshOnly.showsContinuationFooterLoadMore)
        #expect(matchingChatsRefreshOnly.continuationFooterNoMatchesMessage == nil)

        let matchingChatsExhausted = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: true,
            identifierResolution: .idle,
            hasMatchingAttachments: false,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: false,
            hasNewAttachments: false,
            isLoadingAttachments: false
        )
        #expect(!matchingChatsExhausted.showsAttachmentSection)
        #expect(!matchingChatsExhausted.showsAttachmentContinuationFooter)
        #expect(!matchingChatsExhausted.showsEmptyState)
    }

    @Test func attachmentSectionSuppressesLoadMoreWhileErrorRetryIsShownAndShowsNonDestructiveRefresh() {
        let withFailure = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: false,
            identifierResolution: .idle,
            hasMatchingAttachments: true,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: "Couldn't load media and files.",
            hasMoreAttachments: true,
            hasNewAttachments: true,
            isLoadingAttachments: false
        )
        #expect(withFailure.showsAttachmentSection)
        #expect(!withFailure.showsEmptyState)
        #expect(withFailure.showsSectionRefresh)
        #expect(!withFailure.showsSectionLoadMore)

        let healthy = ChatListAttachmentSearchLayout(
            isFiltering: true,
            hasChatRows: false,
            identifierResolution: .idle,
            hasMatchingAttachments: true,
            hasLoadedAnyAttachments: true,
            attachmentLoadError: nil,
            hasMoreAttachments: true,
            hasNewAttachments: true,
            isLoadingAttachments: false
        )
        #expect(healthy.showsAttachmentSection)
        #expect(healthy.showsSectionRefresh)
        #expect(healthy.showsSectionLoadMore)
    }
}
